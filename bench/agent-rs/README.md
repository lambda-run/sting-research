# Rust agent

Build with `cargo build --release` (Rust 1.89 or newer; Linux). The native Rust loop supports the existing four tools, optional SSE transport and concurrent fleets, plus a first conversation foundation:

```sh
export OPENROUTER_API_KEY=...
./target/release/minagent-rs -C /absolute/project -m MODEL --session conversation.json "Inspect this project"
./target/release/minagent-rs -C /absolute/project --resume conversation.json "Continue with the fix"
./target/release/minagent-rs -C /absolute/project --resume conversation.json
```

Without a positional prompt, stdin becomes a conversation. This mode requests SSE and prints model text deltas immediately; shell stdout and stderr are forwarded while the command runs, with their output retained for the model. Batch and fleet output remain buffered. A trailing backslash continues a prompt on another line. `/quit` and `/exit` leave, `/model NAME` changes the next request's model, and `/export FILE` writes a version 1 JSON snapshot without overwriting any existing file. An explicit `-m` overrides the model on resume; otherwise the snapshot's model is retained. Relative session and export paths are relative to the launch directory, not `-C`.

New conversations read `AGENTS.md` from filesystem root through the canonical working directory, in that order, into the system prompt. `--no-context-files` disables this loading. Resume preserves the stored system prompt; with `--no-context-files` it resets that prompt to the base instructions. Fleet workers load the instructions applicable to their own directories. `--session` and `--resume` are mutually exclusive and cannot be combined with `--fleet`.

Snapshots contain `version`, canonical `cwd`, `model`, OpenAI-format `messages`, and optional semantic-summary metadata. New sessions refuse existing files; resume rejects malformed state, unsupported versions, a different working directory, and incomplete or unpaired tool calls. Snapshots use mode 0600, a synced temporary file and atomic publication. A sidecar `.lock` uses a nonblocking process lock held for the invocation; the empty lock file remains to avoid inode races. Credentials and HTTP headers are not snapshot fields. Conversation and tool contents may still contain secrets supplied by the user or read from project files.

The transcript is retained while each model request compacts a separate copy. Snapshots are saved before a user request, after a complete assistant/tool-result group, and after the final response. Individual tool output still has the existing 30,000-byte cap. Interrupted tools can have filesystem side effects beyond the last saved group: resume does not promise exactly-once execution. Automatic request trimming still truncates older results; explicit `/compact` can create a model-written semantic summary. This remains a partial interactive implementation without a full terminal UI. A failed streamed response can leave partial text visible; retry diagnostics identify it as incomplete. Executable extensions are described below; image input remains unsupported. Shell tools execute with the user's host permissions.


## Branches and project resources

`/history` lists zero-based message indices and roles on stderr. `/branch N FILE` creates a new locked, atomic mode-0600 snapshot containing messages through index N. N must identify an assistant response without tool calls; incomplete tool groups cannot be exported. The active conversation is unchanged. Use `--resume FILE` to continue the branch; this is a file-based branch, not a navigable session tree. Branch exports clear any summary metadata and retain the full original prefix. Quoted output filenames are supported.

Local templates live at `<cwd>/.pi/prompts/NAME.md`, followed by templates from installed packages. `/template NAME [ARGS]` loads a template, strips optional frontmatter, and substitutes `$1` through `$9`, `$@`, and `$ARGUMENTS`. Arguments support single/double quoting and backslash escaping; they are never executed as shell text. Unknown placeholders remain literal, missing positional arguments become empty strings, and substitutions are not recursively expanded. In batch mode, pass the complete command as one quoted positional prompt to preserve its inner argument grouping:

```sh
./target/release/minagent-rs -C /project -m MODEL '/template review "two words" src/main.rs'
```

Local skills live at `<cwd>/.pi/skills/NAME/SKILL.md`; installed native packages also contribute skills, after local precedence. Each requires frontmatter with `name` matching NAME and a nonempty `description`. New conversations receive only their names and descriptions under the marker `Available project skills (.pi/skills; metadata only):`; full skill bodies stay out of the automatic system prompt. `/skills` lists descriptors, including manual-only skills. `/skill:NAME [request]` explicitly loads the full body with its skill-directory context and the request. This also works as a batch prompt. `disable-model-invocation: true` excludes a skill from the automatic catalog while still permitting explicit invocation.

