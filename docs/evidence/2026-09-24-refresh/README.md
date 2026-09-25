# September 24 benchmark refresh

Canonical measured numbers and feature conclusions: [the consolidated report](../../report.html#results).

This refresh uses `stealth/space-bunny-alpha` on real OpenRouter calls. The
existing Median task preserves comparability with earlier experiments. Tools
read and modify real files and run real Go tests. It is a small task, not a
representative software-engineering task suite.

## Reproduction

Provide `OPENROUTER_API_KEY` through the environment. Never put it in an evidence
file. Choose a new output directory to preserve previous measurements.

```sh
python3 bench/tools/reassess.py build --output docs/evidence/NEW/offline
python3 bench/tools/reassess.py gates --output docs/evidence/NEW/offline
python3 bench/tools/live.py --output docs/evidence/NEW/live --stage direct
python3 bench/tools/live.py --output docs/evidence/NEW/live --stage solo
python3 bench/tools/live.py --output docs/evidence/NEW/live --stage fleet
python3 bench/tools/reassess.py profile --output docs/evidence/NEW/offline
python3 bench/tools/reassess.py fleet --output docs/evidence/NEW/offline
python3 -m unittest discover -s bench/tools -p test_live.py
```

`python3 bench/tools/report.py` renders the single consolidated report from the current evidence. It is the September 24 report renderer, not a generic new-date publication command.

Builds use installed toolchains and warm caches. Elixir's `MODEL` environment
override was added after the all-agent build, followed by another `mix test`
and `mix escript.build`; all conformance gates and live measurements used the
updated binary. Source hashes and toolchain versions are recorded separately.

## Evidence layout

- `offline/`: build/unit logs, conformance comparison, behavioral validations,
  feature probes, repeated scripted footprint and fleet measurements.
- `live/`: retained successful and unsuccessful measured trials. Each has the
  actual agent output, generated code, isolated canonical-test verification,
  timing and resource observations. Relay trials retain per-request telemetry
  without authorization headers or raw message bodies.
- `summary.json`: aggregated live measurements generated from raw results.
- `transport/`: separate valid-key HTTP/2-enabled probes. Zig completed its
  task; Zen crashed with exit 139. These are excluded from the standardized
  HTTP/1.1 tables, retained explicitly as transport findings. They overlapped
  early small fleets. An enabled option alone does not establish negotiation.
- `provenance.json`, `toolchains.json`: source hashes, versions and settings.
- `relay-framing-attempt/`: excluded first observation-relay attempt. Its
  connection-delimited responses caused Pony retries. Switching the relay to
  chunked HTTP/1.1 fixed the issue. All instrumented trials were rerun; direct
  HTTPS trials did not need repeating. Pony's corrected solo runs were run as
  a separate shuffled block before the other nine agents.
- `review/`: independent Space Bunny Alpha review attempts through the Rust
  agent. The open-ended source exploration exceeded 180 seconds; the supplied
  evidence-packet attempt exceeded 75 seconds. Neither produced a completed
  assessment and neither is used as evidence of review approval. The primary
  reviewer checked the feature conclusions against source and mechanical tests.

## Measurement limits

The observation relay forwards unmodified request bodies and streaming response
payloads to/from real OpenRouter HTTPS. Agent-to-relay traffic is local HTTP;
relay resources and TLS costs are outside agent process measurements. Direct
HTTPS trials separately check each native transport. Zen and Zig force HTTP/1.1.
Zen's HTTP/2-enabled crash was reproduced with the valid key; it remains
unresolved and is not hidden by these results.

Memory samples cover the entire agent process tree, including tools and compiler
children. Sampled PSS/RSS can miss short peaks. CPU includes reaped children;
`/usr/bin/time` maximum RSS is not simultaneous tree RSS. The offline profiler
provides a separate scripted baseline. Do not subtract its values from live
ones as though they were matched observations.

Provider token/cost totals cover only final instrumented runs. Direct checks,
review attempts and the excluded relay attempt also made real calls but are
not included in those totals. Absence of 429s in these bounded runs is not a
measurement of provider saturation capacity. One fleet run per size is not a
stable throughput estimate or a tail-latency distribution.

The file-tree cleanup was validated separately in `layout-checks/`; it does not alter the recorded live run times. Earlier command paths in raw records are historical.
