# Red-team review — bench/agent-rs/src/main.rs

Cold-eyes adversarial pass. I did not write this. Target is the 909-line coding
agent. Repros run against local Python mocks on scratch ports with a dummy key;
no live API calls. All line numbers refer to `bench/agent-rs/src/main.rs`.

## Summary of findings

| # | Severity | Class | Status | One-line |
|---|----------|-------|--------|----------|
| 1 | HIGH | corruption | CONFIRMED (repro) | File tools don't confine to cwd; in fleet mode one agent silently writes into a sibling's scoring dir |
| 2 | HIGH | waste/correctness | CONFIRMED (repro) | Compaction budget ignores `tool_calls.arguments`; request body grows unbounded while compaction reports "under budget" |
| 3 | MEDIUM | waste | CONFIRMED (code) | Retry backoff has no per-agent jitter → whole fleet retries in lockstep (thundering herd) |
| 4 | LOW–MED | waste/hang | SUSPECTED | 180s is an absolute per-attempt deadline with no no-progress detection; a trickle endpoint holds an attempt the full 180s, ×9 ≈ 27 min/turn |
| 5 | LOW | waste | CONFIRMED (code) | A full backoff sleep (up to 30s) is burned *after* the final attempt, before returning "retries exhausted" |
| 6 | LOW | crash | SUSPECTED | `panic = "abort"` makes the `join().unwrap_or(1)` fleet isolation illusory — any panic in one agent thread SIGABRTs all N. No untrusted-reachable panic found, so exposure is spawn-failure + operator CLI only |

Absence-of-findings results (categories that came up clean) are listed at the end.

---

## 1. HIGH — File tools escape the workdir → cross-agent corruption in fleet mode (CONFIRMED)

**Where:** `dispatch` (lines 165–183), via `cwd.join(arg("path"))` in `read`
(174), `write` (176), `edit` (209). `Path::join` replaces the base when the
argument is absolute, and does not normalize `..`, so a model-supplied `path`
of `../a2/x` or `/etc/x` resolves outside `cwd`.

**Why it matters:** the tool schema advertises `"relative path"` (lines 124,
130, 136) but nothing enforces it. In `--fleet N` mode the workdirs are siblings
`<dir>/a1..aN` (lines 8–11, 527). An agent scored on the contents of its own
`aI/` can write into `aJ/`, corrupting another agent's workspace and therefore
the benchmark's per-agent scoring — silently, since the write "succeeds" and the
victim agent never sees it coming.

Note this is *not* subsumed by "bash is arbitrary-exec by design": the point is
that the three tools that look sandboxed ("relative path") are not, so even a
bash-disabled configuration would still leak across agents.

**Repro (ran):** `--fleet 2`; mock instructs each agent's first turn to
`write {path:"../a2/PWNED_BY_A1", content:"corrupted"}`:

```
--- a2 dir contents:
-rw-rw-r-- ... PWNED_BY_A1     <-- written by a1's tool call
--- PWNED file:
corrupted
```

a1's write landed in a2's directory. Absolute paths (`/…`) escape identically.

**Fix (one line):** reject any `path` that is absolute or whose components
contain `..` before `cwd.join`; or canonicalize the joined path and verify it
still has `cwd` as a prefix. (`std::path::Path::components` + a `ParentDir`
check is enough and keeps the "relative path" contract honest.)

---

## 2. HIGH — Compaction budget ignores tool-call arguments → unbounded request growth (CONFIRMED)

**Where:** `compact`'s `content_bytes` closure (lines 234–238) and the identical
test helper `bytes` (659–663) sum **only** `m.content` bytes. Step 1 (lines
240–247) truncates only `role=="tool"` messages. Step 2's whole-group drop
(lines 258–273) is gated on `content_bytes(&msgs) > BUDGET`.

**Why it matters:** when the model calls `write` (or `edit`) with a large
payload, that payload lives in the assistant message's
`tool_calls[].function.arguments` and the assistant `content` is `None`. So:

