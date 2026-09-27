# C coding agent

Build with `make release`. The C agent retains its native OpenSSL HTTP/2/HTTP/1.1 transport, four file/shell tools and threaded fleet mode.

```sh
export OPENROUTER_API_KEY=...
export OPENROUTER_URL=https://openrouter.ai/api/v1/chat/completions
build/minagent-c -C /path/to/project -m provider/model --session /path/to/chat.json
build/minagent-c -C /path/to/project --resume /path/to/chat.json "Continue the task"
```

Without a prompt, the agent starts a line-oriented chat with retained conversation history and automatically requests SSE streaming. Model text is flushed to stdout as it arrives; shell stdout/stderr are combined and forwarded immediately to stderr while the full result remains in the transcript. A trailing backslash continues input onto the next line. Commands are `/quit`, `/exit`, `/model NAME` and `/export FILE`. Export writes a resumable JSON conversation and refuses an existing path. Options precede the prompt; use `--` for a prompt beginning with a dash. `--stream` requests streaming responses in batch mode while preserving its assembled final output. Fleet and batch output remain buffered. Chat does not print a second copy of an already streamed answer. If a stream fails after visible text, it reports the failure instead of automatically replaying a partial answer.

New conversations load `AGENTS.md` files from the filesystem root down to the canonical working directory, in that order. Missing files are skipped; unreadable, non-UTF-8 or files exceeding 1 MiB are errors. `--no-context-files` disables this discovery. Resumed conversations preserve their original system instructions; the flag does not remove instructions already saved in a transcript.

`--session FILE` creates a new session and refuses any existing target. `--resume FILE` requires a valid version-1 JSON document with the same canonical working directory, a model and a complete OpenAI-format message history. Invalid roles, malformed JSON, incomplete tool groups, duplicate tool-call IDs and unsupported versions are rejected before writing. Resume restores the saved model unless `-m` explicitly overrides it. Session and resume flags cannot be used with fleets.

Writes are atomic, use mode 0600, and occur at initialization, after complete tool groups and after final answers. A separate `.lock` file prevents concurrent writers; it remains after exit so the lock inode stays stable across atomic replacements. Do not delete that sidecar while an agent may still be running. Interruptions retain the last completed save. Full tool output and history are retained in the session; only a separate request copy is truncated or compacted for the model. Exports contain the same version, cwd, model and messages fields, plus optional semantic summary metadata. No API-key configuration is serialized, although conversation and tool output can themselves contain sensitive project data.

This is a native Pi-inspired subset: there is no session browser or graphical branching UI. Automatic request trimming uses deterministic truncation and can discard older groups across multiple user turns while preserving complete tool-call/result groups and the recent tail. Explicit semantic summaries are available through `/compact`. Tools still execute with the host user's permissions; project instructions and session persistence do not create a sandbox.

## Branches and project resources

`/history` lists zero-based transcript indices and roles on stderr. `/branch N FILE` exports the prefix ending at index N to a new resumable session. N must identify a settled assistant answer with no outstanding tool calls. The branch uses the same locking, 0600 permissions and atomic no-overwrite publication as export; it does not change the active conversation or its session. Quote a branch filename containing spaces. Open the branch separately with `--resume FILE` and the same `-C` directory.

Prompt templates live in `CWD/.pi/prompts/NAME.md` or installed native packages. Invoke `/template NAME [ARGS]` in chat, or pass the entire command as a batch prompt:

```sh
build/minagent-c -C /project '/template review "two words" urgent'
```

Template arguments recognize single quotes, double quotes and backslash escapes, without shell execution or variable expansion. `$1` through `$9` insert positional arguments; `$@` and `$ARGUMENTS` insert the space-joined argument list. Missing positional arguments become empty strings. Optional YAML frontmatter is removed before sending the expanded template to the model. This is the supported substitution subset; there is no general template expression language.

Skills live in `CWD/.pi/skills/NAME/SKILL.md` or installed native packages. A new conversation includes skill names and frontmatter descriptions in its system prompt, without skill bodies. `/skills` lists discovered skills on stderr. `/skill:NAME [request]` loads that skill's instructions into the user turn, with its directory and your request; this command also works as a batch prompt. `disable-model-invocation: true` omits a skill from the automatic catalog while keeping manual invocation available. Frontmatter supports scalar `name`, `description`, `disable-model-invocation`, and indented literal/folded descriptions. A declared catalog name must match its directory.

Resource names use 1–64 lowercase ASCII letters, digits or hyphens. Files must be regular UTF-8 text, at most 1 MiB, with no embedded NUL bytes. Symlinks may point within the appropriate project resource tree, but escaping that tree or the project is rejected. Missing or invalid explicitly invoked resources produce an error before any provider request. Resuming keeps the saved system catalog; manual invocations read the current project resource files. `--no-context-files` disables `AGENTS.md` discovery only and does not disable templates or skills.

There is no user/global resource directory discovery, general resource reload command, complete Pi template syntax, or automatic session browser. Native extensions, themes and pinned packages below use repository-specific formats, not Pi's TypeScript/npm interfaces.


