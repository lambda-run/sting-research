# Documentation

- **[Feature completeness](report.html#features):** a checklist extracted from pinned Pi documentation, with all eleven agents and per-feature source links.
- **[Deployment comparison](report.html#comparison):** language/type, size, self-contained deployment, dependencies and security.
- **[Runtime cost breakdown](report.html#runtime-cost):** agent/tool/whole-job memory, CPU, elapsed time, model calls, and input/output tokens per task.
- **[Native feature acceptance](evidence/2026-09-26-resources-final/README.md):** Rust, Go, C and Zen sessions, controls, resources, summaries, JSON/RPC, SDKs, extensions, themes and pinned packages verified through real OpenRouter.
- **[Current native build inventory](evidence/2026-09-26-resource-builds/README.md):** current CLI/SDK sizes, hashes and dependencies, separate from historical runtime costs.
- **[Use Zen](../bench/agent-zen/README.md):** setup, credentials, interactive controls, and toolchain requirements.
- **[Zen upstream audit](design/zen-upstream-audit.md):** built scope, incoming compiler changes, upstream PR and the remaining process/cancellation migration.
- **[Detailed results](report.html#rankings):** minimal-runner observations and a separate Pi product baseline; completion, time, model usage, memory, and limitations.
- [Pi baseline](../bench/baselines/pi/README.md): pinned source, installation, and comparison settings.
- [Deployment inventory](evidence/2026-09-26-pi-baseline/deployment.json): artifact sizes and hashes, runtime requirements, and security scope.
- [Measurement data](evidence/2026-09-26-pi-baseline/summary.json): generated observations for September 26; rankings are withheld.
- [Benchmark commands](../bench/README.md): run checks and regenerate the report.
- [Build guide](guides/build-flags.md): native build and test commands.
- [Shared contract](../bench/spec/GOAL.md): required agent behavior.

`evidence/` retains measurements and provenance. `design/` and `archive/` are
optional references; they contain proposals and historical observations, not
additional current reports.
The older code-snippet and developer-UX guides are historical observations, not
the current comparison; they did not evaluate upstream Pi.

[Next benchmark protocol](benchmark-protocol.md): live OpenRouter instrumentation and a broader coding evaluation; proposed, not executed.

[Pi feature acceptance contract](../bench/spec/PI_FEATURES.md): feature-by-feature
acceptance criteria and native implementation order for all agents.
