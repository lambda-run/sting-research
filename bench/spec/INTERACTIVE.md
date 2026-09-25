# Shared interactive contract

`bin/agent --agent NAME` exposes the same interface for all ten native engines.
This contract extends the frozen direct-native benchmark contract in GOAL.md.
Its host and shell adapter must be included when measuring interactive resources.

## Events (JSONL and RPC)

Task events have `type`, increasing `seq`, and `session`. Event callbacks receive
the same dictionaries. RPC command responses additionally use the client's `id`.

| Event | Payload |
|---|---|
| `agent_start` | `engine` |
| `turn_start` | `model`, `reasoning` |
| `message_start` | Start of a provider response attempt |
| `text_delta`, `thinking_delta` | `delta`: append text |
| `tool_call_delta` | `index`, `id`, accumulated `name`, argument `delta` |
| `usage` | `usage`: cumulative provider usage for this response, not an increment |
| `message_end` | Authoritative `message`, `usage`, `finish_reason` |
| `tool_start` | `id`, `name`, `arguments`: dispatched to the native batch |
| `shell_start` | `pid`: actual shell adapter started |
| `tool_output` | `pid`, `stream`, `delta`: live decoded shell output |
| `shell_end` | `pid`, `exit`: actual shell completed |
| `tool_output_truncated` | Live event spool hit its 64 MiB per-shell cap; native pipes still drain |
| `tool_end` | `id`, `name`, `result`: native result received in the next request |
| `turn_end` | Provider response completed |
| `retry`, `error`, `cancelled` | `status` or `message`; partial failed responses are not saved |
| `progress` | Human-readable waiting `message` |
| `queue_update`, `queue_returned` | Pending steering/follow-up or returned messages |
| `compaction_start`, `compaction_end` | Summary usage and size change, or error/skipped reason |
| `agent_end` | Native `exit`, engine/model, context bytes, aggregate session usage |
| `agent_settled` | No automatic or queued work remains |

Tool output uses an incremental UTF-8 decoder; invalid bytes are replaced in the
UI, while native capture receives the original bytes. A response ending without
a finish reason is incomplete, is not committed, and follows native retry policy.
Retries may show another attempt after partial text; consumers must treat
`message_end` as authoritative. Provider thinking fields are optional.

## Session invariants

- Stored messages preserve assistant/tool ID pairing. Branch points may not split
  an unresolved tool group. Interrupted calls receive an explicit interrupted
  result before continuation; side effects are never automatically replayed.
- The host owns context. Native compaction cannot shorten previously retained
  evidence. Native tool result caps still apply.
- Summaries replace only an older prefix; original evidence remains in the tree.
  A failed/non-shrinking summary leaves history untouched.
- Model selection, reasoning, cwd, project instructions, and branch head persist.
- Session writes are atomic with mode 0600. Credentials are not serialized.

## Transport and shell hook

The host supplies the native process a loopback URL and per-run credential;
external provider credentials stay in the host. Native programs select
`AGENT_SHELL` when set, otherwise retaining their existing shell. The adapter
accepts the usual shell argv, runs `AGENT_REAL_SHELL`, copies stdout/stderr back to
the native pipes, and appends event records to `AGENT_TOOL_EVENTS`. It is a tool
observer, not a replacement implementation of the native tool loop.

Managed Zen runs set `AGENT_MANAGED=true` to suppress cwd log/exit artifacts.
Direct native operation preserves the original batch/fleet contract.
