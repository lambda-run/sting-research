# Use an agent

Build the engine you want with the [build guide](build-flags.md), then launch it:

```sh
./bin/agent --agent zen -C /path/to/repository
./bin/agent --agent c -C /path/to/repository
```

Supported engines: `c`, `go`, `rust`, `nim`, `ocaml`, `elixir`, `erlang`, `pony`,
`zig`, `zen`. `./agent` and `./zen-agent` are compatibility shortcuts. Python 3.10+
and a built native engine are required on Linux/POSIX.

Set `OPENROUTER_API_KEY` in the repository's ignored `.env.openrouter`, or pass
`--no-local-env` to use inherited environment variables. Repository configuration
wins by default, including over a stale shell key. Keys never enter session
files or the native engine's provider credentials. `OPENROUTER_URL` selects a
compatible chat-completions endpoint. The default model is Space Bunny Alpha
with low reasoning; `--model` and `--thinking` override those defaults.

## During a task

Answers appear as text arrives. Shell stdout and stderr appear while the command
runs. A wait message appears after five seconds without visible progress. Tool
arguments are shown when complete; their individual deltas are available in
JSON/RPC mode. Completion shows context bytes and provider-reported usage/cost;
missing cost information is shown as unavailable.

| Control | Action |
|---|---|
| Enter | Send a prompt, or queue steering for the next model request |
| Alt+Enter | Queue a follow-up after the task finishes |
| Escape or `/cancel` | Cancel the model request and native process group |
| Ctrl+T | Show/hide incoming thinking text, when the provider supplies it |
| Ctrl+O or `/tools` | Expand recent tool results |
| Up/Down | Recall prompts entered during this process |
| Tab | Complete an unambiguous file path |
| `/model ID` | Select the model for subsequent work |
| `/thinking LEVEL` | Select reasoning effort; provider support varies |
| `/session` | Show session location, context size, usage, and configuration |
| `/quit` | Cancel active work and exit |

Steering waits for the current native tool batch to finish. It does not interrupt
a file edit halfway through. Settings changes require the task to finish or be
cancelled. Cancellation stops the process group; deliberately detached processes
are outside that group. Shell commands run with your permissions.

## Save and continue

Sessions are saved atomically after complete messages/tool results, with private
file permissions under `~/.local/share/agentfleet/`. Set `AGENTFLEET_HOME` to choose
another location. They contain prompts and tool evidence, so treat them as your
working data.

```sh
./bin/agent -C /path/to/repository --continue
./bin/agent -C /path/to/repository --session /path/to/session.json
```

Use `/sessions` to list saved files, `/resume PATH` to switch, `/name NAME` to label
one, and `/new` to start another. `/tree` lists node IDs. `/branch NODE` continues
from a completed point while preserving other branches. `/fork` marks the current
head as the branch point. `/export output.html` exports the active conversation;
`.jsonl` exports all nodes. Exports refuse to overwrite an existing file.

Ancestor `AGENTS.md` files are loaded at session creation. The host retains full
capped tool observations until its context budget is reached, then asks the model
to summarize older history while preserving recent complete tool groups. Use
`/compact` manually or `--context-bytes N` to change the approximate byte budget.
Summarization consumes model tokens. On failure the original history is retained.
This is a byte budget, not an exact provider token count.

After interruption, unresolved tool calls are marked as interrupted before the
next run. The agent must inspect files before retrying: resuming a conversation
does not roll back or replay shell side effects. A native task still has its
engine's turn limit (normally 20).

## Scripts and applications

```sh
./bin/agent --agent go --mode print -p 'Inspect the failing tests'
./bin/agent --agent rust --mode json -p 'Explain this repository'
./bin/agent --agent zen --mode rpc
```

JSON and RPC stdout contain only newline-delimited JSON. RPC accepts one command
per line and returns a `response` with the same `id`; task events arrive alongside
responses. Read output continuously.

```json
{"id":1,"command":"prompt","text":"Run the tests and explain failures"}
{"id":2,"command":"steer","text":"Focus on parser tests"}
{"id":3,"command":"follow_up","text":"Summarize the changes"}
{"id":4,"command":"state"}
{"id":5,"command":"cancel"}
```

Session commands (`model`, `thinking`, `tree`, `branch`, `resume`, `export`, `new`,
`compact`, `name`, `sessions`) use `text` for their argument. Every emitted task
event has a session ID and increasing sequence number. See the
[event contract](../../bench/spec/INTERACTIVE.md).

Embed the same host from Python, running from the repository or with it on your
module search path:

```python
from agentfleet import Session, Runner

session = Session('/path/to/repository', engine='c')
runner = Runner(session, emit=lambda event: print(event))
exit_code = runner.run('Read the tests and fix the failure')
```

Callbacks can run on worker threads. `cancel()`, `steer(text)`, and
`follow_up(text)` may be called from another thread. One runner permits one task
at a time. Do not open the same session for writing in multiple clients.

## What is shared, what is native

The Python host manages UI, provider streaming, context, and session storage.
Each native engine owns its tool loop and executes read/write/edit/bash. It talks
to an authenticated loopback relay; the host forwards requests to the provider.
The host currently uses HTTP/1.1 to the provider; direct native HTTP/2 measurements
do not describe this path. A native `AGENT_SHELL` hook launches a small adapter that mirrors live output while
preserving the shell's bytes and exit status. The original shell remains Bash
for eight engines and `/bin/sh` for Zen and Zig.

This is the common interactive feature set, not a complete clone of Pi. It has no
extension/package ecosystem, fullscreen Markdown renderer, image attachments, or
fleet scheduler. The embedding API is Python. Native fleet mode and direct native
CLI behavior remain separate; the host runs one native process per user task.

Published CPU/memory benchmarks measure direct native engines. They **exclude
this host and shell adapter**. Do not use them to claim the interactive launcher
has the same footprint. The single [report](../report.html) distinguishes these
features from the native benchmark results.

Run the local streaming, session, control, and all-engine tool checks with:

```sh
python3 -m unittest discover -s tests -v
```

To repeat the real-provider feature check (uses model tokens):

```sh
python3 bench/tools/interactive_smoke.py --output bench/runs/interactive-check
```

The retained [validation evidence](../evidence/2026-09-25-interactive/summary.json)
records one verified coding task per engine; it is not a broad coding evaluation.
