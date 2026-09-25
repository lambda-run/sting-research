# agentfleet

Ten implementations of a small coding agent: read files, edit code, run shell
commands, and call a model until a task is complete.

## Use an agent

```sh
./bin/agent --agent zen -C /path/to/your/repository
./bin/agent --agent c -C /path/to/your/repository
```

All ten engines share live answers and shell output, cancellation, steering,
saved sessions, model controls, and context summarization. `./agent` defaults to
Zen; `./zen-agent` remains a compatibility shortcut. Use `/help` for controls,
`/quit` to exit, and `--continue` to resume your last session.

Build your engine with the [build guide](docs/guides/build-flags.md). Configure
OpenRouter in the ignored `.env.openrouter`; this repository configuration takes
precedence over shell credentials. Use `--no-local-env` to select shell credentials.
See the [usage guide](docs/guides/interactive.md) for setup details, commands,
JSON/RPC modes, and the Python embedding API.

The interactive host adds Python processes and a local transport relay. Native
benchmark measurements exclude that overhead. The native agents still perform
the tool calls and edits. Shell commands run with your permissions.

## Results and development

- **[Consolidated report](docs/report.html):** real task results, memory and CPU,
  streaming comparisons, feature support, and limitations.
- [Benchmark commands](bench/README.md): run measurements and regenerate the report.
- [Build guide](docs/guides/build-flags.md): native build and test commands.
- [Agent contract](bench/spec/GOAL.md): shared behavior and tool specifications.

The benchmark currently repeats one small coding task. Passing it does not
establish broad engineering capability or production fleet readiness.

## Repository layout

| Path | Contents |
|---|---|
| `bin/agent` | Shared launcher for all engines |
| `agentfleet/`, `tests/` | Interactive host, shell adapter, and integration checks |
| `bench/agent-*/` | Agent implementations and native tests |
| `bench/tools/` | Benchmark runners, measurements, and report generation |
| `bench/spec/`, `bench/fixtures/` | Shared contract and canonical task tests |
| `bench/conformance/` | Protocol mocks and behavioral checks |
| `bench/runs/` | Ignored scratch output and trial checkouts |
| `docs/report.html` | The single maintained results report |
| `docs/evidence/` | Metrics, provenance, and reproduction instructions |
| `docs/design/`, `docs/archive/` | Optional design references and historical notes |

Keep generated workspaces, binaries, and routine per-run logs out of Git.
Retain the compact evidence needed to reproduce the report. See
[documentation navigation](docs/README.md) for reference material.
