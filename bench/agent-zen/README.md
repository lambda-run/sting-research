# Zen agent

Build with `zen build .` from this directory. The default uses speed optimization
and strips symbols; this keeps SSE parsing competitive while retaining a small
executable. Run `build/agent-zen-test` with an
absolute scratch-directory argument for the offline unit suite.

The default transport uses a persistent HTTP/2 connection when the provider
supports it. `ZEN_HTTP2=0` selects HTTP/1.1.

## Local configuration

On a new checkout, copy the template and enter your key:

```sh
cp .env.example .env.openrouter
chmod 600 .env.openrouter
${EDITOR:-vi} .env.openrouter
```

Run those commands from the repository root, only when creating the local
configuration for the first time. Alternatively export `OPENROUTER_API_KEY`
in your shell. The local configuration takes precedence when present.

## Try it on a repository

From the agentfleet root, run:

```sh
./zen-agent -C /path/to/your/repository
```

With no `-C`, the launcher uses your current directory. Enter a task at the
`agent-zen>` prompt; `/quit` exits. Interactive answers use SSE streaming.
Assistant text streams to stdout. Model/tool diagnostics and live shell output
use stderr. During silent waits, a progress actor reports the current phase and
elapsed time roughly every five seconds; empty provider deltas do not reset it.
Shell output appears as the child writes it, although the child may buffer its
own output. Model turns, tool starts, and returned output sizes remain visible.
Text is flushed as provider chunks arrive; this is not a simulated typing
animation. Short answers can arrive in one chunk, and time before the first
text depends on the provider.
The full conversation is retained. Each model request gets a separate copy
compacted to the existing 120,000-byte budget; compaction never rewrites the
saved transcript. Interactive requests remove old complete tool-call groups;
batch and fleet requests retain their existing compaction policy. Semantic summarization is available explicitly through `/compact`.
The default budget is 20 model turns per prompt. One turn can run multiple tools.
Increase it when launching a longer task:

```sh
./zen-agent --turns 100 -C /path/to/your/repository
# Equivalent default through the environment:
TURNS=100 ./zen-agent -C /path/to/your/repository
```

`--turns` overrides `TURNS` and must be positive. At the limit, interactive mode
returns to `agent-zen>` with its conversation retained; enter `continue` or a
new instruction for another turn budget. Batch/fleet tasks still return status 1
when they exhaust their budget. Quitting immediately after an unfinished prompt
also returns 1; completing a subsequent prompt returns 0. Use `--session FILE`
to persist the conversation or `--resume FILE` to continue it after exit.
The launcher reads `.env.openrouter` from agentfleet, so it also works when
invoked by absolute path from another repository. This file is ignored by Git;
use `.env.example` as the template on another machine. Keep its permissions at
`600`.