Names contain 1–64 lowercase ASCII letters, digits or hyphens. Resource files must be UTF-8 regular files no larger than 1 MiB; symlinks escaping the project/resource directory are rejected. Frontmatter supports top-level scalar fields, quoted strings and folded/literal block scalars; nested YAML structures, tags, anchors and sequences are not supported. Invalid resources produce an error before a model request. Skill discovery is direct, not recursive.

`--no-context-files` disables AGENTS.md loading for new conversations, not explicit resources or the skill catalog. Ordinary resume preserves the saved system prompt and its original catalog; it does not silently rebuild it. The existing explicit `--no-context-files` resume behavior resets the stored system message to the base prompt. There is no user-global resource discovery, automatic reload, `/reload`, or automatic full-body skill loading. Individual resource commands read current local and installed-package files. Native package and extension support is described below.


## Explicit semantic context summaries

After at least three completed user turns, `/compact` requests a semantic summary from the current real model, with tools omitted and streaming disabled. The final conversation message must be a settled assistant response. The summary covers original messages before the second-most-recent user turn, preserving the last two turns intact. It records facts, decisions, changed files, errors, unresolved work and exact identifiers. The summary itself is not printed as streamed terminal output.

A successful summary adds optional `summary` and `summary_through` fields to the version 1 snapshot; `summary_through` is the original index of the first retained user message. Original `messages` are never replaced. Future requests contain the original system prompt, the summary as historical **user** content, and the retained original messages before ordinary request-only trimming. Resume restores this state. `/history` continues to show the original transcript, and branches clear summary metadata.

Invalid summary boundaries, inconsistent metadata and empty summaries are rejected. Provider failures, validation failures and save failures before atomic publication preserve the previous summary and history. A parent-directory fsync failure after publication reports durability uncertainty: the new snapshot may already be visible, so rollback is not guaranteed. Original messages remain unchanged by summarization. Summaries can omit details despite the preservation prompt; original snapshots remain the source record. `/compact` is interactive and explicit: no automatic semantic-summary trigger is implemented. Completed model responses containing neither text nor tools are errors, not successful empty answers; empty SSE completions enter the existing retry policy.


## Active turn control

Interactive input remains available while a model request or shell command runs:

- `/steer TEXT` adds a user instruction at the next model boundary. A steer received during a response is still processed if that response was final. It does not interrupt an already executing tool.
- `/followup TEXT` queues another user turn after the current turn settles. Ordinary prompts are also queued.
- `/cancel` cancels the active request or shell command, saves complete tool-call/result groups, and leaves the CLI ready for another prompt. Calls not yet executed receive explicit cancellation results. Partial streamed text is not treated as a completed assistant response.
- SIGINT cancels active work; at idle it leaves the CLI open. `/quit`, `/exit` and EOF drain previously queued work before exiting. Session commands such as `/model`, `/branch`, `/export`, `/history` and `/compact` execute when idle in FIFO order.

Each job has its own cancellation token. Interactive HTTP uses native reqwest/Tokio futures; cancellation drops the active request/response and closes its connection. No HTTP helper process or detached request worker is used. The supervisor joins each agent worker before starting the next queued job. A separate thread only reads stdin. Interactive connections currently use HTTP/1 with connection reuse disabled to make cancellation teardown explicit; batch/fleet retain the existing ureq pooled transport.

Shell commands run in their own process group, with nonblocking stdout/stderr capture. Cancellation kills that group and retains output already captured. This covers ordinary child processes; a child deliberately escaping its group with `setsid` is not guaranteed to terminate without stronger isolation. File operations are checked between tool calls and cannot roll back changes already made. Cancellation is not a transactional undo or a security sandbox. Steering is ephemeral until inserted at a request boundary; cancelling its active turn discards still-pending steering. Queued follow-ups remain queued.

This adds direct Rust dependencies `reqwest` (default features disabled, rustls and streaming), `tokio` (runtime, timers, sync, macros and networking) and `libc`. The HTTP/TLS implementation is compiled into the executable, so there is still no external language runtime. The dependency lock and release footprint increase; old size and cost observations do not describe this artifact. There is still no Pi-style terminal editor, background task UI or persistent pending-input queue.

The September 26 active-control release build is 2,458,160 bytes (2.34 MiB). Its lockfile contains 139 package entries, 68 more than the previous build; that count includes target-specific packages, not just crates linked into the Linux binary. `readelf` reports only `libc.so.6` and `libgcc_s.so.1` as runtime shared-library requirements. These are artifact measurements, not new runtime-cost benchmark results.

## JSON events, RPC and the in-process SDK

