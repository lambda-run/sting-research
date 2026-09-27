# Native interactive controls — September 26, 2026

The real OpenRouter campaign checks active steering, ordered followups, shell
process-group cancellation, HTTP disconnection, continued work after both kinds
of cancellation, valid saved tool groups, and quit with stdin still open.
Model: `openai/gpt-4.1-mini`. Each native agent owns its control and transport loop.

Go, Rust and Zen passed 13/13 checks here. C passed steering and shell cancellation,
but the model omitted an arbitrary start-marker nonce in its 500-line answer.
The harness never sent HTTP cancellation and eventually timed out. Its complete
response and the failed result remain retained; this does not test or disprove
C's HTTP cancellation implementation.

The confirmation harness recognizes the first numbered public answer payload in
the active generation, without requiring a nonce echo. C then passed 13/13:
[confirmation result](../2026-09-26-interaction-confirmation/c/result.json).
A later Go RPC/SDK concurrency fix has its own exact-artifact confirmation in
[the same campaign](../2026-09-26-interaction-confirmation/go/result.json).

Every result links artifact/source hashes and a retained harness revision.
Captured streams and chunk timing support the observations. The test driver
uses pipes to feed the line-oriented terminal interface; it does not evaluate
Pi-style terminal rendering, cursor controls or a full-screen editor.

```sh
python3 bench/tools/interaction_live.py --agents c rust go zen \
  --output /tmp/agentfleet-interaction
```

These checks establish a native behavioral subset, not full Pi interaction
parity. Shell operations already performed are not undone; descendants that
escape the process group and host-level blocking operations require stronger
isolation. None of these agents supplies an OS sandbox.
