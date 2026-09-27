# Native extensions, themes and packages — September 26, 2026

This wave implements the three remaining bounded behaviors in Rust, Go, C and
Zen: executable tool/event extensions, switchable terminal themes and pinned
resource-package installation/discovery/removal. Each language implements the
features natively and reuses its existing agent loop. The main comparison still
includes all eleven agents.

## What this enables and why

Teams can bundle a skill, reusable prompt, custom tool and terminal palette,
pin that bundle's exact bytes, and install the same resources into each focused
native agent. CLI and SDK tool calls share the native session/control loop.
Extensions require explicit opt-in; package installation executes no scripts.

The common [resource contract](../../../bench/spec/RESOURCES.md) defines observable
behavior across languages. Executable extensions keep the native agents
independent of Pi's TypeScript runtime. A local SHA-256-pinned JSON bundle makes
installation reproducible without a registry or package-manager runtime. These
choices are narrower than Pi's interfaces: there is no claim of TypeScript/UI
extension compatibility, npm/Git package resolution, Pi package.json support or
Pi's full terminal theme/editor surface. These are native alternatives for the
specified workflows, not full product parity.

## Live checks

The resource suite uses real `openai/gpt-4.1-mini` requests through OpenRouter.
A relay observes requests and forwards provider responses unchanged. It never
supplies agent behavior or simulated responses. Package validation commands run
without API credentials; model-dependent steps always use the real endpoint.
A real PTY, with input echo disabled, verifies visible theme changes during live
conversation. Each language's compiled SDK host also invokes the custom tool.

The 62 assertions cover:

- Pinned install/list/remove; wrong hash, traversal, duplicate path and malformed
  resource rejection; installed skill/template discovery; local precedence;
  removal refusing modified content and preserving an unrelated file.
- Explicit extension opt-in; provider-visible tool schema; actual arguments and
  paired tool results; lifecycle ordering and hook payloads; initialization,
  tool and hook failures; SDK invocation and cleanup.
- Bounded output and approximately 30-second native timeouts, ordinary background
  process-group cleanup, cancellation during tools/hooks, settled status and
  cleanup *before* recovery, and absence of delayed child-process file effects.
- Real terminal text colors before/after switching, invalid-selection palette
  retention and restoration of plain output.

All four final builds passed **62/62 resource, 42/42 foundation, 13/13 interaction
and 67/67 automation checks each: 736/736 selected assertions in total**. Automation
includes immediately piped controls for every agent. These assertions
are not independent statistical trials or a performance benchmark. Selected
exact-build evidence is listed in [acceptance-summary.json](acceptance-summary.json).

Every per-agent result retains the CLI/SDK hashes, native source hashes, its exact
harness revision, requests, captured output and observations. Final artifact
sizes, shared libraries, package/toolchain metadata and the exact Zen standard
library patch are in the [build inventory](../2026-09-26-resource-builds/README.md).
Historical runtime/deployment measurements remain attached to their older builds.

## Development failures and corrections

Earlier records are retained rather than pooled into passing results:

- Early resource checks covered the happy paths. Review exposed a weak cap
  assertion that could match the fixture argument instead of a native error.
  The strengthened check requires a paired tool result, a native failure and
  bounded result bytes. This exposed Go's embedded `bytes.Buffer` fast path
  bypassing its `Write` limit; the final writer no longer exposes that bypass.
- Executor reviews corrected child cleanup after a leader exits, nested schema
  validation and descriptor-backed executable containment. Cancellation tests
  exposed Zen active hooks using uncancellable contexts and cancellation being
  reported as a tool error; active hooks are now cancellable, with fresh bounded
  contexts reserved for settlement and cleanup.
- Immediately piped RPC controls exposed C and Zen job-publication races.
  Accepted prompts now own their control state before the worker begins; the
  final common automation campaign includes those cases for all four agents.
- A Go summary-recall regression returned an AGENTS.md project marker instead
  of the earlier user-provided identifier, despite the summary preserving the
  correct value. The recall question now distinguishes EARLY_FACT identifiers
  from project markers. No summary implementation was changed for that failure.
- C correctly killed background children while reporting an extension error;
  the original assertion incorrectly required process exit 0. The final check
  requires actual tool invocation and absence of the child effect, allowing a
  visible failure outcome.
- Zen's first final resource run passed 61/62. Its tool was killed at the deadline
  and returned native timeout code 124, but the checker omitted that documented
  code. [The confirmation](../2026-09-26-resources-confirmation/zen/result.json)
  uses the same frozen artifacts and recognizes 124 as native timeout evidence.

## Reproduction and limits

After building all native CLIs and SDK examples, run from the repository root:

```sh
python3 bench/tools/resources_live.py --agents c rust go zen --output /tmp/resources-live
python3 bench/tools/feature_live.py --agents c rust go zen --extended \
  --model openai/gpt-4.1-mini --alternate-model stealth/space-bunny-alpha \
  --output /tmp/resources-features
python3 bench/tools/interaction_live.py --agents c rust go zen --output /tmp/resources-interaction
python3 bench/tools/automation_live.py --agents c rust go zen --immediate-control \
  --output /tmp/resources-automation
```

Set `OPENROUTER_API_KEY`; the ignored local `.env.openrouter`, when present,
overrides stale inherited credentials. No credentials are retained in evidence.
The alternate ID is an OpenRouter alias; its underlying model is not established.
No embedded fake-model or offline agent tests were added or run.

Extensions execute trusted host code, inherit the host environment and can add
interpreter/library/tool requirements. Event payloads do not contain configuration
credentials or private reasoning, but user and tool content can contain sensitive
project data. Native SDKs run inside their embedding process. Ordinary process
groups are cleaned up; deliberate group escape requires stronger OS isolation.
Package validation and locking are not an exhaustive adversarial filesystem audit.
The suite does not test every theme slot, every schema keyword, or every possible
installation race. None of these agents provides an OS sandbox.