`--json PROMPT` runs a single streamed prompt and reserves stdout for JSON lines. Events have `type`, increasing `seq` and `request_id: "cli"`: `turn_start`, `text_delta`, `tool_start`, `tool_end` and exactly one settled `turn_end` per started prompt. The final event contains `status` and the final public `text`; diagnostics and live shell progress go to stderr. Text deltas may include an incomplete attempt when transport retries; `turn_end.text` is the authoritative final answer. Events exclude provider reasoning and configuration credentials, although user/tool content can itself contain secrets.

`--rpc` reads and writes this project's RPC v1 JSON lines, keeping one native session. It is not Pi wire compatibility or JSON-RPC 2.0. `--json` and `--rpc` are mutually exclusive and solo-only; RPC rejects a positional prompt. Both support the existing CLI `--session` / `--resume` options and reuse project resources, the original transcript and optional summary state.

```json
{"id":"job-1","method":"prompt","text":"Inspect the working directory"}
{"id":"state-1","method":"state"}
{"id":"steer-1","method":"steer","text":"Focus on the configuration files"}
{"id":"cancel-1","method":"cancel"}
{"id":"job-2","method":"followup","text":"Summarize what remains"}
{"id":"quit-1","method":"quit"}
```

Each RPC request receives `{ "type": "response", "id": ..., "ok": true/false }`, with `error` or `state` where applicable. Prompt/follow-up acknowledgments precede execution; their lifecycle events use the originating ID as `request_id`. State reports `busy`, queued prompt count and current model. Controls use the same native cancellation and steering tokens as the human CLI. Malformed frames report errors while keeping the session open. Responses and events share a serialized output writer. `quit` drains previously queued work and exits even while stdin remains open; EOF also drains. RPC v1 deliberately exposes only prompt/followup/steer/cancel/state/quit, not every interactive slash command.

The implementation core is now `src/lib.rs`; `src/main.rs` is a thin CLI entry point. The supported API is `minagent_rs::automation`:

```rust,no_run
use minagent_rs::automation::{AgentConfig, AgentSession};

# fn example() -> Result<(), String> {
let mut config = AgentConfig::new("/project", std::env::var("OPENROUTER_API_KEY").unwrap());
config.model = "openai/gpt-4.1-mini".into();
let mut agent = AgentSession::new(config, |event| println!("{event}"))?;
let controls = agent.control_handle(); // clone into another host thread when needed
let result = agent.prompt("host-job", "Inspect the project")?;
assert_eq!(result.status, "completed");
agent.dispose();
# Ok(()) }
```

`AgentConfig` exposes cwd, model, endpoint, API key, AGENTS.md-loading preference and explicit `extensions` opt-in (default false). `AgentSession::prompt` blocks and returns `TurnOutcome { status, text }`; the callback receives the same JSON lifecycle objects as the CLI. `ControlHandle::cancel` and `steer` are thread-safe; idle controls return an error. `model()` and `message_count()` inspect settled state. `dispose(self)` consumes the session and drops transport/state resources; ordinary Drop also releases them. There is no agent subprocess or duplicated tool/model loop in the SDK.

One session accepts one mutable prompt call at a time; hosts may use distinct sessions concurrently. Callbacks run synchronously on the prompt thread and must not panic, block indefinitely or recursively invoke the same session. Run this blocking API outside a host Tokio runtime thread, or from the host's blocking pool. For concurrent cancellation, run the prompt in a host thread and use its cloned control handle. Explicit SDK persistence/session-tree APIs are not exposed yet.

Build the CLI and real SDK host example:

```sh
cargo build --release --bin minagent-rs --example sdk_host
OPENROUTER_API_KEY=... ./target/release/examples/sdk_host /project MODEL 'Inspect the project'
```

The host example accepts `CWD MODEL PROMPT...`, reads an optional `OPENROUTER_URL`, emits lifecycle JSONL, performs the live prompt in-process and disposes the session. This wave adds no dependencies beyond the active-control wave. The September 26 automation build CLI is 2,494,536 bytes (2.38 MiB); the standalone SDK example is 2,396,024 bytes. These supersede the preceding CLI size for deployment comparison; no new runtime-cost result is implied.


## Native extensions, themes and pinned packages

`--extensions` explicitly enables trusted executable extensions in `<cwd>/.pi/extensions/NAME.json` and installed packages. Without this flag, no extension process executes and custom schemas are absent. The SDK uses `AgentConfig.extensions = true`; its example host accepts the explicit environment setting `AGENT_EXTENSIONS=1`. The native formats follow `bench/spec/RESOURCES.md`, not Pi's TypeScript extension API or npm packages.

