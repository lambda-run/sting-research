# GOAL.md — the contract every minimal agent implements
This directory IS the spec. Prose in UPGRADE.md explains; these files DEFINE:
  tools.json         the exact 4 tool schemas — your agent's serialized tools
                     array MUST canonically equal this (sort keys, compare)
  system-prompt.txt  the exact system message bytes
Behavior: bench/minimal-go/main.go is the reference implementation; UPGRADE.md
carries v2 semantics (F5 compaction, F6 edit, §6 OPENROUTER_URL).
Conformance is checked mechanically: bench/conformance/check.sh + diff.py
capture your agent's real request bytes against a mock and diff them against
the other languages. PASS is defined there, not in review.

## Builder isolation rules
A builder owns exactly:
  bench/minimal-<lang>/     its source (nothing but that language + build files)
  bench/runs/<lang>/        all its scratch: seeded workdirs, fleets, logs
It never writes anywhere else: not docs/, not MEASUREMENTS.md, not other
languages' dirs, not bench/spec/, not the harness scripts.
