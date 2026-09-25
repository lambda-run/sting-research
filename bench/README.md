# Benchmark programs

Run commands from the repository root. Agent implementations remain in their
existing `agent-*` directories so their native build and test commands stay local.

| Path | Purpose |
|---|---|
| `tools/live.py` | Real OpenRouter tasks, observed token usage, direct transport checks and bounded fleets |
| `tools/reassess.py` | Rebuild/unit tests, shared gates, scripted footprint and fleet baseline |
| `tools/footprint.py` | External process-tree memory and observed runtime-file footprint |
| `tools/report.py` | Generate the sole report at `docs/report.html` |
| `tools/report_data.py` | Aggregate evidence for the report generator |
| `tools/test_live.py` | Relay framing, token accounting and provider-error regression checks |
| `tools/test_zen_http2.py` | Local TLS connection lifetime, fragmented SSE and persistent HTTP/2 regression |
| `tools/stream_profile.py` | Identical local TLS/SSE payloads with agent-only memory and CPU measurements |
| `conformance/` | Mock servers and behavioral/wire checks |
| `spec/` | Four-tool schema, system prompt, contract and upgrade semantics |
| `fixtures/median/` | Canonical tests used to seed and independently verify coding tasks |
| `runs/` | Ignored scratch directories; never source or retained evidence |

Examples:

```sh
python3 bench/tools/live.py --output docs/evidence/NEW/live --stage solo --agents zen
python3 bench/tools/footprint.py --agent zen --runs 3 --json
python3 -m unittest discover -s bench/tools -p test_live.py
python3 bench/tools/report.py
```

Live runs require `OPENROUTER_API_KEY` in the environment. The current model is
`stealth/space-bunny-alpha`. `live.py` uses streaming and forces HTTP/1.1 for Zen
and Zig in the standardized sweep. New live runs separate agent PSS from descendant tool PSS; the
whole-tree metric remains available. The report separately records direct HTTP/2 checks. Zen requires the
[required upstream toolchain](agent-zen/README.md) for HTTP/2 and live terminal support.

For interactive use, run `./bin/agent --agent NAME` from the repository root.
All ten engines stream answers and tool output through this shared host; see the
[usage guide](../docs/guides/interactive.md). Direct native `--stream` selects SSE
transport but does not guarantee live terminal output. The resource measurements
above run native engines directly and exclude interactive-host overhead.

`seed.sh` initializes a disposable directory. `live.sh` is the older one-agent
smoke helper and requires explicit `LIVE_KEY`, `LIVE_URL` and `LIVE_MODEL` to
select a provider. `run.sh`/`fleet.zen` support the historical process-per-agent
runner; the new live sweep also tests each implementation's in-process fleet.
