# Native feature acceptance — September 26, 2026

This campaign checks Rust, Go, C and Zen after the native interaction and automation implementation. It is feature acceptance, not a performance ranking or full Pi compatibility claim.

The feature harness makes real OpenRouter requests using `openai/gpt-4.1-mini`, with `stealth/space-bunny-alpha` as the alternate model for in-session switching. The latter is an API alias; its underlying model is not established here. Responses are forwarded unchanged by an observing relay. No mock model or shared agent implementation is involved.

Each agent has 42 checks covering native tools, ancestor instructions, sessions, private snapshots, validation, resume, model switching, multiline input, visible output, branches, project skills, templates, explicit model-generated summaries and export. See each `result.json` for check names, exact artifacts, sources, invocation results and request counts. Timed stdout/stderr chunks and request observations are retained next to it. SDK/JSON/RPC and active cancellation have separate campaigns:

- [Automation](../2026-09-26-native-automation/README.md): JSON event framing, RPC queue/control/recovery and a native host program calling the in-process SDK.
- [Interaction](../2026-09-26-interaction-final/README.md): steering, followups, shell process-group cancellation, HTTP disconnection and continued use.
- [Current build inventory](../2026-09-26-native-builds/README.md): artifact sizes, hashes, native build inputs and dynamic dependencies.

Reproduce from the repository root after building the native agents:

```sh
python3 bench/tools/feature_live.py --agents c rust go zen --extended \
  --model openai/gpt-4.1-mini --alternate-model stealth/space-bunny-alpha \
  --output /tmp/agentfleet-feature-acceptance
```

`OPENROUTER_API_KEY` is required; an ignored local `.env.openrouter` overrides stale inherited credentials. Credentials are not retained in evidence.

## Limits and development findings

These are small functional checks, not statistical estimates of reliability. Native project resource formats and automation APIs cover a documented subset of Pi. There is no claim of Pi RPC/SDK wire compatibility, full terminal UI, extensions, themes, package management or automatic summary thresholds. Original history is retained, with documented per-tool output caps in Go and Rust.

Earlier development campaigns remain available. They exposed a history-index parsing mismatch, an overly restrictive summary assertion when a model added a legitimate tool group, and a reasoning-only response from the API alias with no public answer. The harness now accepts whole recent turns including tool groups; native clients reject empty public answers rather than expose reasoning. Prompt wording for recall fixtures explicitly identifies the value as non-secret. These changes and earlier failures are not pooled into runtime rankings.

Historical cost/deployment results under `2026-09-26-pi-baseline` describe older artifacts. Current feature checks do not establish agent-only CPU, model-wait overhead, production cost or comparative performance.

## Selected final results

C, Rust and Zen each passed **108/108** selected checks (42 feature, 13 interaction,
53 automation). Go passed **122/122** (42 feature, 13 interaction, 67 automation),
including an additional immediate-control scenario after a concurrency review.
The selected total is **446/446**; these are assertions within functional
scenarios, not 446 independent benchmark trials. They support **16 bounded native
criteria per agent**, with extensions, themes and package management still absent.

[acceptance-summary.json](acceptance-summary.json) selects the exact evidence for
each final artifact. Go's later feature/interaction/automation confirmation
records supersede its first passing build. C's successful interaction confirmation
supersedes a run whose cancellation trigger was never sent because the model
omitted the requested nonce; both records remain available. All selected source
and CLI/SDK hashes were checked against the final workspace before updating the
feature table. Current sizes are separate from the historical runtime results.
