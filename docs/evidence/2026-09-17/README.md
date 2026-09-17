# September 17 reassessment evidence

This directory records an offline audit of the existing dirty working tree.
`baseline.json` identifies HEAD and hashes the input sources; HEAD alone does
not identify this revision. `toolchains.json` records the actual compilers,
including the external, dirty zenc checkout. Builds used existing dependency
and compilation caches; they were not clean-room installations.

Run from the repository root, with the installed toolchains at the paths in
`bench/reassess.py`:

```sh
python3 bench/reassess.py build
python3 -m unittest discover -s bench/conformance -p test_gate.py -v
python3 bench/reassess.py gates
python3 bench/reassess.py profile
python3 bench/reassess.py fleet
```

Run stages sequentially so builds and tests do not overlap resource sampling.
The runner writes evidence here and overwrites earlier results: copy this
folder before repeating if preserving this run. The current fleet stage is
three sequential runs of each supported agent, with fifty seeded workdirs,
local HTTP, no TLS, and no model calls. It verifies each slot's exit file,
written marker, and edited source. This is tool execution against a scripted
server, not solved coding tasks or provider throughput.

- `builds.json`: initial build commands, exit codes and elapsed times. Each
  `build-*.txt` contains compiler/unit output. These elapsed times include
  tests and concurrent builds and must not be used to rank build speed.
- `gates.json`: check, diff, validate, purity and feature probe exit codes.
  Inspect named logs too: feature/purity scripts are descriptive probes,
  not sufficient evidence just because their process exits zero.
- `reference.json.gz`: deterministic gzip of the fifteen pre-existing frozen
  reference requests, restored by the runner. Keys and byte lengths are
  compared; arbitrary content equality is not tested by `diff.py`.
- `footprint.txt`: JSON from three untraced runs and one traced run per agent;
  includes each memory sample, artifact size, and observed file closure.
  `profile.json` is the command result. Observed file closure is workload
  dependent, not full deployment size. Raw source line counts include tests
  embedded in production files; the scorecard excludes those sections.
- `fleet.json`: individual wall/RSS/exit/marker/edit results. RSS is the
  `/usr/bin/time` process maximum, not PSS or the aggregate peak of all
  concurrent subprocesses. Log filenames use zero-based repeat indexes.
- `gate-regressions.txt`: false-green gate regression results.
- `features-initial.txt`: preserved failed feature probe (port collision);
  `features.txt` is the rerun after using kernel-assigned ports and closing
  servers. No agent defect was inferred from the harness failure.

No live provider, large fleet, TLS density, recovery distribution, or
compilation throughput was measured in this audit. Scores in M21 are judgments
under the stated rubric; they are not statistical confidence estimates.
