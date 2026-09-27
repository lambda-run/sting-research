# Native automation acceptance — September 26, 2026

C, Rust, Go and Zen each passed 53/53 checks in this campaign using real
`openai/gpt-4.1-mini` requests through OpenRouter. The observer relay forwards
actual requests and responses; it does not supply agent behavior or model replies.

The checks cover JSONL framing and sequence numbers, text and paired tool events,
correlated settled outcomes, independent tool file effects, RPC acknowledgments,
state, malformed-request recovery, steering, queued followups, active shell and
HTTP cancellation, continued use, and quit with stdin still open. Cancellation
also checks absence of a delayed shell side effect and actual HTTP disconnection.

Each SDK host is written in the agent's own language and uses the same native
core in process. It performs a real model/tool task, consumes lifecycle events
and disposes the session. SDK API compatibility with Pi is not claimed. Zen's
SDK event subscription is buffered until submission finishes; this campaign does
not establish real-time SDK callback delivery. C currently permits one SDK
session per process. Other documented API and lifetime limits apply.

Each agent directory retains exact CLI/SDK hashes, source hashes, harness copy,
stdout/stderr, parsed events, timings, request observations and check results.
C and Rust used the first harness revision. Go and Zen used a revision that
excludes README files from native-input stability checks and sets the Zen host
command correctly; acceptance behavior is unchanged.

A subsequent Go concurrency review found a prompt-start/control race outside the
initial scenario. The fix and an expanded real-endpoint scenario are recorded in
[automation confirmation](../2026-09-26-automation-confirmation/go/result.json).
The report uses that newer exact-build evidence for Go. This original passing
record remains available and does not claim to have covered the startup race.

Reproduce after building each CLI and SDK host:

```sh
python3 bench/tools/automation_live.py --agents c rust go zen \
  --output /tmp/agentfleet-automation
```

The current harness may contain additional checks described in each retained
result. These small functional checks are not statistical reliability estimates
or performance rankings. Credentials and private model reasoning are not event
fields; user/tool data can still contain sensitive project content.