The configured model is `stealth/space-bunny-alpha`. The launcher selects `low`
reasoning effort for this model; OpenRouter currently defaults it to `max`, which
can spend minutes generating reasoning before an answer. Use
`REASONING_EFFORT=high ./zen-agent` (or `max`) when you want deeper reasoning.
Other models keep their provider default unless you set `REASONING_EFFORT`.
Supported settings come from [OpenRouter model metadata](https://openrouter.ai/api/v1/models).
Override the model for one run
with `ZEN_MODEL=provider/model ./zen-agent -C /path/to/repo`.

For a single noninteractive task:

```sh
./zen-agent --stream -C /path/to/repo 'Read the tests and explain the failing behavior.'
```

`--stream` enables the streaming network protocol in batch mode; the batch
answer is printed when the task finishes. File tools and shell commands operate
in the selected working directory; shell commands are unrestricted.

## Required toolchain

The current feature build requires [Zen commit
`3e8cc1e31`](https://github.com/lantos1618/zen/commit/3e8cc1e31d897c20595d7694f56d15c4a27fa58b)
plus [`patches/native-interaction.patch`](patches/native-interaction.patch).
HTTP/2 ownership fixes, streaming process sinks and periodic workers were
upstreamed earlier; interaction, RPC and resource execution still need this
additional patch.

Use a dedicated checkout so existing toolchain work stays intact:

```sh
git clone https://github.com/lantos1618/zen.git /path/to/zen-agentfleet
git -C /path/to/zen-agentfleet checkout 3e8cc1e31d897c20595d7694f56d15c4a27fa58b
git -C /path/to/zen-agentfleet apply /path/to/agentfleet/bench/agent-zen/patches/native-interaction.patch
make -C /path/to/zen-agentfleet build
cd /path/to/agentfleet/bench/agent-zen
/path/to/zen-agentfleet/zen build .
```

Do not substitute current Zen `main` for this pin yet. Commit `246eb9099`
replaced the C process implementation with Zen process policy and backend POSIX
bindings, removing the file this patch modifies. The September 27
[upstream audit](../../docs/design/zen-upstream-audit.md) records the compatible
baseline, the extracted standard-library change and remaining migration work.
The older files in `toolchain-patches/` reproduce earlier measurements only.

From the repository root, verify a real local TLS connection survives two model
turns, fragmented SSE frames, and a file-writing tool:

```sh
python3 -m unittest discover -s bench/tools -p test_zen_http2.py
```

This regression needs OpenSSL but no API key. Set `ZEN_TEST_BINARY` to test an
alternate binary, including a sanitizer build. Current interactive mode requires the upstream APIs above, even when
`ZEN_HTTP2=0` selects HTTP/1.1.

Results and limitations are in the [consolidated report](../../docs/report.html).

## Project instructions and sessions

The agent reads `AGENTS.md` from the filesystem root down to the canonical
working directory, in that order, into its initial system message. Use
`--no-context-files` to disable this. Resume preserves the saved system message;
`--no-context-files` explicitly replaces it with the base system prompt.
Instructions from subdirectories entered later by tools are not auto-discovered.

```sh
build/agent-zen --session /tmp/my-session.json -C /path/to/repo 'Inspect the failing test.'
build/agent-zen --resume /tmp/my-session.json -C /path/to/repo 'Continue the fix.'
build/agent-zen --resume /tmp/my-session.json -C /path/to/repo
```

`--session` refuses an existing destination. `--resume` validates the JSON
version, working directory, roles and complete tool-call/result groups before
changing the file. It restores the saved model, including when `MODEL` is set.
Both flags are mutually exclusive and unavailable with `--fleet`. Without either
flag, history remains in memory. Session paths are relative to the process's
launch directory, not `-C`.

Sessions use version 1 JSON with `cwd`, `model`, and OpenAI-format `messages`.
They are saved after each user prompt, complete tool group and final answer.
A nonblocking filesystem lock prevents simultaneous writers to the same session.
Writes replace the file atomically with mode `0600`; `realpath`, `mktemp`,
`chmod`, `mv`, `ln`, `test`, and `dd` are invoked with argument arrays, without
shell interpolation. New snapshots are published with a hard link that atomically
refuses any existing destination. Snapshot symlinks are rejected, and resume
opens with no-follow semantics to prevent a swapped symlink from being read.
These coreutils are additional deployment requirements for this implementation.
Atomic replacement prevents partial JSON, but this is not a power-loss durability
guarantee. An interrupted tool may have changed files before its result was saved.

Interactive commands:

- `/model NAME` changes the next request's model and saves the selection.
- `/export FILE` writes a session snapshot to a new path; existing files are refused.
- `/quit` and `/exit` exit. EOF also exits.
- End a line with a backslash to continue the same prompt on the next line.

This is the session and project-context foundation. Pi's full session-tree UI and automatic context summaries remain absent; native executable extensions are described below.

## Branches and project resources

`/history` prints zero-based message indices and roles to stderr. Use
`/branch N FILE` to save a conversation prefix through message N as a separate
session, then `--resume FILE` to work from it. N must identify an assistant answer
with no tool calls. The prefix is checked for complete tool groups; existing
files and symlink destinations are refused. Branches use the same exclusive lock,
atomic publication and `0600` permissions as sessions. Creating one leaves the
active conversation and original session unchanged. Quote paths containing spaces.

Project templates live directly in `CWD/.pi/prompts/NAME.md`. In batch or chat,
`/template NAME [ARGS]` strips optional YAML frontmatter, then substitutes `$1`
through `$9`, `$@`, and `$ARGUMENTS`. Missing positional arguments become empty;
the last two forms join all parsed arguments with spaces. Arguments support
single/double quotes and backslash escaping, with no shell execution, variable,
glob or command expansion. Unterminated quotes/escapes are errors.

Project skills live directly in `CWD/.pi/skills/NAME/SKILL.md`. Each requires
frontmatter containing a matching `name` and a nonempty, single-line `description`.
Plain or quoted scalar values are supported; full YAML and multiline metadata
are not. New conversations include a catalog containing only names and
descriptions, sorted by ASCII name. Skill bodies reach the model only when invoked
with `/skill:NAME [request]`, in batch or chat. The expanded user message includes
the skill body, its directory and the request. `/skills` lists descriptors.
`disable-model-invocation: true` hides a skill from the automatic catalog while
allowing explicit invocation; `/skills` labels it as manual only.

Names contain 1–64 lowercase ASCII letters, digits or hyphens. Resource files
must be valid UTF-8 and at most 1 MiB. Symlinks at `.pi`, resource directories or
files are rejected; bounded no-follow reads reject final-component symlink swaps.
Skill discovery additionally requires GNU `find`; sorting and parsing are native.
Like ordinary working-directory tools, resource access assumes trusted parent
directories rather than providing a filesystem sandbox.

On a new conversation, `--no-context-files` disables only AGENTS discovery;
the skill catalog remains available. Normal resume preserves its saved system
message and catalog. As documented above, explicitly combining resume with
`--no-context-files` resets the system message to the base prompt. Manual resource
invocation still works. Resource discovery is limited to the selected working
directory and its explicitly installed native packages. No user-global or ancestor resource directories, recursive skill discovery, automatic reload, or full Pi resource API are implemented.

## Semantic conversation summaries

After at least three completed user turns, `/compact` makes a dedicated request
to the current model to summarize older conversation history. The request carries
no tools, uses nonstreaming mode, and does not display summary response text on
the terminal. It asks the model to preserve facts, decisions, files, errors,
unresolved work and exact identifiers. A completed assistant answer must be the
last message when the command runs.

The last two complete user turns remain verbatim in subsequent requests. Earlier
messages are replaced only in requests by the historical summary; the full saved
transcript and `/history` indices remain intact. Existing request trimming then
applies to that projected conversation. This is explicit only: no automatic
summary threshold or background summarization is implemented.

Version 1 snapshots optionally carry `summary` and `summary_through`, the index
of the first retained message. These fields must appear together or both be
absent. Resume validates and restores both. A failed
summary request, empty response, tool-call response or failed atomic save leaves
the prior conversation state unchanged. `/export` preserves the summary, while
`/branch` clears it so the new prefix always begins with its original history.
This extra model request consumes provider time/tokens; the summary's factual
quality depends on the selected model.

## Live steering, followups and cancellation

Interactive input stays responsive during model requests and shell execution:

- `/steer TEXT` adds a user instruction before the next eligible model request,
  including when the current response ends with an answer rather than tools.
- `/followup TEXT` queues a separate prompt until the current work settles.
- `/cancel` interrupts the active HTTP connection and kills the active shell
  process group, including ordinary child commands in that group.

Ordinary prompts and other commands queue until the worker is idle. `/quit`,
`/exit`, and EOF stop accepting new input, then drain work already queued.
Multiline prompts still use a trailing backslash. The native reader accepts at
most 1 MiB per logical input line. Only the worker mutates conversation state.
Cancellation discards incomplete model output, supplies cancellation results for
unfinished tool calls, and saves a complete tool group before accepting more
work. Already completed filesystem changes are not rolled back. A cancelled
prompt returns status 130 if no later prompt completes successfully.

Cancellation shuts down sockets; the worker alone frees TLS state. A stopped
connection is retired, and later requests can use the existing HTTP/1.1 fallback.
Connect polling and retry backoff check cancellation at most every 50 ms. The
blocking system DNS resolver is an exception: cancellation is observed when it
returns. Shell children that deliberately escape their process group are outside
this process-group cancellation guarantee; this is not a sandbox.

This implementation requires the native interaction patch against toolchain
commit `3e8cc1e31d897c20595d7694f56d15c4a27fa58b`:

```sh
git -C /path/to/zenc checkout 3e8cc1e31d897c20595d7694f56d15c4a27fa58b
git -C /path/to/zenc apply /path/to/agentfleet/bench/agent-zen/patches/native-interaction.patch
cd /path/to/agentfleet/bench/agent-zen
/path/to/zenc/zen build .
```

The patch changes `std/proc/proc.c`, `std/proc/proc.zen`,
`std/net/socket.zen`, and `std/json/json_write.zen`. It adds a native pthread input queue, synchronized
cancellation handles, socket registration and shell process-group ownership.
There is no subprocess agent controller or shared language runtime. The existing
Zen compiler reads these standard-library sources when building the agent; no
compiler rebuild or code-generator changes are needed. Build dependencies remain
the Zen C backend, C compiler, POSIX/Linux pthread/process/socket interfaces and
OpenSSL. The earlier coreutils/resource-discovery dependencies still apply.

A provider response with no public assistant content and no tool calls is treated
as a retryable decode failure, including reasoning-only responses with a normal
stop marker. Retries remain bounded and cancellation-aware. Private reasoning is
never substituted for the missing public answer.

## JSON events, RPC and the native SDK

`--json` runs one prompt with model streaming and JSONL lifecycle events on
stdout. Diagnostics remain on stderr. `--rpc` accepts the bidirectional
[automation v1 protocol](../spec/AUTOMATION.md) on stdin/stdout and retains one
session. Both modes support session/resume and are solo-only; they are mutually
exclusive, and RPC rejects a positional prompt.

```sh
build/agent-zen --json -C /path/to/repo 'Read the project instructions.'
build/agent-zen --rpc --session /tmp/rpc-session.json -C /path/to/repo
```

Events are `turn_start`, `text_delta`, `tool_start`, `tool_end` and `turn_end`,
with monotonically increasing `seq` and the originating `request_id`. Completion
status is `completed`, `cancelled` or `error`. RPC supports `prompt`, `followup`,
`steer`, `cancel`, `state` and `quit`; requests receive a separate acknowledgment.
Malformed requests receive errors without terminating the session. RPC parsing
runs on a native Zen control thread while the conversation worker owns session
state. Events and responses share a native serialized writer. EOF and RPC `quit`
drain admitted prompt work; `quit` does not require stdin to close. Steering
requires active work and is applied at a valid model boundary. Cancellation uses
the same socket/process-group capability as the interactive terminal.

The supported in-process API is [src/sdk.zen](src/sdk.zen):

- `Session.create(env, allocator, Config(...))` creates a configured memory session.
- `session.subscribe()` returns a buffered `EventSubscription`.
- `session.prompt(id, text)` executes the same Agent submit/tool/transport loop.
- `subscription.next(allocator)` polls the next JSON lifecycle event; `None` means
  the queue is currently empty, not that the session has closed.
- `session.dispose()` closes the transport and releases the subscription queue.

Configuration includes cwd, model, endpoint, API key, reasoning effort, turn
budget, context files and HTTP/2 preference. Configuration strings are copied
into the caller-owned allocator. Keep that allocator alive until disposal. A
session permits one prompt caller at a time; subscription polling may run on a
separate native thread. Stop consumers before disposal. Event subscriptions
share one queue rather than broadcasting, and an undrained queue grows with the
number/size of events. SDK cancellation/steering handles are not yet exposed;
those controls are available through native CLI/RPC. SDK memory sessions use
project resources and the same history initialization but do not expose all CLI
persistence/branching commands as separate SDK methods yet.

Build the [host example](examples/sdk_host.zen) with `zen build .`, then run:

```sh
build/agent-zen-sdk-host -C /path/to/repo 'Create sdk-proof.txt containing ready.'
```

It uses `MODEL`, `OPENROUTER_URL`, `OPENROUTER_API_KEY` and optional
`REASONING_EFFORT`. The example subscribes before executing the live prompt,
prints collected lifecycle events, and disposes the session. It links the SDK
and Agent directly into one executable; no agent executable is launched. The
`src/examples/sdk_host.zen` symlink gives the example access to the toolchain's
conventional `src/` module namespace without copying the SDK or agent loop.
There is no standalone SDK shared library artifact; consumers build the native
source module with the same patched toolchain.

The retained native-interaction patch now also provides RPC raw-line framing,
queue injection/state inspection and synchronized machine output/event queues.
JSON request validation, response/event construction and SDK behavior are Zen
code. Public answer events never substitute reasoning for missing content, and
credentials are never serialized from SDK/CLI configuration.


## Native executable extensions, themes, and pinned packages

These are native formats from `bench/spec/RESOURCES.md`, not TypeScript extension
or npm/Pi package compatibility. CLI `--extensions` explicitly enables project
`.pi/extensions/NAME.json` and installed package manifests. Without opt-in no
extension executable is started and no extension tools enter model schemas.
SDK `Config.extensions: true` opts in; the example host maps
`AGENT_EXTENSIONS=1` to this field.

Each manifest supplies version 1, matching name, a literal command argv, tool
names/descriptions/object schemas, and lifecycle event subscriptions. Its first
command resolves within the manifest directory and must be a regular executable.
Native recursive schema validation rejects malformed types and property schemas,
duplicate names, built-in collisions, unknown events, and projects exceeding 32
extensions or tools. Manifests and individual resources are capped at 1 MiB.
Each submitted turn invokes `init`; tool execution appends `tool NAME` with raw
JSON arguments on stdin; subscribed hooks append `event EVENT` with public JSON
on stdin; every successfully initialized extension gets `shutdown`, including
on errors and cancellation. The process cwd is the project; `AGENT_EXTENSION_DIR`
is set per child without changing the host environment.

The native std process primitive uses literal `posix_spawn` argv, stdin/stdout/
stderr pipes, a 30-second deadline, and separate 1 MiB output caps. Each invocation
owns a process group. Cancellation kills active tool and ordinary hook groups; completion hooks
(`tool_end`, `turn_end`) and shutdown use fresh bounded contexts. Remaining group descendants are
killed before reaping the leader. Hooks and diagnostics go to stderr; tool output
enters history and lifecycle events. Public completion follows cleanup, so a
failed hook or cleanup cannot report successful completion. Extensions are trusted
host code with the agent's privileges and inherited environment, not a sandbox.
Children that deliberately create another process group escape this guarantee.

`--theme NAME` selects a local or installed theme for solo human mode;
`/theme NAME` switches while idle and `/theme off` restores unstyled output.
Matching name and all four `#RRGGBB` slots are required: `accent`, `text`,
`toolTitle`, and `error`. Invalid switches retain the previous theme. Selection
explicitly enables ANSI true-color even through pipes. Prompt/model status,
assistant text, tool diagnostics, and theme errors use these slots. JSON, RPC,
and SDK events never carry theme escapes; initial theme selection rejects
JSON/RPC/fleet modes.

Package commands run before API-key/model/session setup:

```sh
build/agent-zen -C /absolute/project --package-install /absolute/bundle.json --sha256 HEX
build/agent-zen -C /absolute/project --package-list
build/agent-zen -C /absolute/project --package-remove package-name
```

The data-only JSON bundle requires `schema_version: 1`, a safe name/version, and
at most 64 unique resource files. The SHA-256 pin covers the exact bundle bytes;
OpenSSL computes the digest in process. Bundles are capped at 8 MiB and each UTF-8
file at 1 MiB. Only prompts, skill frontmatter/body, theme/extension manifests,
and explicit `extensions/bin/NAME` executables are accepted. Invalid paths,
symlinks, malformed resources, and missing extension executables fail before
publication; installation never invokes scripts.

Installation locks `.pi/packages/.lock`, writes a private hidden staging directory
with 0700 directories and 0600 data/0700 executable files, records exact original
`.bundle.json` and `.sha256`, then uses Linux `renameat2(RENAME_NOREPLACE)` to
publish without replacing an existing install. Failed stages are removed.
Uninstall validates the stored pin, expected file contents and modes, path types,
and absence of unexpected entries, then atomically hides and removes only that
package. Modified installs require manual review; removal refuses them. Resource
lookup uses project-local files first, then packages sorted by name; skill catalogs
merge with first-name precedence, while extension/tool ambiguity is rejected.
Filesystem parents are trusted project directories, not a hostile-writer sandbox.

The reproducible native patch now adds bounded executable-resource invocation,
atomic package publication, and read-only JSON object member access for schema
validation. Build with a toolchain checkout at
`3e8cc1e31d897c20595d7694f56d15c4a27fa58b` plus the retained patch. Dependencies
include Linux/POSIX process and pthread interfaces, OpenSSL, and coreutils/find
(`test`, `dd`, `chmod`, `mktemp`, `find`, `dirname`, `stat`, `rmdir`, `rm`). There is
no helper agent process, Python runtime, shared agent loop, or install script.

RPC accepted work is published as active under the same native queue lock used
by immediate state, steering, and cancellation controls. Worker startup preserves
cancellation received before the first provider call. Completion releases or
reserves the next queued task exactly once.
