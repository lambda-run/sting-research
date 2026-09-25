# agentfleet

Ten independent native implementations of a Pi-style coding agent: read files,
edit code, run shell commands, and call a model until a task is complete.
One implementation per language; each owns its model transport, tool loop, and
context handling. Python scripts only run benchmarks, tests, and report generation.

## Use Zen

From this repository, launch an interactive session against your codebase:

```sh
./zen-agent -C /path/to/your/repository
```

Enter a task such as “Read the tests, fix the failing behavior, and run the
relevant tests.” Answers stream live, with model turns and tool activity shown.
Use `/quit` to exit. Without `-C`, Zen uses your current directory. For longer
work, use `./zen-agent --turns 100`. The default is 20 model turns per prompt;
reaching the limit returns to the prompt so you can enter `continue`.

For a new installation, follow the **[Zen setup guide](bench/agent-zen/README.md)**
to build the agent and configure your local OpenRouter key. Credentials stay in
an ignored `.env.openrouter` file. The agent can modify files and execute shell
commands; select a working tree you intend it to work on.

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
| `zen-agent` | Interactive launcher with local OpenRouter configuration |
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
