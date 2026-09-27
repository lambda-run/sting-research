# Native resource expansion v1

Implement independently in C, Rust, Go and Zen, reusing each native agent core.
These are deliberately documented native formats and bounded Pi-inspired
capabilities, not TypeScript extension or npm/Pi package compatibility. Keep all
existing features and all eleven agents in the report. No fake-model/offline
agent tests: builds plus acceptance through real OpenRouter.

## Executable extensions

Explicit opt-in `--extensions` enables project `.pi/extensions/NAME.json` and
installed-package extension manifests. SDKs expose equivalent opt-in where
possible. No extension code runs without opt-in. A manifest is:

```json
{"version":1,"name":"fixture","command":["./plugin.sh"],"tools":[{"name":"fixture_echo","description":"Echo a value","parameters":{"type":"object","properties":{"value":{"type":"string"}},"required":["value"]}}],"events":["turn_start","tool_start","tool_end","turn_end"]}
```

`command[0]` resolves relative to the manifest directory, must be a regular
executable contained in that resource root; arguments are literal argv, never
shell interpolation. Manifests validate before any model request. Reject duplicate
extension/tool names, built-in tool collisions, malformed schemas/types and
unknown event names. Supported tool schemas require top-level type object.
Bound manifests/files to 1 MiB, max32 extensions/tools per project.

Per submitted agent turn: initialize enabled extensions by invoking command with
appended `init`; register tools in the actual model request. Invoke command with
appended `tool TOOL_NAME` for that tool, passing the raw JSON arguments on stdin.
Stdout is its tool result. For subscribed lifecycle events, append `event EVENT`
and pass the public JSON event on stdin. Finally invoke `shutdown`, including on
failure/cancellation, for every successfully initialized extension. One command
process per invocation; extension processes do not implement the agent loop.
Extensions run in the project working directory with manifest directory available
as AGENT_EXTENSION_DIR. Hooks are observational, not prompt rewrites/UI components.

Enforce bounded output (1 MiB) and deadlines (30s max invocation); active tool
cancellation kills its process group. Cleanup uses a fresh bounded context.
Report exit/timeout/init/hook/cleanup failures visibly; never silently claim a
successful hook. Keep machine stdout clean: route hook output/diagnostics to
stderr, tool results to native lifecycle/history. Credential configuration and
private reasoning are never event payload fields. Extensions are trusted host
code, not sandboxed. Disabled extensions must never affect model schemas.

## Terminal themes

`--theme NAME` initially loads `.pi/themes/NAME.json`; `/theme NAME` loads/switches
while idle; `/theme off` restores unstyled output. `--theme` is solo human mode,
not JSON/RPC/fleet. Explicit selection enables ANSI true-color output even when
piped (acceptance uses a real PTY). No selection preserves existing output.

```json
{"name":"ocean","colors":{"accent":"#22aabb","text":"#ccddee","toolTitle":"#aabbcc","error":"#ff4455"}}
```

These four color slots are a native subset of Pi theme concepts. Require valid
six-digit hex strings, nonempty matching name, reject malformed/missing data.
Apply accent to terminal prompt/status, text to streamed assistant output and
use other slots for tool/error output where supported. Switching changes visible
colors without restarting or losing conversation. Invalid selection reports an
error and leaves the old theme active; never insert ANSI into JSON/SDK events.
Resource discovery includes installed packages, local resources taking priority.

## Pinned native resource packages

CLI before API-key/model/session setup:
`--package-install BUNDLE --sha256 HEX`, `--package-list`, `--package-remove NAME`,
all with `-C PROJECT`. Mutually exclusive with prompting/session/automation/fleet.
Each implementation owns its install/remove/discovery code, no Python helper.
Native bundle JSON format (not npm or Pi package.json):

```json
{"schema_version":1,"name":"example","version":"1.0.0","files":[{"path":"prompts/hello.md","content":"Reply hello."},{"path":"skills/example/SKILL.md","content":"---\nname: example\ndescription: Example\n---\nReply hello."}]}
```

SHA-256 pins the exact bundle bytes and is mandatory. Name uses the existing
resource-name grammar. Version is nonempty <=64 safe ASCII letters/digits/dot/
hyphen. At most64 files,1 MiB per UTF-8 file,8 MiB entire bundle. Paths are relative,
unique, no empty/dot/dot-dot components, backslashes, symlinks, special files or
absolute paths. Allowed resources: prompts/NAME.md, skills/NAME/SKILL.md,
themes/NAME.json, extensions/NAME.json, extensions/bin/NAME (optional
`executable:true` for executable hook/tool files). No other executable files.

Stage under `.pi/packages`, extract validated content with private permissions,
record original pinned bundle metadata, then atomically publish directory NAME
without overwriting an existing install. No lifecycle/install scripts execute.
Failure leaves no discoverable partial package. Existing names require explicit
remove; no silent upgrades. `--package-list` prints name/version/sha256.

Resource lookup: local `.pi/{prompts,skills,themes,extensions}` first, then
installed packages sorted by name. Merge skill catalogs and extension manifests
with deterministic precedence; reject ambiguous duplicate extension/tool names.
Installed package resources live below `.pi/packages/NAME/` and use the same
resource parsers as local files. Missing/uninstalled resources must fail normally.
Uninstall validates the stored manifest and rejects modified/unexpected files or
symlinks rather than deleting unrelated content; removes only that package.
Concurrent install/remove must not overwrite another writer or traverse links.

Acceptance: install a pinned fixture, list it, discover its skill description,
use its template/skill/extension in real OpenRouter work, switch its theme in a
PTY, remove, and verify resources no longer discovered. Wrong hash, traversal,
duplicate paths/names, existing install, malformed resources and modified-file
uninstall have useful failures without partial publication or unrelated changes.
