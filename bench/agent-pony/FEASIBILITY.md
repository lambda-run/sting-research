# Pony minimal agent: FEASIBLE — prediction falsified

Verdict: a minimal coding agent in Pony **works**. Built, run live against
OpenRouter, benchmark task solved in one run, `go test ./...` passes,
independently re-verified. The project doc's predicted wall ("no HTTP/2, thin
HTTP/SSE/JSON ecosystem") did not materialize:

- **No HTTP/2 needed** — openrouter.ai serves the chat completions POST fine
  over HTTP/1.1 + TLS, which `ponylang/http` provides.
- **No SSE needed** — the contract is non-streaming.
- **JSON is no longer thin** — `ponylang/json` is deprecated because JSON moved
  into the ponyc stdlib (parser, printer, JSONNav/JSONLens/JSONPath). The
  stdlib API is modern and pleasant (persistent `val` values).

## Versions (all installed today, 2026-08-26)

| component | version | source |
|---|---|---|
| ponyup | 0.16.2 | ponyup-init.sh (ponylang/ponyup latest-release) |
| ponyc | 0.69.1-38f9f11 [release], LLVM 22.1.6 | ponyup, x86_64-linux-ubuntu24.04 |
| corral | 0.9.2 | ponyup |
| ponylang/http | 0.6.4 (b210f3a, 2026-05-30) | corral, @main |
| ponylang/ssl | 2.0.1 (5e845be) | transitive dep of http |
| OpenSSL | 3.0.13 (system libssl-dev) | linked with `-Dopenssl_3.0.x` |
| json | ponyc stdlib | — |

## Build & run

```sh
export PATH=/home/ubuntu/.local/share/ponyup/bin:$PATH
cd /home/ubuntu/agentfleet/bench/agent-pony
corral fetch
corral run -- ponyc -Dopenssl_3.0.x minagent-pony -o bin
OPENROUTER_API_KEY=... ./bin/minagent-pony -C <dir> <prompt...>
```

Source: `minagent-pony/main.pony` (~440 lines). Binary: 660 KB.

## Live results

- Smoke (1 round trip, no tools): correct output, RSS 12.1 MB, clean exit.
- Benchmark (seeded `w1`, standard Median prompt): 6 tool calls
  (bash ls, read x3, write, bash go test), finished in 41.6 s wall
  (0.68 s user — almost all waiting on the API), RSS 15.5 MB / PSS 10.1 MB.
  `cd w1 && go test ./...` passes when re-run outside the agent.

## Friction log (all minor)

1. `corral add --without-dependencies` doesn't exist in corral 0.9.2 — flag
   documented elsewhere; plain `add` works and resolves transitive deps.
2. `ponylang/net_ssl` is superseded: http now depends on `ponylang/ssl`
   (packages `ssl/net`, `ssl/crypto`). net_ssl added then removed.
3. `ponylang/json` is deprecated (README says use stdlib `json`). Removed in
   favor of stdlib; corral.json ends up with a single dep (http, which pulls
   ssl). Verified: rm -rf _corral _repos, fresh `corral fetch` + build works.
4. ssl needs a compile define matching the system lib: `-Dopenssl_3.0.x`.
5. `String`'s default capability is `val`; a mutable accumulation buffer field
   must be declared `String ref` (one-line fix; only compile error hit).
6. ponyc names the binary after the package directory; `-o .` collided with
   the source dir `minagent-pony/` and produced `minagent-pony1` — build into
   `bin/` instead.
7. Design cost, not breakage: Go's blocking loop must be restructured as an
   actor state machine (HTTP handler, process notify, retry timer all
   callback-based). ~2x the code of Go (440 vs 235 lines) but no fighting the
   language. A request sequence number guards against stale HTTP callbacks
   (late keepalive close) triggering spurious retries.

## Effort per stage

- Toolchain install (ponyup + ponyc + corral): ~4 min, zero friction.
- Ecosystem survey + HTTPS smoke test (compiled the bundled httpget example,
  live GET to openrouter.ai → 200): ~6 min.