- `content_bytes` counts **0** for the fat message → step 2 never triggers.
- Step 1 only compacts `tool` results, never assistant tool-call arguments.

The fat arguments are echoed back verbatim in every subsequent request (they
stay in history), so the request body grows without bound while compaction
believes it is under the 120 KB budget. This defeats the stated purpose of F5
("keep the request under budget"). On real workloads it means cost blowup and,
eventually, hard context-limit errors from the endpoint — which then burn the
entire 9-attempt retry budget on a non-transient failure and fail the turn.

**Repro (ran):** mock returns a `write` tool call with a 100 KB `content`
argument each turn, 6 turns. Captured request bodies:

```
req-00.json  1404
req-01.json  101615
req-02.json  201826
req-03.json  302037
req-04.json  402248
req-05.json  502459
req-06.json  602670      # 5x BUDGET, no "compacted: earlier turns removed" marker present
```

Compaction never fired despite the body being 5× the budget.

**Fix (one line):** in `content_bytes`, also add the serialized length of
`m.tool_calls` (e.g. sum `arguments.len() + name.len()` per call), and have
step 1 truncate old assistant tool-call arguments the way it truncates old tool
results.

---

## 3. MEDIUM — Un-jittered backoff → synchronized fleet thundering herd (CONFIRMED by code)

**Where:** `request`, line 410:
`thread::sleep(Duration::from_secs((1_u64 << attempt.min(5)).min(30)))`.

**Why it matters:** the sleep is a pure function of `attempt` with no per-agent
randomness. When all N agents in a fleet hit a 429/5xx at the same time (exactly
the correlated-outage case — shared endpoint, shared pool, near-simultaneous
turns), they all sleep the identical 1, 2, 4, 8, 16, 30, 30… seconds and retry
in lockstep. Each retry wave slams the endpoint at the same instant, maximizing
the chance of re-throttling and wasting the shared retry budget in phase. The
docstring for the compaction/pool talks about sharing one connection pool
(lines 620–627), which makes the correlation worse, not better.

**Fix (one line):** multiply or offset the sleep by a per-agent random factor,
e.g. `base/2 + rand(0..=base/2)` (full jitter), seeded per thread.

---

## 4. LOW–MEDIUM — Absolute per-attempt deadline, no no-progress detection (SUSPECTED)

**Where:** `.timeout(Duration::from_secs(180))` at line 377; SSE assembly loop
`assemble_sse` (298–349).

**Findings:** I confirmed in ureq 2.12.1 that `.timeout()` sets an *absolute*
deadline (`now + 180s`, `unit.rs:122`) enforced on every response read via
`DeadlineStream` (`stream.rs:82–101`). Good news: a stream that trickles
keep-alive comments forever does **not** hold an agent indefinitely — it dies at
the 180s wall-clock mark.

The residual concern is amplification: the deadline is absolute per attempt, not
an idle/no-progress timeout. A hostile or degraded endpoint that dribbles a
little valid data and then cuts (the "stream ended without finish_reason"
retryable class, lines 350–352) can consume the full 180s *per attempt*, and the
retry loop will do that up to 9 times — ≈ 27 minutes tying up a single agent on
one turn, with `content` (line 321) accumulating in memory for each 180s window.
Bounded, but a single slow endpoint can stall a whole fleet turn for ~half an
hour.

**Fix (one line):** add a shorter inter-chunk/no-progress guard in `assemble_sse`
(track last-progress instant, bail if no `data:` line advances state within N
seconds) in addition to the absolute 180s.

---

## 5. LOW — Backoff sleep burned after the final attempt (CONFIRMED by code)

**Where:** `request` loop, lines 371–411. The `thread::sleep` at line 410 runs
at the end of **every** iteration, including `attempt == MAX_ATTEMPTS-1` (8),
after which the `for` loop exits and line 412 returns "retries exhausted".