## Semantic context summaries

After at least three completed user turns, `/compact` asks the currently selected model to summarize older conversation context. The current tail must be a settled assistant response. The request is nonstreaming, exposes no tools, and is not printed as a normal assistant answer. It asks the model to preserve facts, decisions, file changes, errors, unresolved work, constraints and exact identifiers.

The original `messages` array is never replaced or shortened. Successful compaction atomically saves optional version-1 fields `summary` and `summary_through`; the latter is the index of the first retained original message, at the start of the second-most-recent user turn. Subsequent requests contain the original system prompt, a clearly labeled historical summary, and the two most recent complete turns plus any newer messages. Existing request-size trimming then applies to this separate request copy.

Resume and export preserve the summary. Branches omit summary metadata and retain only their validated original-message prefix, so they never inherit facts from later turns. Malformed summary metadata is rejected on resume. A failed or empty summary response or failed save leaves the previous history and summary unchanged. This command makes a real provider request and can incur model usage; there is no automatic summarization threshold yet.


## Steering, follow-ups and cancellation

Interactive mode runs a native stdin supervisor alongside the conversation worker. The worker alone owns conversation state, persistence and model connections. Ordinary prompts and session/resource commands queue while it works; `/followup TEXT` explicitly queues a later user turn. `/steer TEXT` joins the current turn at its next model-request boundary, after any complete tool-result group. Steering already pending when a final answer arrives triggers another model request before the turn settles. At idle, steering becomes the next ordinary prompt.

`/cancel` targets the current turn's generation. It interrupts an active HTTP socket and kills the active shell process group, including child commands such as `sleep`. The worker cleans up its own TLS connection, reaps terminated shell processes, supplies explicit canceled results for all unfinished tool calls in the current group and saves a settled canceled turn. Later queued prompts remain usable. Steering belonging to the canceled turn is discarded; queued follow-ups remain. Cancellation cannot undo file changes or other side effects that already happened, and independently detached processes are outside the shell process group.

Ctrl-C requests cancellation while work is active and keeps the CLI alive at idle. `/quit`, `/exit` and EOF stop accepting input but drain previously queued work; use `/cancel` first when you want to stop the current operation. Batch and fleet invocations retain their existing execution behavior. Local file operations and native hostname resolution finish at their ordinary boundaries; active network I/O, connection polling and shell execution are interruptible.

Provider responses containing only private reasoning, empty text or whitespace and no tool calls are retryable decode failures. They never become successful assistant turns, and private reasoning is never printed or substituted for the missing public answer. These retries use the existing bounded backoff and remain cancelable.


## Automation and native SDK

`--json PROMPT` runs one streamed batch task and emits only JSON objects on stdout, one per line. Events are `turn_start`, `text_delta`, `tool_start`, `tool_end` and exactly one settled `turn_end` per started prompt. Every event has an increasing `seq` and `request_id` (`cli` for this mode). `turn_end.status` is `completed`, `cancelled` or `error`, with the final public `text` and an optional error. Tool events include their call ID, name and arguments or output. Diagnostics remain on stderr; provider reasoning and API-key configuration never become event fields.

`--rpc` accepts newline-delimited JSON requests and keeps one native session. Requests require nonempty string `id` and `method` fields. Methods are `prompt` and `followup` with `text`, `steer` with `text`, `cancel`, `state` and `quit`. Responses have `type: "response"`, the matching `id`, `ok`, and optional `error` or `state`. State reports `busy`, `queued` and `model`. Prompt acknowledgment is separate from its lifecycle events, whose `request_id` matches that prompt request. Malformed input produces an error response without terminating the session. Cancel and steer require active work. Quit and EOF drain queued work, and quit does not require the host to close stdin. This is the repository's RPC v1, not Pi's wire protocol or JSON-RPC 2.0.

An accepted prompt counts as busy before the conversation worker wakes. Immediate cancel/steer requests target that prompt, and its controls are retained when the worker starts it. Additional prompts remain FIFO follow-ups; cancellation does not erase them.

```sh
build/minagent-c -C /project --json 'Inspect the project'
build/minagent-c -C /project --session /tmp/rpc-session.json --rpc
# Send JSON lines to the running RPC process:
# {"id":"p1","method":"prompt","text":"Inspect the project"}
# {"id":"s1","method":"state"}
# {"id":"q1","method":"quit"}
```

`--json` and `--rpc` are mutually exclusive and reject fleet mode. JSON batch mode requires a prompt; RPC rejects positional prompts. Session/resume flags, project resources and saved summary state use the same native core. Hosts must continuously drain stdout and keep event callbacks brief; output uses ordinary stream backpressure.

`make release` builds the CLI, `build/libminagent.a` and `build/sdk_host`. The supported C API is in `agent.h`: `minagent_create`, synchronous `minagent_prompt`, `minagent_cancel`, `minagent_steer` and `minagent_destroy`. The host supplies cwd, model, endpoint, API key and a callback receiving each serialized JSON event. There is no subprocess agent or alternate SDK conversation loop.

