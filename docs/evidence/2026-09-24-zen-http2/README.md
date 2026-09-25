# Zen transport validation

The maintained user-facing results are in [the consolidated report](../../report.html).
This directory retains evidence for the HTTP/2 ownership fix.

- Toolchain base: `937132fd5471bdec9ad6daa9e079023e9ce5e8da`, with the
  [stream ownership patch](../../../bench/agent-zen/toolchain-patches/http2-stream-ownership.patch).
- Six direct streaming solo tasks, alternating HTTP/1.1 and HTTP/2 order across
  three pairs; one direct HTTP/2 fleet of twelve independent tasks. Same Median
  fixture and independent canonical-test verification as the main sweep.
- `results.jsonl` records timing, resources, binary hashes and task verification.
  Per-run logs confirm the selected native transport. All eighteen tasks pass.
- No relay was used, so these runs do not contribute token or cost totals to the
  instrumented sweep. Three pairs are insufficient for a speed ranking. Some
  checks overlapped local compilation; there was no isolated-host timing study.
  Model-chosen solo sequences ranged from five to seven turns, so timings also
  reflect differing amounts of model work.
- `regression-before.txt` shows the local two-turn TLS regression failing against
  the unpatched sanitizer binary. `regression-after.txt` shows it passing with
  the patch under AddressSanitizer/UBSan (leak detection disabled).
- `unit.txt` and `conformance.txt` record successful Zen unit and 22 behavioral checks.
- `toolchain-http2.txt`: six focused HTTP/2 tests passed.
- `toolchain-verify.txt`: full `make verify TEST_J=4` succeeded; corpus
  1,340 passed, zero failed, one pre-existing deferred ownership test. Formatting,
  determinism, fixpoint, differential, runtime, ownership sanitizers, warnings,
  UBSan, build/runner, editor and LSP checks passed.

To reproduce with an already patched and rebuilt agent, set
`OPENROUTER_API_KEY` in the environment and run from the repository root:

```sh
python3 docs/evidence/2026-09-24-zen-http2/reproduce.py --output bench/runs/zen-transport-new
```

The output directory must not exist. The local regression needs no provider:

```sh
python3 -m unittest discover -s bench/tools -p test_zen_http2.py
```
