# Zen upstream audit — September 27, 2026

## Built and retained

Agentfleet contains ten native agents and a Pi baseline. C, Go, Rust and Zen
are the current feature focus: each has implementations of the 19 bounded
criteria in `bench/spec/PI_FEATURES.md`. The retained September 26 final campaign
reports 184 passing assertions per agent, 736 total, across foundation,
interaction, automation and resources. These are native subsets, not full Pi
compatibility. See [the acceptance summary](../evidence/2026-09-26-resources-final/acceptance-summary.json).

Current features include saved/resumable/branchable sessions, project
instructions, streamed tools and answers, skills and templates, explicit context
summaries, steering/followups/cancellation, JSON events, RPC, SDKs, executable
extensions, themes and pinned local resource packages. Full terminal UI,
automatic summarization, global resource discovery and Pi API/package
compatibility remain outside this implementation. Zen SDK callbacks buffer
events until submission completes. Current feature builds still need a matched
performance campaign; historical timings belong to older binaries.

## Incoming Zen changes

Agentfleet `origin/master` was at `127bbd6` with no incoming commits when fetched.
The working Zen checkout was at `3e8cc1e31`, with four modified standard-library
files. Its complete diff exactly matches the retained
[`native-interaction.patch`](../../bench/agent-zen/patches/native-interaction.patch),
SHA-256 `b703d0ba5dc8aeba101ccd8112f6ea698fc67d00673fd6e23aa4a730e93ec48c`.

Fetching `lantos1618/zen` found four incoming commits through `ac21f5b69`:

- `246eb9099`: self-hosted project builds, header-backed native bindings and
  callbacks; process policy moves from `src/std/proc/proc.c` into Zen and the
  backend's POSIX bindings. The C file is removed.
- `44ad3b9d6`: shared scalar `std.math` API.
- `b5e2225b5`: bounded allocation-free `std.stats` summaries.
- `ac21f5b69`: remove historical review artifacts and condense the handoff.

A separate worktree at `/home/ubuntu/zen-agentfleet-upstream` integrates the
upstream contribution against that head. `/home/ubuntu/zenc` retains its working
patch and revision. Checking the agent against current Zen confirms missing
`Interaction`, `EventOutput`, RPC control operations and `Process.resource_run`.
The current feature build must therefore retain its explicit toolchain pin.
Applying the old patch over current `main` is not a supported migration.

## Ownership decisions

| Capability | Owner and action |
|---|---|
| JSON object member count and indexed inspection | Extracted into the upstream `Jsons` API with regression coverage. No allocation or compiler changes required. |
| HTTP/2 ownership, streaming process sinks, periodic workers | Already upstream before this feature wave. Preserve those fixes; no duplicate patch needed. |
| Process input, per-child environment, deadline/output bounds and child cleanup | General process capabilities suitable for `std.proc`, but the current implementation hardcodes extension policy. Port the primitives to the incoming Zen-owned process implementation before exposing a public API. |
| Cancellation and socket/process registration | General cancellation belongs below the application. Requires an explicit lifetime contract and tests for registration, descriptor/PID reuse and settlement; do not upstream the current implicit thread-local agent controller unchanged. |
| `/steer`, `/followup`, `/cancel`, `/quit`, RPC queues and event sequencing | Agent protocol and application state; keep in agentfleet. Generic synchronized/pollable channels may be extracted separately. |
| Atomic no-replace publication and private snapshots | General filesystem operations; design a filesystem API with explicit replacement and error behavior. Keep package staging/removal policy in agentfleet. |
| SHA-256 | General hashing candidate. Current wrapper calls OpenSSL; choose a deliberate crypto/dependency contract before adding it to std. |
| Skills, templates, resource schemas, hooks, themes and session serialization | Agent/application behavior. Reuse the shared JSON and process primitives. |
| Compiler | No new compiler defect was established by this audit. Incoming header bindings/callbacks already provide the relevant native integration direction. |

The next migration must separate generic process/cancellation primitives from
the agent's interaction and extension policies, update consumers, and repeat
the resource/cancellation/HTTP2 regressions before changing the build pin. This
audit does not claim that the 605-line local std patch has all been upstreamed.

The extracted JSON change is submitted as
[Zen PR #2](https://github.com/lantos1618/zen/pull/2), based on `ac21f5b69`.
It remains a draft because aggregate verification has four failures reproduced
on incoming `main`; it is not merged.

## Git and verification

The ignore rules now keep acceptance `result.json` files trackable and exclude
generated fixture `project/` directories and session/package lock files. All 16
results selected by the final acceptance summary exist and are trackable.
Generated binaries and dependency caches remain ignored.

This synchronization passed the 32 Python tests, Go tests, 23 Rust unit tests,
the Zen unit executable, and 13 Zen HTTP2/turn regressions after rebuilding.
C's build target was already current. The rebuilt Zen CLI and SDK host exactly
match the hashes in the retained September 26 artifact inventory. The Go fleet
test needed its old tool-log expectation updated to the current byte-count log.
No new live provider campaign was run; the 736-check result is retained evidence.

The upstream checkout builds successfully and all 10 selected JSON tests pass.
The added regression covers stored member order, duplicate keys, decoded keys,
nested side-list offsets, non-objects, empty objects and out-of-range indices.
A deliberate zero-member-count mutation fails that regression.

`make -j1 seed verify` regenerated the seed and reached the full Zen corpus:
1,348 passed, four failed, one deferred. All four failures reproduced using the
original upstream seed compiler and an untouched worktree at `ac21f5b69`:

- `corpus/cli/project_backend_recipes`: expected assembly artifact absent.
- `corpus/codegen/nesting_expr`: compiler exits 139.
- `corpus/math/scalar`: unresolved libm functions during linking.
- `corpus/std/stats_rolling_measurements`: unresolved libm functions during linking.

Later aggregate gates were not reached. This is not repository-wide verification.
Full local logs are retained in the upstream worktree's ignored
`build/source_health/agentfleet-upstream/` directory.
