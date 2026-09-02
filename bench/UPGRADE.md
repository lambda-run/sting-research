# UPGRADE.md — round 2 spec for all minimal agents (golf + features)
Applies to: agent-c, agent-ml, agent-ex, agent-pony (and any future port).
Goal: every agent implements the same v2 contract so the ladder stays comparable.

## 1. GOLF (do second, after features work)
- Reduce LOC where it does not hurt clarity: merge helpers, drop dead branches,
  tighten JSON building. Report before/after `wc -l`.
- Reduce memory: reuse buffers, cap allocations, free/close eagerly. Measure
  before/after peak RSS/PSS externally with `bench/footprint.py`.
- Contract behavior MUST NOT change. If golfing conflicts with readability,
  prefer readability — this is minimal, not obfuscated.

## 2. FEATURE F6 — edit tool (fuzzy-free exact patch)
Add a 4th tool alongside bash/read/write:
  name: "edit"
  desc: "Replace an exact string in a file. The old string must appear exactly once."
  params: path (string), old_string (string), new_string (string), all required.
Semantics:
  - read file at cwd/path; count occurrences of old_string
  - 0  -> return "error: old_string not found"
  - >1 -> return "error: old_string is not unique (N matches)"
  - 1  -> replace it, write file back, return "edited <path>"
This cuts token cost vs rewriting whole files (FEATURES.md F6).

## 3. FEATURE F5 — context compaction (deterministic, no extra API calls)
Before each request, if the total content bytes across messages exceeds
BUDGET = 120000:
  step 1: truncate the CONTENT of tool messages that are older than the last
          6 messages to their first 500 bytes + "...[compacted]"
  step 2: if still over budget, remove oldest (assistant, tool*) turn groups
          after the first user message, replacing each removed group with ONE
          user message: "[compacted: earlier turns removed]" (insert once, not
          per group)
  Never remove: the system message, the first user message, the last 6 messages.
Must be a pure function of the message list -> testable offline. Add an offline
test (fake oversized history -> assert budget respected, ordering preserved,
protected messages intact). No live API needed to test this.

## 4. Verification budget
- Offline tests for F5 and F6 first (no network).
- Then at most 2 live runs: seed a fresh dir with bench/seed.sh, run the
  standard Median prompt, confirm `go test ./...` passes and that the agent
  USED the edit tool at least once if the model chose it (do not force it;
  note whether it was used).
- PATH must include /home/ubuntu/.local/go/bin.

## 5. Report
LOC before/after · solo RSS/PSS before/after · offline test results ·
live outcome · whether edit was used · any contract deviations.
Do not touch docs/ or MEASUREMENTS.md.

## 6. ADDENDUM — conformance hook (required, added mid-round)
Accept env var OPENROUTER_URL as the full endpoint URL, defaulting to
"https://openrouter.ai/api/v1/chat/completions" when unset. No other behavior
change. Purpose: lets a local mock server capture each agent's exact request
bytes so cross-language feature identity is verified by diff, not by report.
(Plain http:// must work when the URL says so.)

## 7. ADDENDUM — F5 step-1 clarification (conformance finding)
Step 1 truncates ALL tool messages older than the last 6 messages ("last 6" =
the final 6 elements of the messages array), unconditionally — NO early exit
once under budget. Rationale: compaction must be a deterministic function of
the message list, byte-identical across languages; lazy truncation made Go/Rust
retain 30KB that Elixir (correctly) truncated. Reference behavior = the spec
text, not any implementation.

## 8. ROUND 3 — idiomatic pass (behavior frozen)
Directories renamed: bench/minimal-<lang>/ is now bench/agent-<lang>/.
Goal: make each implementation exemplary, idiomatic code for its language —
the code a fluent practitioner would write — WITHOUT changing behavior.

Hard freeze (verified mechanically by the team lead after your pass):
- request bytes: tools array, system prompt, message shapes, compaction
  profile must stay byte-identical (six-way conformance diff)
- behavior: all 22 validation checks must still pass
- CLI, env vars, and exit codes unchanged

In scope: naming, module/file organization, error-handling style, standard
idioms (Result/Option combinators, OCaml modules/interfaces, OTP conventions,
Pony capability hygiene, C const-correctness/ownership comments), dead code,
comment quality, build hygiene (warnings clean at high levels), formatting via
the language's canonical formatter (gofmt/rustfmt/ocamlformat if cheap/mix
format/clang-format with a checked-in style). LOC may go UP if idiom demands
it — this round optimizes for the reader, not the line count.
Out of scope: new features, dependency changes, performance work.
Offline tests must pass after; do NOT spend live runs.

