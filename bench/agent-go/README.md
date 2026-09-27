# Go agent

Build requires Go 1.24 or later for rooted resource-file access.

Build with `go build -trimpath -ldflags='-s -w' -o build/minagent-go ./cmd/minagent-go` on Linux. The Go implementation uses the standard library for its four tools, OpenRouter requests, optional SSE transport, fleets and conversation state.

```sh
export OPENROUTER_API_KEY=...
./build/minagent-go -C /absolute/project -m MODEL --session conversation.json "Inspect this project"
./build/minagent-go -C /absolute/project --resume conversation.json "Continue with the fix"
./build/minagent-go -C /absolute/project --resume conversation.json
```

Without a positional prompt, the agent reads an interactive conversation from stdin. Model text is displayed as SSE deltas arrive, and shell output appears while the command runs. Batch and fleet output remain buffered. End a line with a backslash to continue it. Commands: `/quit`, `/exit`, `/model NAME`, `/export FILE`. Export creates a new version 1 JSON snapshot and refuses an existing destination. `-m` explicitly overrides the saved model; otherwise resume retains it.

New conversations load `AGENTS.md` from filesystem root to the canonical working directory. `--no-context-files` disables discovery and, on resume, resets the saved system prompt to the base prompt. Resume otherwise retains the original instructions. Fleet workers discover their own ancestor instructions; session options are solo-only. Relative snapshot/export paths resolve from the launch directory, not `-C`.

Snapshots contain `version`, canonical `cwd`, `model` and OpenAI-format `messages`. A nonblocking sidecar lock is held for the invocation. Snapshot symlinks and nonregular files are rejected. New-session and export publication uses an atomic no-overwrite hard link; updates use atomic rename. Files are mode 0600 and synced, including the parent directory. Empty `.lock` files remain deliberately, avoiding lock-inode races. Invalid versions, working-directory mismatches, malformed tool-call pairs, misplaced IDs, invalid call types and unknown JSON fields are rejected before changing the snapshot.

Snapshots retain the transcript; request compaction edits a copy and can remove older user/assistant/tool groups across conversation turns. Tool results still have a 30,000-byte cap. Credentials and HTTP headers are not session fields, but user messages and tool output can contain secrets. Saves occur after complete tool groups and final responses; interrupted tools may have side effects beyond the last snapshot. Resume does not guarantee exactly-once execution.

This is a partial interactive foundation, not full Pi parity. It has no full terminal UI, image input or automatic context summaries. Native executable extensions and resource packages are described below. Truncated streamed responses may leave text visible; retry notices identify it as incomplete. Shell commands run with the user's host permissions.

Project resources and branches:

- `/history` shows zero-based message indices. `/branch N FILE` saves history
  through a settled assistant response to a new locked snapshot, without changing
  the active session. Continue that branch in a new process with `--resume FILE`.
- `.pi/prompts/NAME.md` in the working directory supplies `/template NAME [ARGS]`.
  Single/double quotes and backslashes group arguments without executing them.
  `$1` through `$9`, `$@` and `$ARGUMENTS` expand once. Optional scalar YAML
  frontmatter is stripped. Other Pi substitutions and `/NAME` shortcuts are not
  implemented.
- `.pi/skills/NAME/SKILL.md` supplies `name` and `description` scalar frontmatter.
  New sessions advertise descriptions only. `/skills` lists them;
  `/skill:NAME [request]` loads the full instructions with their directory context.
  `disable-model-invocation: true` hides the automatic catalog entry but still
  allows explicit invocation. Template and skill invocation also work as batch
  prompts. Ordinary resume preserves its stored catalog. `--no-context-files`
  disables AGENTS discovery on new sessions, while skill discovery remains active.

Resource names use lowercase letters, digits and hyphens (maximum 64 characters).
Files must be UTF-8, at most 1 MiB, and resolve inside the project. Only the current
project's conventional directories are searched; user/global directories,
recursive discovery, reload, packages and full YAML semantics are not implemented.

`/compact` explicitly requests a model-generated summary after at least three
completed user turns. It keeps the original messages in the snapshot, adding
optional `summary` and `summary_through` metadata. Subsequent model requests use
that historical summary and the two latest complete turns. Resume retains the
summary; a branch clears it and keeps its full transcript prefix. Provider failures and failures before snapshot publication leave the previous
summary intact; a post-publication sync error means durability is uncertain. There is no automatic summary
threshold yet; existing request trimming remains a separate fallback.

Active interaction controls:

- `/steer TEXT` supplies guidance at the next model boundary. If it arrives as a
  final answer finishes, it still receives a subsequent model turn.
- `/followup TEXT` queues a new task until the active task settles. Ordinary
  prompts and session/resource commands are also queued in arrival order.
- `/cancel` or Ctrl-C cancels the active HTTP request and the shell process group.
  Tool-call groups receive explicit results before saving; later prompts remain
  usable. Cancellation cannot undo earlier file changes, and descendants that
  detach into separate process groups require stronger external isolation.
