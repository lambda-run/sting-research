# UPGRADE.md — round 2 spec for all minimal agents (golf + features)
Applies to: agent-c, agent-ml, agent-ex, agent-pony (and any future port).
Goal: every agent implements the same v2 contract so the ladder stays comparable.

## 1. GOLF (do second, after features work)
- Reduce LOC where it does not hurt clarity: merge helpers, drop dead branches,
  tighten JSON building. Report before/after `wc -l`.
- Reduce memory: reuse buffers, cap allocations, free/close eagerly. Report
  before/after solo [mem] RSS/PSS on one live run.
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
- CLI, env vars, exit codes, [mem] line: unchanged

In scope: naming, module/file organization, error-handling style, standard
idioms (Result/Option combinators, OCaml modules/interfaces, OTP conventions,
Pony capability hygiene, C const-correctness/ownership comments), dead code,
comment quality, build hygiene (warnings clean at high levels), formatting via
the language's canonical formatter (gofmt/rustfmt/ocamlformat if cheap/mix
format/clang-format with a checked-in style). LOC may go UP if idiom demands
it — this round optimizes for the reader, not the line count.
Out of scope: new features, dependency changes, performance work.
Offline tests must pass after; do NOT spend live runs.