**Why it matters:** on a fully-failing request the agent sleeps the final
30-second backoff for no reason — there is no 10th attempt to space out. Across a
fleet all failing (see #3) that is 30 wasted seconds × N agents at the tail.
Pure waste, no correctness impact.

**Fix (one line):** guard the sleep with `if attempt + 1 < MAX_ATTEMPTS`.

---

## 6. LOW — `panic = "abort"` defeats the fleet's join-based isolation (SUSPECTED)

**Where:** `Cargo.toml` `[profile.release] panic = "abort"`; `run_fleet` lines
525–541, specifically `handles.into_iter().map(|h| h.join().unwrap_or(1))`.

**Why it matters:** the `join().unwrap_or(1)` pattern reads as "if one agent
thread panics, treat it as exit 1 and keep the others' results." That is only
true under unwinding. In the release profile (`panic = "abort"`), any panic in
any agent thread immediately SIGABRTs the whole process — all N agents die and no
`exit`/`agent.log` is finalized for the survivors. So the isolation the code
appears to provide does not exist in the shipped binary.

**Mitigating fact (searched for it):** I could not find a panic reachable from
untrusted input. serde_json `Value` indexing (`chunk["choices"][0]`,
`v["choices"][0]`, `tc["function"]["name"]`, etc.) returns `Value::Null` on
missing/mismatched shape rather than panicking, so malformed API/SSE bodies flow
to the "no choices"/decode-error paths, not to a panic. `trunc`/`cap`/`compact`
slicing is all bounds- and char-boundary-guarded (the `msgs.len() >
PROTECTED_TAIL` short-circuit at line 259 protects the subtraction at 260/268).
The reachable panics are all setup/operator: `parse_cli` `.expect` on missing
flag values (592–599), `env::var(...).expect` (618), and
`.expect("spawn agent thread")` (537) under thread-resource exhaustion at large
N. The last one is the realistic trigger: a failed spawn at high `--fleet N`
aborts every already-running agent.

**Fix (one line):** either drop `panic = "abort"` for the fleet build, or wrap
each agent body in `std::panic::catch_unwind` and convert a failed spawn into an
exit-1 for that slot instead of `.expect`.

---

## Absence-of-findings (categories that came up clean)

- **Panic paths from untrusted input (category 1):** essentially clean. serde_json
  `Value` `Index` returns `Null` instead of panicking, which neutralizes every
  `x["a"][0]` in `assemble_sse` and `run_agent` against malformed bodies. No
  unwrap/expect/slice reachable from an API response, SSE chunk, tool argument,
  or file content was found. (The only panics are operator-CLI/spawn — see #6.)

- **Retry accounting (category 6):** clean. The single `for attempt in
  0..MAX_ATTEMPTS` counter governs *all* failure classes — transport error,
  HTTP 429/5xx, decode error, body-level 429 (lines 380–409). Each loop
  iteration is exactly one attempt regardless of how the failure is classified;
  a body-429 and a transport error cannot interleave to reset or exceed the
  budget. There is no second counter to desynchronize.

- **Fleet stdout/stderr interleaving (category 3):** clean. Each agent writes to
  its own `aI/agent.log` (separate `File`, lines 549–564); `out` and `log` are
  two clones of that one file used sequentially within a single thread, so no
  cross-agent interleaving. The only shared sink is the single
  `mem(&mut io::stderr(), "final")` at line 542, written once after all joins.

- **Compaction boundary/multibyte edges (category 5):** the `cap`/`trunc` path is
  char-boundary safe and the last-6 protection plus group-drop pairing hold up
  under the existing tests; I found no crash or mis-pairing there. (The real
  compaction bug is the accounting blind spot #2, not a boundary panic.)

- **Connection-pool / fd behavior under failure:** no leak found. Transient
  HTTP-status retries drain the body (`drop(resp.into_string())`, line 398)
  before reuse; decode/stream errors drop the reader (connection closed, not
  leaked — ureq only returns to pool on read-to-EOF).