- `/quit` and EOF drain work already queued before exiting. Cancellation affects
  the active task; queued followups remain queued.

The implementation uses native Go contexts and a single session-owning worker.
It does not start another agent process or add a third-party runtime. Blocking
local filesystem operations finish at their native boundaries.

Automation and embedding:

- `--json PROMPT` streams public lifecycle events as JSONL on stdout, including
  model text, tool start/end and one terminal status. Diagnostics use stderr.
- `--rpc` accepts the native version 1 JSONL protocol described in
  [`AUTOMATION.md`](../spec/AUTOMATION.md). Requests carry `id`, `method` and,
  where needed, `text`. Prompts/followups are queued; state, active steering and
  cancellation remain available. `quit` drains earlier work and exits without
  requiring stdin EOF. This protocol is not Pi wire compatible.
- Import module `agent-go` as `agent` to call `New(Options)`,
  `Client.Submit(context.Context, prompt)`, `Cancel`, `Steer`, `State` and `Close`.
  `Options` provides working directory, model, endpoint, API key, optional
  persistent session/resume settings and an `OnEvent` callback. The library
  executes the same native conversation loop, transport and tools as the CLI.
  It does not spawn a CLI or a helper runtime. It uses only the Go standard library.
- One client allows one active `Submit`. Separate clients are independent.
  `Cancel` and `Steer` are safe from other goroutines or an event callback.
  Callbacks run synchronously and should return promptly; they must not call
  `Submit` or `Close` recursively. `Close` cancels active work, waits for it and
  releases the session lock. Tool side effects already performed are retained.

Build the embedding example with
`go build -trimpath -ldflags='-s -w' -o build/sdk-host ./examples/sdk_host`.
Run `build/sdk-host /absolute/project MODEL 'PROMPT'` with OpenRouter configuration
in the environment. Its stdout is the SDK event callback encoded as JSONL.

RPC now prepares each submission synchronously before launching its worker: a reported active task already has its cancellation and steering state. The SDK closes its steering gate atomically with the final drain and before `turn_end` callbacks, so late steering is rejected instead of silently discarded. Each SDK client owns its HTTP transport; `Close` waits for active work and closes that client's idle connections without closing another client's pool. Repeated `Close` calls remain safe; calling it recursively from a synchronous event callback remains unsupported.

## Extensions, themes and pinned resource packages

`--extensions` explicitly enables trusted executable extensions from
`.pi/extensions/NAME.json` and installed resource packages. Manifests register
new model tools and subscribe to `turn_start`, `tool_start`, `tool_end` and
`turn_end`. Each submission initializes the extensions, invokes tools and hooks,
and shuts down successfully initialized extensions even on failure/cancellation.
The native Go loop owns model requests, sessions and control; extensions supply
individual tools/hooks through bounded native subprocess calls.

The executable argv, JSON manifests, stdin payloads, output limits and lifecycle
are specified in [RESOURCES.md](../spec/RESOURCES.md). Invocation deadlines are
30 seconds, combined stdout and stderr are capped at 1 MiB, and active cancellation
kills the extension process group. Hook and cleanup failures are reported and
produce an error outcome. Extensions run as the host account, inherit its
environment and can access project data; they are not a sandbox. Built-in tool
collisions and malformed manifests are rejected before model requests. Extension
hooks are observational; this is not Pi's TypeScript API or custom UI surface.

SDK clients opt in with `Options{EnableExtensions:true}`. The SDK host example
maps `AGENT_EXTENSIONS=1` to that option; the CLI still requires `--extensions`.
Fleet mode does not support extension opt-in.

Use `--theme ocean` or `/theme ocean` to select `.pi/themes/ocean.json` (or an
installed theme). `/theme off` restores plain output. The native palette has
four `#RRGGBB` slots: accent, text, toolTitle and error. Explicit theme selection
emits ANSI true color even when piped. Invalid selection leaves the current theme
active. Themes are for human solo mode and never color JSON/RPC/SDK events.
This is a small terminal palette, not the complete Pi theme/editor system.

Package commands do not require API credentials:

```sh
./build/minagent-go -C /project --package-install resources.json --sha256 EXACT_SHA256
./build/minagent-go -C /project --package-list
./build/minagent-go -C /project --package-remove example
```

Bundles are native JSON documents with pinned exact bytes, name/version and
bounded UTF-8 resource files. They are not npm archives or Pi package.json files.
Install parses resources, extracts into a private staging directory and publishes with atomic no-overwrite rename
under `.pi/packages/NAME`; package operations coordinate through a nonblocking
`.pi/packages/.lock`. Existing names are never upgraded implicitly. No install
scripts run. Local resources take precedence, followed by packages sorted by
name. Installed resources use the same skill/template/theme/extension parsers.
Package discovery checks the recorded bundle, pin and file contents. Removal
refuses modified, missing, unexpected or symlinked content. The package lock
coordinates native package writers; it does not isolate an adversarial process
with the same account and direct filesystem access.
