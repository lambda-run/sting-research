# Native automation v1

This contract extends the same native session and tool loop used by the CLI.
It does not introduce a shared runtime or implement an agent through a subprocess.

## JSON events

`--json PROMPT` runs one batch prompt with model streaming enabled. Stdout contains
only one JSON object per line; diagnostics go to stderr. Each event includes
`type`, a monotonically increasing integer `seq`, and `request_id` (`cli` in this
mode). Required events:

- `turn_start`
- `text_delta`: `text`
- `tool_start`: `tool_call_id`, `name`, `arguments` (the serialized JSON string)
- `tool_end`: `tool_call_id`, `name`, `output`
- `turn_end`: `status` (`completed`, `cancelled`, `error`), `text` (final public
  answer, empty when unavailable), optional `error`

Additional documented event types are allowed. Exactly one settled `turn_end`
corresponds to each started prompt. No reasoning or credentials in events.

## Bidirectional session RPC

`--rpc` uses newline-delimited JSON on stdin and stdout and keeps one session.
It is this project's RPC v1, not a claim of Pi wire compatibility or JSON-RPC 2.0.
Each request has a nonempty string `id` and `method`. Methods:

- `prompt`, `followup`: `text` required; start or queue one prompt.
- `steer`: `text` required; guide the active task at the next model boundary.
- `cancel`: cancel the active task; error if none exists.
- `state`: reply with `state: {busy, queued, model}`; message count may describe
  the most recently settled snapshot if included.
- `quit`: drain already queued work and exit without requiring stdin EOF.

Every request gets a response with `type:"response"`, matching `id`, boolean `ok`
and optional `error`/`state`. Prompt acknowledgment is separate from completion;
its events use the prompt's ID as `request_id`. All stdout is clean JSONL.
Malformed requests get an error and do not terminate the session. Events and
responses share a serialized output writer. EOF drains queued work.

`--json` and `--rpc` are mutually exclusive and solo-only. `--rpc` rejects a
positional prompt. Existing session/resume options work; native project resources
and summary state are reused. Human shell progress goes to stderr or an extra
structured event, never raw stdout in machine modes.

## Native SDK

Expose a documented, supported in-process API in each implementation language.
A host program can create a configured session (cwd, model, endpoint, API key),
subscribe to the above lifecycle events, submit a live prompt and dispose of the
session. Reuse the native session, tools and transport rather than copying the
loop or invoking an agent executable. Provide a small buildable host example.
Cancellation/steering handles should reuse native control support when exposed.
Concurrency and lifetime limits must be documented. Credentials are configuration,
not event or snapshot fields.

Live acceptance builds the example, observes a real OpenRouter request and tool
side effect, consumes lifecycle events, then verifies clean disposal. RPC checks
state, live work, cancellation, a subsequent prompt and exit with stdin still open.
