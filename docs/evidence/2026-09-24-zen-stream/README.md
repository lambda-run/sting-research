# Zen streaming and memory evidence

Reader-facing findings live in the [single report](../../report.html).

`final/results.jsonl` compares three binary builds against the same local TLS
HTTP/2 server: Zen before this optimization, current Zen, and C. All request
bodies must set `stream: true`. The server sends 100,000 valid SSE reasoning
deltas followed by a fixed final answer: 9,200,098 response bytes. Ignored deltas
isolate transport/event retention from growing answer content. All answers are
verified. Three trials per implementation rotate execution order. A second
1,000-event workload is retained, but its short runs have too few memory samples
for peak comparisons. The actor API is not exercised by this profile.

Memory is the agent process's sampled PSS, including TLS, excluding the server
and measurement wrapper. Sample interval: 5 ms. CPU uses `/usr/bin/time` and
includes only the agent because this workload launches no tools. Local wall time
is strongly affected by different HTTP/2 receive-window policies and TCP ACKs;
we do not use it to claim a model-task speed ranking. The local server disables
Nagle. The C client and all Zen builds use their existing transport policies.

`budget-before/` exceeds the optional 4,096 KiB regression budget with the old
binary; `budget-after/` passes with the optimized binary. This is an observed
Linux process-memory gate, not a portable allocation-count guarantee.

`live/results.jsonl` holds 30 independently verified real Space Bunny Alpha
coding tasks: three solo runs and one twelve-task fleet each for Zen and C, both
with SSE enabled. Native TLS is used without a relay. Timing is exploratory:
model tool choices differ and some local checks overlapped these runs. These
runs do not supply new token/cost totals. Agent-only and descendant tool PSS
are sampled separately every 50 ms. Each reported peak is its own maximum;
independent maxima need not sum to the simultaneous whole-tree peak.

`unit.txt`, `c-unit.txt`, `behavior.txt`, `python-tests.txt`, and `asan.txt` retain
unit, 22-check behavioral, measurement/transport regression, and sanitizer results.

To reproduce the local profile from the repository root:

```sh
python3 -m venv bench/runs/profile-env
bench/runs/profile-env/bin/pip install -r bench/tools/requirements-profile.txt
bench/runs/profile-env/bin/python bench/tools/stream_profile.py \
  --binary zen=bench/agent-zen/build/agent-zen \
  --binary c=bench/agent-c/minagent-c \
  --events 1000 100000 --repeats 3 --output bench/runs/stream-profile-new
```

For the live checks, set `OPENROUTER_API_KEY` and run:

```sh
python3 docs/evidence/2026-09-24-zen-stream/reproduce_live.py --output bench/runs/stream-live-new
```

Output directories must not already exist. Apply the
[toolchain patch](../../../bench/agent-zen/README.md) before rebuilding Zen.
Intermediate diagnostic runs live in ignored `bench/runs/zen/stream-review/diagnostics`;
only `final/` and `live/` contribute to the current summary.

The final Zen executable uses `optimize: "speed"` (`-O2`) with symbols stripped;
its size is 190,600 bytes, versus 137,208 bytes for the earlier size build. The
controlled size-build CPU median was 0.41 s; a separate speed-build probe reached
0.18 s, motivating the default change. Final comparisons rerun that exact build.

`toolchain-verify.txt` records successful full `make verify TEST_J=8`: 1,340 corpus
tests passed, one existing deferred case, zero failures, and all aggregate gates
passed. Focused HTTP/2 and TLS results are retained separately.
