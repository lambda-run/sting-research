# Current codebase ranking — September 17 reassessment

The current evidence and numeric measurements live in
[M21](../MEASUREMENTS.md#m21--reassessment-of-the-working-tree-2026-09-17).
The table below replaces the historical scorecard for current comparisons.
It retains the original equal-weight rubric: gate results were rerun and
artifact, memory, fleet and source-size scores were recomputed. Engineering
judgments M2–M6 are carried forward, not presented as a fresh line-by-line
review. See M21 for all caveats and the report-quality before/after rating.

| Rank | Agent | Before /10 | Now /10 | Interpretation |
|---|---|---:|---:|---|
| 1 | rust | 8.9 | **8.9** | Still leads this weighting; complete shared contract and modest footprint |
| 2 | nim | 8.8 | **8.7** | PSS crosses the previous memory band; compact source remains a strength |
| 3 | go | 8.3 | **8.3** | Fastest local fleet; larger artifact and solo PSS |
| 3 | c | 8.4 | **8.3** | Solo PSS crosses the one-MiB band; low fleet RSS |
| 3 | zen | 8.3 | **8.3** | Smaller source improves concision; repeated wall time reduces fleet score |
| 6 | ocaml | 8.0 | **8.0** | Overall unchanged; timing range crosses a fleet threshold |
| 7 | pony | 7.7 | **7.6** | PSS crosses the six-MiB band; actor model is not itself a speed guarantee |
| 8 | elixir | 7.2 | **7.1** | Median fleet timing worsens; very wide observed range |
| 9 | erlang | 6.7 | **6.7** | Overall unchanged; very wide observed range |
| 9 | zig | 6.7 | **6.7** | Default-wire mismatch and absent fleet remain limiting |

The fleet score now uses three runs (median wall, maximum RSS). Memory uses
the maximum of three samples. Raw evidence and metric vectors are in
[evidence/2026-09-17](evidence/2026-09-17/README.md). Small score differences
are not statistically established; BEAM timing variance is especially large.
No live provider or TLS fleet was tested. The source-size column excludes
embedded test sections, unlike the profiler's raw line count.

---

## Historical codebase ranking — the ten agents as code, scored /10 per metric (2026-09-03, round 14)

This ranks the *implementations* in `bench/agent-*`, not the languages.
`lang/ranking.md` answers "what should the fleet layer be written in";
this answers "how good is each agent codebase today". Raw numbers are in
`../MEASUREMENTS.md` M19 (gate, footprint) and M20 (zen round 14, fleet-50
sweep); the tables below repeat only what a score is derived from.

## Method

One reviewer per codebase, identical brief: rebuild from clean at the highest
warning level the toolchain has, run offline unit tests, then the behavioural
gate (`check.sh` → `diff.py` against a frozen `cap-go-ref` → `validate.py`
22 checks → `purity.sh` → fleet/stream/confinement probes), fix every defect
that does not change wire bytes, score with one line of evidence each. The
lead then rebuilt all ten from source in one sweep and re-ran the gate; the
gate and footprint columns are that sweep, not the reviewers' claims. Round
14 (M20) added a fleet-50 sweep and re-did zen.

Ten metrics, equal weight. The first six are judged against evidence; the
last four are computed from measurements by the fixed thresholds listed.

| | metric | what earns a 10 |
|---|---|---|
| M1 | conformance gate | check 15/15, `diff.py` PASS incl. top-level keys, validate 22/22, PURE |
| M2 | spec surface | confine + `--fleet` + `--stream` (default OFF) probes YES, spec defaults, jitter, no sleep after last attempt, per-slot isolation |
| M3 | robustness beyond the tests | every R7 item real and reproduced (incl. SSE stall guard); no crash path a reviewer could construct |
| M4 | code quality / idiom | a fluent practitioner would sign it; typed wire, flat control flow, no dead code |
| M5 | offline test coverage | compaction, tools, confinement, SSE + plain decode, retry classification, agent loop, fleet path |
| M6 | build & tooling hygiene | zero warnings, formatter enforced, deps and compiler pinned, reproducible artifact |
| M7 | deployable artifact | ≤0.25 MiB 10 · ≤1 9 · ≤2 8 · ≤3 7 · larger 5. BEAM agents score 3: the escript/release is tiny but needs an installed OTP |
| M8 | solo memory (PSS) | ≤1 MiB 10 · ≤1.5 9 · ≤2.5 8 · ≤6 7 · ≤8.5 6 · ≤40 3 · above 2 |
| M9 | fleet 50 in one process | start at 10; wall >2 s −1, >5 s −2, >10 s −3; max RSS >40 MB −1, >100 MB −3, >150 MB −4; no fleet mode 1 |
| M10 | concision (LOC excl. tests) | ≤700 10 · ≤900 9 · ≤1100 8 · ≤1300 7 · ≤1600 6 · ≤2000 5 · above 4 |

## Scorecard

| # | agent | M1 gate | M2 surface | M3 robust | M4 quality | M5 tests | M6 build | M7 artifact | M8 PSS | M9 fleet | M10 LOC | eng (M1–6) | footprint (M7–10) | **/10** |
|---|---|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|:-:|
| 1 | **rust** | 10 | 10 | 8 | 9 | 8 | 9 | 8 | 9 | 9 | 9 | 9.0 | 8.8 | **8.9** |
| 2 | **nim** | 10 | 10 | 8 | 8 | 8 | 8 | 10 | 8 | 8 | 10 | 8.7 | 9.0 | **8.8** |
| 3 | **c** | 10 | 10 | 7 | 8 | 7 | 8 | 10 | 10 | 9 | 5 | 8.3 | 8.5 | **8.4** |
| 4 | **go** | 10 | 10 | 8 | 9 | 8 | 8 | 5 | 6 | 10 | 9 | 8.8 | 7.5 | **8.3** |
| 4 | **zen** | 10 | 9 | 7 | 8 | 8 | 7 | 10 | 10 | 10 | 4 | 8.2 | 8.5 | **8.3** |
| 6 | **ocaml** | 10 | 10 | 8 | 8 | 7 | 8 | 7 | 6 | 8 | 8 | 8.5 | 7.2 | **8.0** |
| 7 | **pony** | 10 | 10 | 8 | 8 | 7 | 8 | 9 | 7 | 4 | 6 | 8.5 | 6.5 | **7.7** |
| 8 | **elixir** | 10 | 10 | 8 | 8 | 7 | 9 | 3 | 3 | 5 | 9 | 8.7 | 5.0 | **7.2** |
| 9 | **erlang** | 10 | 10 | 8 | 8 | 7 | 7 | 3 | 2 | 3 | 9 | 8.3 | 4.2 | **6.7** |
| 9 | **zig** | 7 | 4 | 7 | 7 | 7 | 7 | 10 | 9 | 1 | 8 | 6.5 | 7.0 | **6.7** |

Measured basis for M7–M10 (artifact MiB · solo PSS MiB · fleet-50 wall s / max RSS MB · LOC):

| agent | artifact | PSS | fleet 50 | LOC |
|---|---:|---:|---:|---:|
| rust | 1.72 | 1.35 | 2.43 / 32 | 880 |
| nim | 0.16 | 2.37 | 2.94 / 54 | 621 |
| c | 0.05 | 0.92 | 2.38 / 25 | 1607 |
| go | 6.52 static | 8.01 | 0.64 / 34 | 752 |
| zen | 0.14 | 0.90 | 1.87 / 25 | 2035 |
| ocaml | 2.15 | 7.45 | 2.45 / 48 | 919 |
| pony | 0.70 | 5.78 | 11.28 / 110 | 1493 |
| elixir | 1.16 + OTP | 38.12 | 5.45 / 126 | 799 |
| erlang | 0.05 + OTP | 51.47 | 13.43 / 159 | 864 |
| zig | 0.21 | 1.26 | no fleet | 1068 |

One-line verdicts:

- **rust** — every gate, every R7 item reproduced, fleet 300 under ulimit degrades slot by slot. Held back by no bash timeout and no unit test on the fleet thread path.
- **nim** — smallest source and second-smallest artifact with 81 offline checks. Transport buffers the whole body, so no per-line stall guard; compiler version unpinned.
- **c** — 44 KB stripped, 0.92 MiB PSS, cheapest fleet by RSS, ASan/UBSan clean over the whole harness. Docked for the untested TLS/H2 surface and 1607 lines of hand-rolled JSON.
- **go** — the reference; wire proven byte-identical by `cmp`; fastest fleet 50 (0.64 s). Loses only on footprint: 6.5 MiB static binary, 8 MiB PSS, `go.mod` pinned at 1.21.
- **zen** — now on the same contract as everyone else: `--stream` default OFF, `--fleet`, OpenRouter defaults, 89 offline checks, lowest PSS of the ten and the cheapest fleet 50 by RSS. Round 14b moved its workarounds into the zenc std (JSON default accessors, `Vec.at`, `Rng`, `fs.mkdir`, `Res.ignore`) and it fell to 2035 lines. Still held back by size (every `Res` is a `match`), an unpinned and drifting zenc, and no SSE stall guard because zenc sockets have no timeout API.
- **ocaml** — typed via ppx_yojson_conv, documented `.mli` per module, deterministic build. Agent loop outside the library so it has no unit tests.
- **pony** — actor state machine with pure primitives, lint clean. `http` dep locked to `main`, one connection per request, slowest fleet 50 of the natively compiled agents.
- **elixir** — warnings-as-errors, formatted, crash-isolated fleet. 38 MiB PSS is the BEAM floor.
- **erlang** — single-file escript, zero deps, now compiled (13× faster than baseline). 51 MiB PSS, 159 MB fleet 50, no dialyzer/formatter on the box.
- **zig** — 220 KB, 1.26 MiB PSS, tests 0→14, but it still implements the cc23b73 contract: always-stream (`stream` key on every request), no `--fleet`, non-spec default model. It is the only agent left on that contract.

Tie-breaks: go over zen at 8.3 because go is the reference and its 6 engineering metrics beat zen's (8.8 vs 8.2); zen's footprint is what pulls it level. erlang over zig at 6.7 because erlang passes the whole gate and zig does not.

## What changed since round 13

- zen 7.3 → 8.3. It was scored on a different contract (always-stream, no fleet, b.ai defaults). Round 14 moved it onto the spec: the plain JSON reply now lands in the same accumulator the SSE path fills, `--fleet N` runs on zenc threads with one arena per slot, and `diff.py` passes including top-level keys. Its M10 fell (1945 → 2176 lines) because the fleet slot and CLI parser were added; round 14b's std additions took it back to 2035, still above the 2000-line M10 threshold.
- Footprint now has four metrics instead of one, and fleet 50 is measured for every agent under one mock. Before, footprint was a single reviewer-judged column.
- The rank order at the top is unchanged (rust first); nim moved above c and go because the footprint metrics reward its 621 lines and 160 KB artifact.

## What the scores do not say

- The top five are within 0.6. The gate no longer separates them; footprint and test depth do.
- zig is not a "worse language"; it is the last agent on the cc23b73 contract. Adopting `--stream` default OFF, `--fleet`, and the spec defaults would lift M1/M2/M9 and put it near zen.
- Reviewer self-scores were lenient by about half a point across the board; the M3–M6 columns are the reviewers' evidence-backed per-axis scores, re-read by the lead, not their proposed overalls.
- M9 is one mock, one box, one run. It ranks, it does not benchmark.

## Falsifiers

- Any agent producing a request whose top-level keys differ from cap-go-ref drops to M1 ≤ 7 (mechanical).
- A live run (`bench/live.sh`) that fails where the mock passes demotes M3 for that agent; none was spent this round (offline only).
- If zenc gains socket timeouts, zen's M3 ceiling lifts; if it drifts again, zen's M6 stays at 7 (the build is not pinned to a zenc commit).
- A fleet-50 rerun that moves an agent across an M9 threshold changes its score; the thresholds are listed so that is checkable.