## 9. ROUND 4 — agent-rs only: the fleet regime (winner's round)
agent-rs won the ladder (M11). This round moves it from process-per-agent into
the in-process multiplexed regime the design docs conclude is correct.

R4a. **--fleet N mode**: `minagent-rs --fleet N <fleetdir> <prompt>` runs N
     agents CONCURRENTLY in ONE process (workdirs <fleetdir>/a1..aN, per-agent
     exit + agent.log files, same per-agent wire behavior). Use async or
     threads — builder's call — but the per-agent marginal memory is the
     tracked metric. Elixir's number to beat: ~3-5 MB marginal. The
     structures.md target: tens of KB.
R4b. **Connection reuse**: all agents in one process share a connection pool
     to the endpoint (keep-alive at minimum; HTTP/2 multiplexing if the chosen
     client supports it cheaply — the provider negotiates h2). Per-agent TLS
     cost should drop from ~1 conn/agent toward ~pool/N. Note what the
     transport actually does (h1 keep-alive vs h2 mux) honestly.
R4c. **Offline scale probe** (ZERO API cost): against the local mock at
     N ∈ {12, 50, 200}, record peak RSS/PSS and marginal per agent. The mock
     already plays a full 9-request conversation per agent.

Freeze: single-agent mode's wire bytes and all 22 validation checks unchanged
(re-verified mechanically). Fleet mode must produce the same per-agent request
bytes. Live budget: ONE live run, --fleet 2 max, to prove real-endpoint TLS
pooling works. Dependency changes ARE allowed this round (e.g. a different
HTTP client for pooling/h2) — binary size is tracked, keep release flags.
Report: marginal MB/agent at each N, transport mode achieved, binary delta.

## 10. ROUND 7 — red-team fixes (agent-rs), + one spec correction for ALL
Red-team report: docs/redteam-agent-rs.md. Fixes for agent-rs:

R7.1 (HIGH, agent-rs): confine file tools (read/write/edit) to the workdir.
     Reject a `path` that is absolute or contains a `..` component before
     cwd.join, returning a tool error the model sees. "relative path" is the
     advertised contract; make it true. Add offline tests: ../escape, /abs,
     both rejected; a normal relative path still works. bash stays unconfined
     (arbitrary-exec by design).

R7.2 (HIGH, SPEC — affects every agent): F5's budget must count
     tool_call arguments, not just message.content. UPGRADE.md §3 said
     "content bytes"; that lets a big write/edit payload (which lives in
     assistant tool_calls[].arguments, content=None) evade compaction
     unboundedly. CORRECTED RULE: the budget measure = sum over messages of
     len(content) + sum over tool_calls of len(name)+len(arguments). Step 1
     also truncates old assistant tool-call arguments (older than the last 6)
     to 500 bytes + "...[compacted]" on the arguments string, same as tool
     results. This changes the canonical compaction profile — I will
     re-derive it from the reference (agent-go) and re-verify all six.

R7.3 (MED, agent-rs): per-agent jittered backoff — full jitter
     base/2 + rand(0..=base/2), seeded per agent/thread — so a fleet hitting
     429 together doesn't retry in lockstep.

R7.4 (LOW, agent-rs): don't sleep after the final attempt
     (guard: if attempt+1 < MAX_ATTEMPTS).

R7.5 (LOW, agent-rs): SSE no-progress guard in assemble_sse — bail if no
     data: line advances state within N seconds, in addition to the 180s wall.

R7.6 (LOW, agent-rs): make fleet isolation real — either catch_unwind per
     agent body, or convert the spawn .expect into an exit-1 for that slot;
     note the interaction with panic=abort.

Freeze note: R7.2 deliberately CHANGES the wire (compaction) contract — it is
a spec correction, re-baselined for all six. R7.1/3/4/5/6 are agent-rs-only
and must NOT change single-agent non-stream wire bytes except where R7.2 does.

## 11. ROUND 8 — FOOTPRINT golf (memory/binary/startup), behavior + wire frozen
NOT code-golf — do NOT undo §8's readability. Target the runtime footprint:
peak memory, artifact size, startup time, whatever your runtime exposes
(build/link flags, GC/scheduler tuning, lazy-loading, stripping). Keep the code
readable.
Hard freeze (I verify mechanically): the conformance byte-length profile
(six-way diff PASS vs cap-go) and all 22 validation checks UNCHANGED; CLI, env,
exit codes unchanged. Keep offline unit tests passing (you may tighten them but
not delete coverage). No new deps, no live runs. Report before/after LOC
(source only, excl. tests) and before/after solo PSS from a mock run, measured
externally with `bench/footprint.py`.
Don't sacrifice correctness or the freeze for a smaller number — a golf that
breaks conformance is a fail, not a submission.