- Agent implementation + compile: ~8 min, one compile-error round.
- Live verification (smoke + benchmark + re-verify): ~3 min.

## Contract conformance notes

Matches agent-go: model `stealth/ox-alpha`, tools bash/read/write with the
same schemas, 20-turn cap, 8 retries on 429/5xx/decode/transport errors with
exponential backoff capped at 30 s, 30 000-char tool-output truncation, `-C`
dir flag, tool-call trace on stderr, `[mem]` report on exit. Differences:
tool calls in a turn run sequentially via ProcessMonitor (bash) or the files
package (read/write, synchronous); bash output is stdout+stderr merged in
arrival order rather than Go's CombinedOutput; TLS verifies against the
system CA bundle (`/etc/ssl/certs/ca-certificates.crt`).

## Round 2 (2026-08-26): F6 edit + F5 compaction + golf

The ecosystem held up under feature growth — no new walls, no new deps.
Both features landed with stdlib-only additions and one compile-error round
total (a `primitive` can't have fields; moved a constant into a `fun`).

What changed:
- **F6 edit tool**: pure splice extracted to `minagent-pony/edit.pony`
  (primitive `Edit`, 27 lines) — non-overlapping occurrence scan, same
  semantics as Go `strings.Count`; wired as the 4th tool.
- **F5 compaction**: `minagent-pony/compact.pony` (primitive `Compact`,
  84 lines) — a pure `JSONArray -> JSONArray` function (the persistent-`val`
  stdlib JSON made purity free); applied at the top of `do_request`.
- **Offline tests**: `test/main.pony` (186 lines, pony_test, builds against
  the agent package via `use agent = "../minagent-pony"`): 6 tests, all
  passing — under-budget no-op, step-1 truncation, step-2 group drops with
  single marker, protected-tail best-effort, idempotence, and 7 Edit cases.
  Test binary: `bin/test-offline`.
- **Golf**: tool schemas built by loop (`_tool` takes `(name, desc)` param
  pairs), lambda argument extractor in dispatch, shared `_get`/`_put` file
  helpers, merged failure paths in the HTTP handler and bash notify.
  main.pony 450 -> 463 lines while absorbing a 4th tool and the compaction
  call; agent total 574 lines across 3 files (Go v1 was 235, so ~2.4x).

Numbers (report per UPGRADE.md §5):
- LOC: 450 (round 1) -> 574 agent total (main 463 + compact 84 + edit 27),
  +186 test.
- Solo live mem: RSS 15548/PSS 10094 kB (round 1) -> RSS 15472/PSS 9585 kB
  (round 2) — flat despite the feature growth.
- Offline: 6/6 tests pass, no network.
- Live: 2 runs (fresh seed dirs w2, w3), both solved the Median task,
  `go test ./...` independently verified; 41.6 s and 53.2 s wall.
- Edit tool: offered in both runs, used in neither — the model wrote the
  stub file whole (rational for a 15-line file). Not forced, per spec.
- Deviations: none in contract behavior. One round-2 regression caught in
  live run 1: golfed `[mem]` reporting read `f.size()` bytes, but procfs
  stats as size 0 — fixed to a fixed-size read before run 2.

## Round 2 addenda (§6, §7, spec/, conformance)

- **§6 OPENROUTER_URL**: implemented (env override, default unchanged); plain
  http:// works — ponylang/http picks TLS by URL scheme, so no code fork.
- **spec/tools.json**: edit tool param descriptions aligned to the canonical
  bytes ("exact text to replace" / "replacement text").
- **§7 compaction ruling**: Compact rewritten to the reference semantics —
  step 1 truncates ALL tool messages older than the final 6 array elements
  unconditionally (no budget gate, no early exit); step 2 reuses an existing
  marker at index 2 instead of inserting a second, and keeps dropping groups
  after it. Offline tests now 8/8 (added step1-unconditional and
  marker-reuse cases).
- **Real bug found by the mock harness**: ponylang/http never calls
  `finished()` for Oneshot (Content-Length) responses — the complete payload
  arrives in `apply()` and nothing follows. Live OpenRouter always answers
  chunked, so two live rounds never saw it; against the HTTP/1.0
  Content-Length mock the agent quiesced silently after turn 1. Fix: deliver
  from `apply()` when `transfer_mode is OneshotTransfer`. This is the round's
  one genuine ecosystem wart (undocumented delivery asymmetry in http 0.6.4).
- **Mechanical conformance**: `check.sh pony` captured all 9 requests;
  `diff.py cap-go cap-rs cap-c cap-ml cap-ex cap-pony` → CONFORMANCE PASS,
  final-request compaction profile byte-identical (62042B, marker present,
  F5 OK) across all six languages.
- Layout: live-run scratch moved to bench/runs/pony/ (w1-w3, fleet);
  agent-pony/ is source only. LOC after addenda: main 469 + compact 89 +
  edit 27 = 585 agent, test 227.

## Round 3 (2026-08-26): idiomatic pass, behavior frozen

Did idiomatic Pony fight or help? **It helped, and it came with teeth**: the
toolchain ships `pony-lint`, a strict official linter (style + safety
categories), which turned "make it idiomatic" from taste into a checklist.
56 findings on the round-2 code; now 0 on both packages.

What changed (no wire or behavior change — verified):
- Reorganized one 469-line main.pony into purpose-named files:
  `minagent_pony.pony` (package docstring), `main.pony` (CLI entry),
  `agent.pony` (the Agent actor), `handlers.pony` (the four library
  callback bridges), plus `compact.pony`/`edit.pony` as before; test
  package gained `test.pony` (package docstring).
- Docstrings ("""...""") on every type and public method, replacing //
  section comments — the Pony convention, enforced by the linter.
- `\exhaustive\` annotations on the 6 else-less matches (the linter's
  safety category demands the compiler-checked assertion).
- Capability hygiene: methods that don't mutate actor state dropped from
  `fun ref` to default `fun` (box receivers): `_run_bash`, `_run_edit`,
  `_get`, `_put`, `_shutdown`, `_report_mem`; pure helpers stay `fun tag`.
- Linter-mandated formatting: multiline call arguments each on their own
  line after '(', multiline assignment RHS on the line after '=',
  `\nodoc\` on the test's TestList actor, lambda spacing.
- Renames for readability: `nw` -> `new_string`, `tcs` -> `calls`,
  `e` -> `group_end`, `pm` -> `monitor`.

Frozen-behavior proof: all 9 mock-captured request bodies byte-identical
(cmp) to the pre-refactor baseline; diff.py vs cap-go still CONFORMANCE
PASS; 8/8 offline tests; CLI/exit codes unchanged. No live runs.

LOC: 585 -> 818 agent (idiom optimizes for the reader — mostly docstrings
and one-arg-per-line call formatting), tests 227 -> 244.

Verdict on the round's question: the capability system that made round 1
slower to write is exactly what made this round safe — every loosened or
tightened cap is compiler-checked, so a pure-refactor round carries
near-zero regression risk, and the linter's opinionated style left few
judgment calls.

## R7.2 (2026-08-26): budget measure counts tool-call arguments

Spec correction (UPGRADE.md §10 R7.2, red-team finding): fat write/edit
payloads live in assistant `tool_calls[].function.arguments` with null
content and evaded the F5 budget. Changes in `Compact`:
- budget measure = len(content) + per-call len(function.name) +
  len(function.arguments); ids/type/structure excluded
- step 1 additionally truncates old (outside last-6) assistant tool-call
  arguments over 500 bytes to first-500 + "...[compacted]"; names never
  truncated; the assistant message is rebuilt via nested persistent-JSON
  updates only when something actually truncates
Tests: 3 new cases (args counted in budget, old-args truncation with
id/name survival and protected tail, idempotence with args) — 11/11 pass.
Mechanical verification against the extended harness (15-request
scenario, per-argument lengths diffed): final-request profile exactly
matches the relayed canonical, no step-2 markers, diff.py vs cap-go
CONFORMANCE PASS. pony-lint clean. No live runs.

## R7.1 (2026-08-26): file tools confined to the workdir

The completeness audit was right: Path.join passed absolute and ".."
paths straight through, so a model-supplied "../ESCAPE" wrote outside
-C. Fix, matching the agent-rs reference semantics: `PathEscapes`
(minagent-pony/path_escapes.pony, pure primitive) rejects a path that is
absolute or contains a ".." component, checked in read/write/edit
BEFORE joining; the model sees "error: path escapes working directory:
<path>". bash stays unconfined by design. read/write got their own
_run_read/_run_write helpers to host the guard.

Verified offline:
- 12/12 tests (new confine/r71-path-escapes: ../escape, /abs, ..,
  a/../b, deep/dir/../../.. rejected; stats.go, sub/dir/file.txt,
  ..foo, foo.., ./here, "" allowed).
- End-to-end scratchpad mock driving the real binary with write
  ../ESCAPE, write /tmp/abs-escape, read ../../etc/hostname: all three
  rejected with the canonical error, no files created outside the
  workdir, a legit relative write still lands.
- Freeze: check.sh pony 15/15 captures, final-request profile still
  exactly canonical, diff.py vs cap-go CONFORMANCE PASS. pony-lint
  clean (it demanded the file be named path_escapes.pony after its
  principal type — nice rule).

## Round 9 (2026-08-26): SSE streaming + fleet mode

Both parity features landed; the fleet half is where Pony repays the
actor tax charged in round 1.

- **R9.STREAM**: `--stream` (default off) adds "stream":true and routes
  the accumulated response body through `Sse.assemble`
  (minagent-pony/sse.pony, pure primitive, reference = agent-rs
  assemble_sse): data:-line parsing with CRLF handling, comment/
  keepalive skipping, [DONE], content appended, tool calls keyed by
  index with name/arguments concatenated, mid-stream error events
  passed through with non-streaming classification, and
  stream-EOF-without-finish_reason -> DecodeError -> the normal retry
  path. The same DecodeError now uniformly classifies non-streaming
  parse failures. 4 new offline tests incl. truncated (mid-JSON cut,
  finishless [DONE], empty stream); e2e against a scratchpad SSE mock:
  split deltas assembled, tool executed, stream:true on the follow-up
  request, rc 0.
- **R9.FLEET**: `--fleet N <fleetdir> <prompt>` — N `Agent` actors in
  one process. The round-3 refactor made this nearly free: Agent
  gained out/err `OutStream` sinks and a `_Completion` notifier, and a
  fleet is then just N agents wired to `_LogFile`/`_FleetSlot` actors
  plus a counting `Fleet` coordinator (fleet.pony 134 lines). Per-agent
  `aI/exit` + `aI/agent.log`, process exit 1 iff any agent failed,
  final [mem] to real stderr — reference semantics from agent-rs
  run_fleet. Pony's causal message ordering guarantees log lines land
  before the slot's dispose closes the file — no locks anywhere.
- **Marginal memory** (quick mock, whole-process RSS): N=1 11.6 MB,
  N=8 18.6 MB, N=32 29.0 MB, N=64 35.6 MB — marginal ~1.0 MB/agent at
  N=8 falling to ~0.38 MB/agent at N=64, converging on Rust's ~0.4 MB
  threads from above (per-actor heaps shrink; scheduler threads
  amortize).
- **Freeze**: with --stream off, all 15 mock captures byte-identical
  (cmp) to the pre-round baseline; diff.py vs cap-go CONFORMANCE PASS.
- Offline tests 16/16; pony-lint clean (one more lesson: the
  file-naming rule wants the normalized-first type as the filename, so
  `_Completion` got its own `_completion.pony`).
- LOC: 944 -> 1346 agent across 11 files (+402: sse 175, fleet 134,
  _completion 21, mem_line 28, main +32, agent net +14), tests 244 ->
  525. One measurement artifact worth noting: the harness mock's
  single-threaded listen backlog stalls fleets of 32+ in connect-retry
  backoff; the memory numbers above use a threaded scratchpad mock.

## Round 11 (2026-08-26): clean code — flattened JSON navigation

Pony has no derive-style typed deserialization, so §14's "typed" point
maps to: a typed value at the accumulation boundary, and guard-clause
helpers where the tree must be walked.

- compact.pony arg-truncation: the 39-line pyramid (try > for > push(
  try > if) > if) became two flat functions totalling 36 lines —
  `_truncate_call_args` (guard `return m` when no tool_calls, flat loop
  over a \exhaustive\ match) + `_with_truncated_args` (three guard
  returns, then a straight-line rewrite). Max nesting ~5 -> 2.
- sse.pony accumulation: the 39-line `_merge_call` (linear scan with
  nested try and 5-tuple copy-through) became `_call_for` (12 lines,
  early-return find-or-create) + a typed `class ref _CallAcc` with
  `merge(delta)` and `json()` — JSON walking now happens only at the
  edges; `_response` lost its tuple destructuring.

Freeze verified: conformance 15/15, canonical R7.2 profile exact match,
diff vs the shared captures PASS, offline tests 16/16, pony-lint clean.

## Round 13 (2026-09-03): fix/clean pass, behavior and wire frozen

Accuracy notes on the sections above versus the code as it stands now:
the `[mem]` stderr report and `mem_line.pony` are gone (memory is
profiled externally by bench/tools/footprint.py); the test binary is
`bin/test`, not `bin/test-offline`; the package is 11 source files
(1493 lines) plus 2 test files (602 lines). The live-run numbers and
friction logs remain historical records of their rounds.

Baseline before this round was already green (clean build, 16/16
offline tests, 15/15 captures, CONFORMANCE PASS, VALIDATE 22/22, PURE,
fleet and pathescape probes passing). Defects fixed, none touching the
wire — all 30 captured request bodies (plain and `--stream`) are
byte-identical (cmp) to the pre-round binary's:

- **R7.3 jittered backoff**: retries slept exactly 1,2,4,...,30 s, so a
  fleet that hit 429 together retried in lockstep. New pure
  `Backoff` (backoff.pony): delay = base/2 + rand(0..=base/2) in ms,
  generator seeded per agent actor from the clock and `digestof this`.
- **No request timeout at all**: a server that accepted the POST and
  never answered hung the agent forever (and, in fleet mode, the
  process). Every request now carries a 180 s wall deadline, and
  `--stream` additionally an R7.5 30 s no-progress guard that the
  response handler re-arms only on SSE lines that advance the stream
  (`Sse.advances`: finish_reason, content, tool-call delta, error —
  comments, keepalives, empty deltas, `[DONE]` do not count). A fired
  deadline disposes the HTTPClient and takes the normal retry path.
  Verified against a stalling mock: SSE keepalive-only stream retried
  at +31 s; header-less silence retried at the wall.
- **Stale-callback window**: `_seq` is now retired the moment a request
  settles, so a deadline that fired in the same instant the response
  landed cannot trigger a spurious retry during tool execution.
- **CLI**: `--fleet` with a non-numeric or zero N, or `-C`/`-m`/
  `--fleet` as the last argument, silently fell back to single mode or
  swallowed the flag into the prompt; all are usage errors (exit 1).
- Docstrings: package and test-package docs listed only Compact/Edit;
  now list every pure primitive and both CLI shapes.

Offline tests 16 -> 18 (Sse.advances line classes; Backoff bounds,
never-zero, cap at 30 s, decorrelated seeds). pony-lint clean. LOC
1287 -> 1493 (backoff 24, agent +103 mostly deadline plumbing and
docstrings, handlers +45, sse +30). Binary 721 KB -> 736 KB. Solo PSS
(footprint.py, one run) 4.8 MB.
