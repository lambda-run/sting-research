# Upstream Pi baseline

[Pi](https://pi.dev/) is the reference coding agent for this comparison.
Its upstream repository is [earendil-works/pi](https://github.com/earendil-works/pi).
The historical `sky-valley/pi` Go port is a different implementation.

We pin `@earendil-works/pi-coding-agent` **0.87.1**, source commit
`f07218c4d4bbc12bef056a7058c3dd49dfe41abe`. `package-lock.json` fixes the npm
dependency tree and integrity hashes; `upstream.json` records provenance.
The unmodified published CLI runs under Node.js (requires 22.19 or newer).

From the repository root:

```sh
npm ci --prefix bench/baselines/pi --ignore-scripts --no-audit --no-fund
bench/baselines/pi/node_modules/.bin/pi --version
```

An ignored source checkout is available at `bench/baselines/pi/source`.
Recreate it when needed:

```sh
git clone --filter=blob:none --no-checkout https://github.com/earendil-works/pi.git bench/baselines/pi/source
git -C bench/baselines/pi/source checkout --detach f07218c4d4bbc12bef056a7058c3dd49dfe41abe
```

## Benchmark

With a working `OPENROUTER_API_KEY` exported:

```sh
python3 -m unittest discover -s bench/tools -p test_pi_baseline.py
python3 bench/tools/live.py --output bench/runs/all-eleven --stage solo --repeats 3
python3 bench/tools/live.py --output bench/runs/pi-direct --stage direct --agents pi
```

Pi is included in solo and direct sweeps by default. Use `--agents pi` for Pi
alone or `--agents pi c zen` for a subset. Fleet defaults remain native-only.
Each trial receives the same Median fixture, user request, model ID,
240-second deadline, relay, memory sampling, and independent canonical tests.
Pi runs in the task directory. Its Node process counts as agent memory and tool
subprocesses are measured separately. CLI JavaScript size is not deployment size:
Node and installed dependencies are additional requirements.

This is a complete-agent baseline. Pi retains its own system prompt, tool
schemas, tool implementations, and context handling. We select its four standard
coding tools (read/write/edit/bash), ephemeral print/JSON mode, and thinking off.
The custom model entry uses text input, a 128,000-token context limit, and an
8,192-token output limit as benchmark settings, not verified model capabilities.
The native agents retain their existing request settings. Differences therefore
cannot be attributed solely to implementation language.

Each trial has a fresh configuration directory. Extensions, skills, templates,
themes, project configuration, context-file discovery, startup network checks,
and telemetry are disabled. Credentials are resolved from the environment;
the relay gives the measured process a placeholder key. Pi's CLI exit code alone
is insufficient: provider errors can exit zero, so independent verification
determines success.

The [report](../../../docs/report.html#rankings) retains all measurements without
numbered rankings. Capability parity and matched request settings have not been
established. Raw measurements remain in the
[September 26 evidence](../../../docs/evidence/2026-09-26-pi-baseline/README.md).

Pi is a solo baseline. We do not emulate the native implementations' in-process
fleet mode by launching multiple Pi processes. Its interactive sessions, saved
history, branching, steering, compaction, and RPC are feature references for
future work; this coding fixture does not verify those features.

The local regression test executes the actual pinned CLI against a mock SSE
provider and checks read/write/bash effects, returned tool results, the model
and tool selection, and isolation from project instructions. It requires no
provider credential or model usage.