```sh
# Set OPENROUTER_API_KEY without putting its value in the command line.
export MODEL=stealth/space-bunny-alpha
export OPENROUTER_URL=https://openrouter.ai/api/v1/chat/completions
build/sdk_host /project 'Use write to create sdk-proof.txt containing READY, then reply DONE'

# Link another C host against the same core:
gcc -std=gnu17 -pthread -Ibench/agent-c host.c bench/agent-c/build/libminagent.a \
  $(pkg-config --libs openssl jansson libnghttp2) -o host
```

The SDK supports one live configured session per process. Create, submit and destroy it on the same worker thread. Another host thread may call cancel or steer while a prompt runs, but no API call may race destruction; join host threads before disposing. The callback string is borrowed for the duration of the callback. Copy it to retain it, and do not recursively submit or destroy from a callback. SDK sessions are in-memory; CLI session files remain the supported persistence interface. The SDK temporarily ignores SIGPIPE and enables Linux child-subreaper behavior while alive, restoring the previous settings on disposal. It does not install a stdin reader or SIGINT handler in the host.

The library reuses the CLI's OpenSSL, Jansson, nghttp2, pthread and Linux process APIs. It introduces no language runtime or new application library dependency; `libminagent.a` is an additional build artifact and excludes those dynamically linked dependencies. This SDK is a bounded native API, not Pi SDK compatibility.

## Extensions, terminal themes and pinned native packages

The exact formats are in [the native resource contract](../spec/RESOURCES.md). `--extensions` opts into trusted executable manifests in `.pi/extensions/NAME.json` and installed packages. Without this flag, extension code does not execute and extension tools do not enter model schemas. SDK hosts opt in with `minagent_config.extensions = 1`; the supplied `sdk_host` example enables this only when `AGENT_EXTENSIONS=1`.

Each submitted turn invokes `init`, subscribed `event EVENT` hooks, custom `tool NAME` calls, and `shutdown` for every successfully initialized extension. Commands use literal argv; the executable is confined to its resource directory and runs in the project cwd, with `AGENT_EXTENSION_DIR` identifying that directory. Hooks receive public JSON events, and tools receive their raw JSON argument object on stdin. Tool stdout becomes a normal retained tool result; hook output and process diagnostics go to stderr. Lifecycle and cleanup failures are reported and prevent a successful turn status. No credential configuration or private reasoning is added to hook payloads.

Manifest and executable files are bounded to 1 MiB. At most 32 extension manifests and 32 custom tools are accepted across the project and packages. Duplicate extension/tool names, built-in collisions, unsupported events and malformed object schemas are errors before a model request. Schema validation recursively checks nested properties, composition and common constraint types, with a depth limit of 24. Each invocation has a 30-second deadline and a combined stdout/stderr limit of 1 MiB. Cancellation kills the active process group; an early-exiting leader also triggers cleanup of remaining descendants. Shutdown runs with a fresh bounded context. Executables are opened and checked within the resource directory before descriptor-backed execution. Resource readers open nonblocking before rejecting nonregular files, so a FIFO cannot stall that check. These are trusted host processes with the host account's permissions, not sandboxed code or a shared agent runtime. Existing built-in tool limits remain unchanged.

`--theme NAME` selects `.pi/themes/NAME.json` or a package theme in solo human mode. `/theme NAME` switches while idle; `/theme off` restores plain output. Themes define four six-digit hex colors: `accent`, `text`, `toolTitle`, and `error`. Prompts/status, assistant output and tool output use these colors; invalid selection reports an error and preserves the previous theme. Explicit selection enables ANSI true-color output even through a pipe. JSON/RPC modes reject `--theme`, and SDK events remain unstyled. This is a four-slot terminal palette, not Pi's complete interactive UI theme system.

```sh
build/minagent-c -C /project --package-install resources.json --sha256 EXACT_BUNDLE_SHA256
build/minagent-c -C /project --package-list
build/minagent-c -C /project --extensions --theme ocean
build/minagent-c -C /project --package-remove example
```

Package operations run before credential or session setup and reject prompts or runtime/session flags. A native JSON bundle pins its exact bytes with mandatory SHA-256; installs never run scripts. Bundles contain at most 64 files, each UTF-8 and at most 1 MiB, with an 8 MiB bundle cap. Only the contract's template, skill, theme, extension-manifest and optional executable extension-bin paths are accepted. Resource parsers validate supported syntax before publication. Extraction uses private staging directories, mode 0600 files (0700 executable files), descriptor-relative operations without symlink traversal, a cooperative package lock and atomic no-overwrite publication under `.pi/packages/NAME`. The original bundle and pin are retained as `.bundle.json` and `.pin`.

Lookup prefers local resources, then packages sorted by name. Skill catalogs merge with that precedence; extension/tool name ambiguities are rejected. Removal validates stored metadata, exact file contents, executable bits and the expected tree before deleting that package; modified, unexpected or symlink entries cause refusal. Existing package names require explicit removal before a new install. The lock coordinates native install/remove writers; trusted extensions and users retain their ordinary host access. Packages are native resource bundles, not npm or Pi package compatibility.