## 12. ROUND 9 — feature parity: SSE streaming + fleet mode for ALL
Every agent must reach full parity with agent-rs (the reference for both).

R9.STREAM (all agents lacking it: go, c, ml, ex, pony, erl):
  --stream flag, DEFAULT OFF. When on: request carries "stream": true; parse
  text/event-stream (data: lines, [DONE] sentinel, skip SSE comments/keepalives,
  handle CRLF); accumulate deltas — content appended, tool_calls keyed by index
  with name/arguments concatenated across chunks — into the EXACT non-streaming
  response shape, so history/compaction/dispatch/subsequent-request-bytes are
  unchanged. stream-ends-without-finish_reason (incl. mid-JSON cut, [DONE] with
  no finish) => classify as a decode failure => same retry+backoff. Ref:
  agent-rs assemble_sse. FREEZE: with --stream OFF, wire bytes + all 22 checks
  unchanged (I verify). Offline SSE fixture tests incl. a truncated-stream case.

R9.FLEET (all agents lacking it: go, c, ml, pony, erl):
  --fleet N <fleetdir> <prompt>  runs N agents CONCURRENTLY in ONE process
  (Go goroutines / C threads / OCaml threads or domains / Pony actors / Erlang
  processes), workdirs <fleetdir>/a1..aN, per-agent <dir>/aI/exit + aI/agent.log,
  SAME per-agent wire behavior as single mode. Report per-agent marginal memory.
  Ref: agent-rs (scoped threads) + agent-ex (BEAM processes/--fleet).

No live runs (offline mock covers both). Report: LOC delta, transport mode,
per-agent marginal MB, and confirm --stream-off conformance still PASSES.

## 13. ROUND 10 — source purity (comment-only, behavior frozen)
Each codebase must stand alone in its own language. Remove EVERY mention of
another language (Go, Rust, OCaml, Elixir, Erlang, Pony) and every agent-XX
path reference from your SOURCE comments and docstrings. Where a comment
explained behavior by analogy to another language ("matches Go's strings.Count",
"mirrors agent-rs assemble_sse"), rewrite it to explain the behavior in this
language's own terms, citing the SPEC (UPGRADE.md / the contract) not a sibling
implementation. Comment/docstring edits ONLY — no code, no wire, no behavior
change. Re-verify: conformance diff PASS + 22/22 unchanged. Applies to source
files only; the shared bench/spec, bench/conformance, and docs/ legitimately
compare languages and are out of scope.

## 14. ROUND 11 — clean code (typed JSON, early returns, flatten nesting)
Behavior + wire frozen (semantic conformance: key order free, content + per-call
argument byte-LENGTHS pinned; all 22 checks unchanged — I verify).

Anti-pattern to eliminate (real example, OCaml map_arguments): reaching into
tool_call arguments via 4 nested Assoc/List/String matches. That is hand-walking
an untyped JSON tree. Fix it structurally:

1. TYPED (de)serialization where the language offers it — use it instead of
   manual tree-walking: OCaml ppx_yojson_conv / a typed record + [@@deriving];
   Rust serde derive on Message/ToolCall (not Value spelunking); Go already-typed
   structs; Elixir/Erlang: pattern-match on maps with named binds, not nested
   case. Compaction should be a flat map over typed tool calls, not a tree walk.
   NOTE: the wire echo-back is deliberately restricted to role/content/tool_calls
   — a typed struct that models exactly those fields is CORRECT and conforms;
   just don't accidentally drop/add a field that changes a pinned byte-length.
2. EARLY RETURNS / guard clauses — invert deep conditionals; handle the reject/
   empty/error case first and return, so the happy path is un-nested.
3. FLATTEN nesting — extract helpers, name intermediate values; no pyramid of
   matches. Prefer combinators (map/filter/fold) over manual recursion where it
   reads cleaner.

Keep it readable, not clever. Dependency additions ARE allowed if they're the
standard serde lib for the language (ppx_yojson_conv, serde_derive, jason, etc.)
and don't bloat the artifact unreasonably (note the size delta). Offline tests
must pass. No live runs. Report: what you restructured, any dep added, before/
after LOC of the worst function(s), and confirm conformance + 22/22.
