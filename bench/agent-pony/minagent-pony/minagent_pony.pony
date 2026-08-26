"""
# minagent-pony

The minimal coding-agent contract (bench/spec/) in Pony: one HTTPS POST
loop against an OpenAI-style chat-completions endpoint, four tools
(bash/read/write/edit), deterministic context compaction, and retry with
exponential backoff.

The agent loop is an actor state machine: `Agent.do_request` sends the
request, the HTTP handler feeds the response back through
`Agent.http_done`, tool calls run one at a time (bash asynchronously
via `ProcessMonitor`), and the cycle repeats via `Agent.next_turn`
until the model answers without tool calls or the turn limit is
reached.

Pure logic lives in primitives so it is testable offline: `Compact`
(UPGRADE.md F5/§7) and `Edit` (F6). The wire format — tool schemas,
system prompt, message shapes, compaction profile — is frozen by
bench/spec/, which defines the contract this package implements.

Build:

```sh
corral fetch
corral run -- ponyc -Dopenssl_3.0.x minagent-pony -o bin
```

Run:

```sh
OPENROUTER_API_KEY=... minagent-pony [-C dir] [-m model] <prompt...>
```
"""
