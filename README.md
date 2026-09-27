# agentfleet

Compare ten small coding-agent implementations with **Pi**, an existing coding
assistant. Each connects an AI model to files and commands so it can read code,
make changes and run tests.

**[Open the agent comparison](docs/report.html#features).** Three tables cover:

- **Feature completeness:** a Pi-derived checklist, with an explicit source finding and live acceptance criterion for every feature and agent.
- **[Runtime cost](docs/report.html#runtime-cost):** agent, tool and whole-job memory;
  CPU, elapsed time, model calls, and separate input/output tokens per task.
- **Agent size:** the executable or installed package, with its size scope stated.
- **Self-contained deployment:** whether a separate runtime or libraries are needed.
- **Dependencies:** what must be installed, packaged and patched.
- **Security:** file-tool restrictions, shell access and extension execution.

Pi has the broadest interactive product surface here. The native agents now cover
the listed behaviors with documented subsets; smaller footprints do not establish
equivalent functionality or better efficiency. Go and Rust need only OS libraries beyond
their binaries; the others need additional libraries or runtimes. None of these
agents is a complete sandbox.

The language names identify implementations, not different AI models. “Fleet”
means independent jobs running in the same process; it does not mean coordinated
agents working on a shared project.

## Native feature implementations

Rust, Go, C and Zen are the current feature-development focus. Each implements
its own project-instruction discovery, interactive conversation, streamed text
and shell output, saved sessions, resume, model switching and JSON export. All
four also implement history inspection, branches, project prompt templates,
project skills and explicit model-generated context summaries. They also support
active steering, queued followups, cancellation, JSON events, RPC and a native
in-process SDK. The comparison
continues to cover all eleven agents; this implementation work focuses on four.
See the [Rust](bench/agent-rs/README.md), [Go](bench/agent-go/README.md),
[C](bench/agent-c/README.md) and [Zen](bench/agent-zen/README.md) usage guides.

Use `--session FILE` to create a conversation and `--resume FILE` to continue it
with the same `-C` working directory. Omit the task prompt to chat. Commands are
`/model NAME`, `/export FILE` and `/quit`; a trailing backslash continues input.
Project instructions load from ancestor `AGENTS.md` files unless disabled with
`--no-context-files`.

Use `/history` to find a message index and `/branch N FILE` to create a separate
session ending at a completed assistant answer. Branching leaves the active
conversation unchanged; open the new file with `--resume FILE`.

Project resources live under the working directory's `.pi` folder:

- `/template NAME [ARGS]` expands `.pi/prompts/NAME.md`, with quoted arguments
  and positional substitutions.
- `/skills` lists `.pi/skills/NAME/SKILL.md` resources. New conversations include
  skill descriptions; `/skill:NAME [request]` loads the selected instructions.
- `/compact` makes a real model request to summarize older context after three
  completed user turns. It retains the original messages and the latest two
  whole turns, saving summary metadata for subsequent requests and resume.

Use `/steer TEXT`, `/followup TEXT` and `/cancel` while a task runs. `--json PROMPT`
emits public lifecycle events; `--rpc` serves the documented native JSONL
[automation protocol](bench/spec/AUTOMATION.md). Each language has a buildable
SDK host example that uses the same native agent loop in process.

The remaining resource capabilities are now implemented natively:

- `--extensions` opts into executable custom tools and lifecycle hooks.
- `--theme NAME`, `/theme NAME` and `/theme off` control terminal palettes.
- `--package-install BUNDLE --sha256 HASH`, `--package-list` and
  `--package-remove NAME` manage pinned resource bundles without API credentials.

See [the resource contract](bench/spec/RESOURCES.md) for formats and execution
limits. Installed packages supply skills, templates, themes and executable
extensions. Each language owns its implementation; no shared agent runtime is
required. SDK hosts support explicit extension opt-in.

These are verified native subsets of Pi. Full terminal UI, automatic summaries,
global resource discovery and Pi TypeScript/npm/Git/RPC/SDK compatibility remain
outside the implemented scope. Zen SDK events are buffered until submission ends.

See the [current feature evidence](docs/evidence/2026-09-26-resources-final/README.md)
for real OpenRouter acceptance and build provenance. Historical runtime and
deployment measurements describe earlier builds; they do not measure the cost
of these new feature builds. [Current artifact sizes and dependencies](docs/evidence/2026-09-26-resource-builds/README.md) are recorded separately. A matched performance comparison remains to be run.

## Try Zen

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

## Evidence and development

- **[Agent comparison](docs/report.html#features):** features, runtime cost, size, deployment requirements and security.
- **[Supporting measurements](docs/report.html#rankings):** all eleven agents,
  separate minimal-runner observations and the Pi product baseline.
- **[Upstream Pi baseline](bench/baselines/pi/README.md):** pinned pi.dev CLI and
  source, compared with the native agents on the same coding task.
- [Benchmark commands](bench/README.md): run measurements and regenerate the report.
- [Build guide](docs/guides/build-flags.md): native build and test commands.
- [Agent contract](bench/spec/GOAL.md): shared behavior and tool specifications.

Runtime figures come from repeated runs of one small coding exercise. They do
not establish production costs or general coding ability. The unranked observations retain
failed trials and their original dates. Comparable capability profiles and
request settings must be established before publishing performance rankings. Deployment facts come from a
[local artifact and dependency inventory](docs/evidence/2026-09-26-pi-baseline/deployment.json).

## Repository layout

| Path | Contents |
|---|---|
| `zen-agent` | Interactive launcher with local OpenRouter configuration |
| `bench/agent-*/` | Agent implementations and native tests |
| `bench/baselines/pi/` | Pinned upstream Pi package, source provenance, and setup |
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
