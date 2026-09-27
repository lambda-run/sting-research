# Benchmark programs

Run commands from the repository root. Agent implementations remain in their
existing `agent-*` directories so their native build and test commands stay local.

| Path | Purpose |
|---|---|
| `tools/feature_live.py` | Real OpenRouter acceptance of native tools, sessions, branches, project resources, summaries and interaction |
| `tools/live.py` | Real OpenRouter tasks, observed token usage, direct transport checks and bounded fleets |
| `baselines/pi/` | Pinned upstream pi.dev CLI, dependency lock, and source provenance |
| `tools/pi_baseline.py` | Upstream Pi adapter, included by default in solo/direct runs |
| `tools/reassess.py` | Rebuild/unit tests, shared gates, scripted footprint and fleet baseline |
| `tools/footprint.py` | External process-tree memory and observed runtime-file footprint |
| `tools/report.py` | Generate the sole report at `docs/report.html` |
| `tools/report_data.py` | Aggregate evidence for the report generator |
| `tools/deployment_inventory.py` | Inspect the measured artifacts, sizes and runtime requirements without model calls |
| `tools/test_live.py` | Relay framing, token accounting and provider-error regression checks |
| `tools/test_zen_http2.py` | Local TLS connection lifetime, fragmented SSE and persistent HTTP/2 regression |
| `tools/stream_profile.py` | Identical local TLS/SSE payloads with agent-only memory and CPU measurements |
| `conformance/` | Mock servers and behavioral/wire checks |
| `spec/` | Four-tool schema, system prompt, contract and upgrade semantics |
| `fixtures/median/` | Canonical tests used to seed and independently verify coding tasks |
| `runs/` | Ignored scratch directories; never source or retained evidence |

Examples:

```sh
python3 bench/tools/live.py --output docs/evidence/NEW/live --stage solo --agents zen
python3 bench/tools/feature_live.py --agents rust go c zen --output bench/runs/native-features
python3 bench/tools/report.py
```

To compare all eleven agents, follow the
[Pi baseline setup](baselines/pi/README.md), then use
`python3 bench/tools/live.py --output bench/runs/all-eleven --stage solo --repeats 3`.
This compares complete agents with their own system prompts and tools.
Solo/direct defaults include Pi; fleet defaults cover the native agents and
exclude Pi. Use `--agents pi c zen` for a subset. Native conformance and local
footprint tools retain their ten-agent scope; Pi has its own CLI regression test.

The report retains September 26 time, token-use and agent-memory observations
without numbered rankings. Matched capability profiles, request settings and
workload coverage have not been established. The feature acceptance contract
and benchmark protocol define the requirements for the next comparison.
September 24 live data stays in the report as dated historical evidence.
Published performance tables use real OpenRouter requests only. Offline unit and
protocol checks establish correctness, not performance scores. Historical mock
footprint and stress measurements remain archived and excluded from comparisons.

The first report table compares features extracted from pinned Pi documentation.
The second covers agent-file size, self-contained deployment, dependencies and
security boundaries. The third breaks runtime cost
into agent, tool and whole-job memory; CPU and elapsed time; and model calls,
input tokens and output tokens per successful task.
Reproduce the deployment inventory without model calls:

```sh
python3 bench/tools/deployment_inventory.py --output bench/runs/deployment.json
```

This inventories the local Linux builds and checks their artifact hashes against
the September 26 run. Binary/escript sizes exclude external runtimes and shared
libraries; Pi's size covers its installed npm tree and excludes Node. The report
generator reads the retained `docs/evidence/2026-09-26-pi-baseline/deployment.json`.

Live runs require `OPENROUTER_API_KEY` in the environment. The current model is
`stealth/space-bunny-alpha`. `live.py` uses streaming and forces HTTP/1.1 for Zen
and Zig in the standardized sweep. New live runs separate agent PSS from descendant tool PSS; the
whole-tree metric remains available. The report separately records direct HTTP/2 checks. Zen requires the
[required upstream toolchain](agent-zen/README.md) for HTTP/2 and live terminal support.

`--stream` requests incremental network responses; it does not guarantee live
terminal output for every agent. The current Rust, Go, C and Zen promptless modes display response chunks and shell output immediately; their batch modes print the completed answer.

`seed.sh` initializes a disposable directory. `live.sh` is the older one-agent
smoke helper and requires explicit `LIVE_KEY`, `LIVE_URL` and `LIVE_MODEL` to
select a provider. `run.sh`/`fleet.zen` support the historical process-per-agent
runner; the new live sweep also tests each implementation's in-process fleet.

See [the next benchmark protocol](../docs/benchmark-protocol.md) for the proposed
live-runtime and multi-task studies. They have not been run.

Rust, Go, C and Zen independently implement sessions, live interaction, history
inspection, branching, project prompt templates, project skills and manual
semantic summaries. `/branch N FILE` exports a completed assistant-response
prefix without changing the active session. Templates come from
`CWD/.pi/prompts/NAME.md`; skills come from `CWD/.pi/skills/NAME/SKILL.md`.
`/compact` uses the current model to summarize older context after three completed
user turns, retaining original messages and the two latest complete turns.
See the agents' local READMEs for syntax, persistence semantics and dependencies.
All eleven agents remain in the comparison tables.

The feature harness forwards requests to real OpenRouter and inspects file
effects, retained sessions, request contents and observable output timing. It
does not substitute model responses. The
[current feature evidence](../docs/evidence/2026-09-26-resources-final/README.md)
records acceptance and artifact provenance for the expanded implementations.
Historical runtime and deployment measurements belong to earlier builds; they
are not measurements of these new feature builds. These feature checks do not
establish a new performance ranking or full Pi parity.

All four also implement live steering, queued followups, HTTP/shell cancellation,
JSON lifecycle events, native RPC and in-process SDKs. See
[the automation protocol](spec/AUTOMATION.md) and each native SDK example.
Native executable extensions, switchable four-slot themes and pinned resource
bundles now complete the listed behavioral criteria; see [RESOURCES.md](spec/RESOURCES.md).
Extensions require explicit opt-in. Package commands install, list and remove
validated local bundles without API credentials; installed resources share the
project-resource parsers. These formats are not Pi TypeScript extensions or
npm/Git packages. Native protocols/APIs are not Pi-compatible, full terminal UI
and global discovery remain outside scope, and semantic summaries are explicit.
Zen SDK events remain buffered until submission returns. Matched runtime
benchmarks remain future work.
