# Native session foundation: real OpenRouter acceptance

This campaign checks Rust, Go, C and Zen after their native session expansion.
Each implementation owns its agent loop, conversation state, project instructions,
transport, tools, persistence and interaction. Python observes the real provider
traffic and verifies effects; it does not provide the agent implementation or
synthesize model responses.

## Results

All four builds passed all 23 checks, including the real-provider scenarios and
local rejection checks on live-created sessions. The campaign made 53 requests
to OpenRouter; every observed response succeeded. This is one acceptance campaign,
not a reliability estimate or performance benchmark.

| Implementation | Checks passed | API requests | Executable bytes |
|---|---:|---:|---:|
| Rust | 23/23 | 13 | 1,877,440 |
| Go | 23/23 | 14 | 6,942,983 |
| C | 23/23 | 13 | 56,280 |
| Zen | 23/23 | 13 | 235,656 |

Executable sizes describe only these new Linux artifacts. They exclude shared
libraries, shell/task tools, certificates, and Zen's documented coreutils
requirements. They are not full deployment totals and should not be combined
with older runtime measurements.

The feature matrix promotes seven criteria per selected implementation: four
coding tools, visible streaming, sessions, project instructions, model switching,
batch tasks and export. Interactive terminal remains Partial despite verified
multiline/context behavior because cancellation and the complete workflow are
missing. See [machine-readable results](summary.json) for every check and hash.

## What changed and why

Pi's feature checklist exposed a large capability gap behind the earlier size and
runtime comparison. The first native increment makes useful ongoing work possible:
load project instructions, retain context across prompts, save and resume after a
restart, change models, export history and show progress while work runs.

The implementations share CLI and snapshot conventions. They are independent
implementations, not wrappers around a shared runtime. Snapshots use version 1,
canonical working directory, model and OpenAI-format messages; credentials and
HTTP configuration are not snapshot fields. Saved user/tool contents can still
include whatever the conversation reads. Session locks, atomic publication,
private permissions and validation protect persistence, not shell execution.

## Reproduce

Build using each agent's README, configure `OPENROUTER_API_KEY` (the ignored local
`.env.openrouter` takes precedence if present), then run from the repository root:

```sh
python3 bench/tools/feature_live.py --agents rust go c zen --output bench/runs/native-acceptance
```

The model alias is `stealth/space-bunny-alpha` via OpenRouter; model switching uses
`openai/gpt-4.1-mini`. The alias does not identify its underlying serving model.
Requests pass unchanged through the local observation relay to OpenRouter. Zen
uses HTTP/1.1 for that relay. Native system prompts and schemas remain different;
this is feature acceptance, not a controlled language-performance experiment.

Each agent directory retains `result.json`, observed `requests.jsonl`, stdout and
stderr, safe fixture files and JSON snapshots. Results identify source, artifact
and harness hashes. Request observations retain checks, usage and request hashes,
not authorization headers. Monotonic timestamps are comparable within the same
host campaign and serve only to establish visible output ordering.

Earlier development checks are retained in the adjacent `native-features`,
`native-features-c` and `native-features-final` directories dated September 26.
They precede either hardening or stronger harness checks and are not the selected
feature evidence. Their outcomes are not hidden or pooled into performance scores.

## Limits

Passing a feature criterion is not complete Pi parity. Interactive support remains
partial: these builds lack active-turn cancellation and Pi's full terminal UI.
Branching, steering, semantic summaries, skills/templates, extension/package
workflows, themes, JSON event interfaces, session RPC and a supported embedding SDK
remain outside this increment. Request trimming is not semantic summarization.
Long-history stress and interruption/power-loss recovery are not established by
these short acceptance scenarios.

All agents can execute shell commands with the host user's permissions. Zen's
persistence also uses documented coreutils commands because its filesystem API
lacks the required operations. Rust and Go retain their existing per-tool output
caps. Saving a conversation does not promise exactly-once external side effects.

The report's earlier runtime/deployment inventory remains attached to the older
artifact hashes. These feature builds have not received new comparable runtime
cost measurements, and no performance ranking is assigned.
