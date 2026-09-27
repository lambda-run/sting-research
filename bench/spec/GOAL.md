# GOAL.md — the contract every minimal agent implements
This directory IS the spec. Prose in UPGRADE.md explains; these files DEFINE:
  tools.json         the exact 4 tool schemas — your agent's serialized tools
                     array MUST canonically equal this (sort keys, compare)
  system-prompt.txt  the exact system message bytes
Behavior: bench/agent-go/main.go is the reference implementation; UPGRADE.md
carries v2 semantics (F5 compaction, F6 edit, §6 OPENROUTER_URL).
Conformance is checked mechanically: bench/conformance/check.sh + diff.py
capture your agent's real request bytes against a mock and diff them against
the other languages. PASS is defined there, not in review.

This contract applies to the ten native implementations. Upstream Pi is a
separate reference baseline with its own prompts, tool schemas, and context
behavior; it is retained as a separate live product baseline and is not required or claimed to pass
this byte-level contract. See [baseline setup](../baselines/pi/README.md).

## Implementation boundary

Each language implements its own agent: provider transport, tool loop, context
handling, and any interactive features. Launchers may load configuration and
exec the native program. Do not add a shared runtime that supplies agent behavior
for the implementations under comparison. Python is benchmark/test/report tooling,
not an agent implementation. Missing features remain visible in the report until
they are implemented and tested in the corresponding language.

## Builder isolation rules
A builder owns exactly:
  bench/agent-<lang>/     its source (nothing but that language + build files)
  bench/runs/<lang>/        all its scratch: seeded workdirs, fleets, logs
It never writes anywhere else: not docs/, not other
languages' dirs, not bench/spec/, not the harness scripts.

## Pi capability expansion

[PI_FEATURES.md](PI_FEATURES.md) defines the feature-specific acceptance criteria
and implementation order. Missing capabilities must be implemented in each
language before their status can advance. The current source audit is not a
claim that those capabilities have been implemented or live-verified.