An extension manifest has version 1, a matching name, literal `command` argv, tool descriptions/object parameter schemas, and selected lifecycle events (`turn_start`, `tool_start`, `tool_end`, `turn_end`). Its first command argument resolves to a regular executable within the manifest directory. Each submitted turn validates all enabled manifests, invokes `init`, adds tools to the actual provider request, sends raw tool JSON to `tool NAME`, delivers public lifecycle JSON to `event EVENT`, then invokes `shutdown` for every successfully initialized extension. Events contain public content, not credential configuration or provider reasoning. Hooks are observational and cannot rewrite prompts or add terminal widgets. Duplicate extension/tool names, built-in collisions and malformed schemas fail before the model call.

All invocations use literal argv, the project working directory and `AGENT_EXTENSION_DIR`. A native process group, nonblocking pipes, a 30-second deadline and a combined 1 MiB stdout/stderr limit bound each invocation. Executables are opened component by component with no-follow descriptors, then launched through the pinned descriptor; replacement of the executable path cannot redirect that invocation. Descriptor-backed script execution requires Linux `/proc` to be mounted. Executable-path symlinks are rejected, including links that remain inside the resource directory. Remaining process-group members are killed immediately when their leader exits, without waiting for inherited pipes. Cancellation kills the active group; tool history still receives a complete result. Tool-end/turn-end hooks and shutdown use fresh bounded contexts, including after cancellation. Initialization and active turn-start/tool-start hooks retain the active cancellation token. Init/hook/shutdown failures are visible and settle the turn as an error; custom-tool failures become visible tool results. Shutdown attempts every initialized extension even if another cleanup fails. Hook output goes to stderr, preserving JSON/RPC/SDK stdout. Extensions are trusted host code with the current user's permissions and environment, not a sandbox. Processes deliberately escaping their group are outside this cancellation guarantee.

`--theme NAME` and interactive `/theme NAME` select local or packaged themes; `/theme off` restores unstyled output. The four required six-digit colors are `accent`, `text`, `toolTitle` and `error`. Explicit selection applies true-color ANSI to prompts/theme status, assistant text, tool titles and supported errors even when piped. Invalid switches retain the previous theme. No selection leaves output unchanged. Initial themes are rejected in JSON, RPC and fleet modes; SDK output never uses themes. This is a four-slot rendering subset, not Pi's complete terminal UI.

Package commands run before credentials or model/session setup:

```sh
./target/release/minagent-rs -C /project --package-install bundle.json --sha256 HEX
./target/release/minagent-rs -C /project --package-list
./target/release/minagent-rs -C /project --package-remove package-name
```

The mandatory SHA-256 pin covers the exact UTF-8 bundle bytes. Native schema version 1 accepts up to 64 files, 1 MiB each and 8 MiB total: named prompt Markdown, skill SKILL.md files, theme/extension JSON and optional executable files under `extensions/bin/`. Traversal, duplicate paths, unsupported paths, links, special files and malformed resource content are rejected. Validation uses the same resource parsers before atomic publication; installation executes no scripts. Files are private 0600, executable helpers 0700, staging directories 0700. A shared `.pi/packages/.lock` serializes cooperative writers. Linux `renameat2(RENAME_NOREPLACE)` publishes without replacing an existing installation; an explicit remove is required before reinstalling.

Discovery checks the retained bundle/pin and exact installed file contents, permissions and directory tree. It searches local resources first, then packages sorted by name. Local templates/themes/skills take precedence; ambiguous extension/tool names fail. New-session skill catalogs include only metadata; ordinary resume preserves its original system prompt. Removal validates the exact unmodified tree before atomically removing that package from discovery and deleting its tombstone. Modified/unexpected files or links prevent removal. A post-publication directory-fsync error reports durability uncertainty rather than claiming rollback. Package install/remove do not protect against a hostile process with the same user's filesystem rights actively replacing ancestors.

This wave adds a direct `ring` dependency for native SHA-256; `ring` was already in the TLS dependency graph. There is no helper interpreter, extension agent loop, npm installation, user-global resource search or automatic catalog reload. Build validation and real-provider resource acceptance are recorded separately; no offline/mock agent tests are used.

The resource-wave release artifact is approximately 2.49 MiB for the CLI and 2.38 MiB for the example SDK host. The lockfile remains at 139 package entries; runtime shared libraries remain `libc.so.6` and `libgcc_s.so.1`. Use the final build inventory for exact byte counts and hashes. These are deployment measurements, not runtime-cost benchmark results.
