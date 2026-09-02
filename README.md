# agentfleet

Design work for a harness that runs many coding agents against one metered
provider pool. Started as "port pi.dev and make it fast"; the measurements
turned it into something else.

## The answer, if you read nothing else

**Language: stay in Go. If a rewrite ever happens, Rust.**

Not because Go wins on bytes — it loses to Rust by 15× per agent [M5] — but
because the constraint was never bytes or CPU:

    CPU used, 12-agent run          2.3% of 16 cores          [M6]
    memory, 10,000 agents           ~96 MB                    [structures §5]
    file descriptors                1,048,576 available       [M8]
    ─────────────────────────────────────────────────────────────
    provider requests               500/min, shared with
                                    144 co-tenant lanes       [M8]   ← the whole problem

**Target: ~58 resident agents, not 10,000.** Little's law on our own numbers:
1.39 tasks/s × 42 s = 58 [M9]. The n=60 run was not a small experiment; it sat
exactly on the saturation point, which is why it 429'd. Ten thousand residents
is arithmetically identical to "every task now takes two hours, 99.4% of it
queueing."

**The work is the fleet layer** (admission, fairness, AIMD, timers, pooling,
checkpointing — `docs/features.md` FL1–FL14): ~1,500–2,500 lines that exist in
no harness we have looked at, versus ~500–800 for the agent itself. Two rounds
of debate went into comparing agent implementations, which is the smaller half.

Start with `docs/plan.md`. Item 1 is a one-line change and is still the highest
-ROI thing available.

## Layout

    MEASUREMENTS.md      every measured number, once. Cite from here; never restate.
    docs/
      brief.md           v0.1 design brief — the input to the panel. STALE by design:
                         it still frames the goal as "10k agents". Kept as the record
                         of what was believed before the arithmetic.
      plan.md            v0.2 plan of record — the ROI-ranked build order
      features.md        F1–F16 (agent, from pi) + FL1–FL14 (fleet, new). Canonical.
      structures.md      the fleet runtime as data structures: pseudocode + bytes
      footprint.md       the agent's bytes: struct sizes, per-agent cost, the ladder
      lang/
        ranking.md       all six scored /10 on weighted axes — start here
        go.md            MEASURED — the incumbent, and why it stays
        rust.md          MEASURED — the recommendation if anything is ever rewritten
        c.md             estimated — right for the structures, wrong for the program
        ocaml.md         estimated — the correctness case; no toolchain on this box
        pony.md          estimated — no (but see beam.md: right model, wrong runtime)
        beam.md          estimated — Erlang/Elixir. Only candidate that answers
                         S8 fairness AND FL13 restart with runtime guarantees
    panel/
      corrections.md     referee rulings against round 1 (measured, not argued)
      round1/            5 panelists
      round2/            4 panelists
                         (run-round*.sh drivers deleted; prompts in git history)
    bench/
      agent-go/        235-line agent, 60/60 on the real suite
      agent-rs/        152-line agent, 58/60
      agent-c/         434-line C agent      — 12/12 live, 2.10 MB/agent  [M10]
      agent-ml/        294-line OCaml agent  — 12/12 live, 4.52 MB/agent  [M10]
      agent-ex/        300-line Elixir agent — 12/12 live; 1 VM x 12 procs
                         = 9.0 MB/agent vs 12 VMs = 61.2 MB/agent (6.8x)    [M10]
      agent-pony/      450-line Pony agent   — 12/12 live, 7.81 MB/agent;
                         feasibility prediction falsified                    [M10]
      agent-zen/       Zen implementation
      agent-zig/       Zig implementation
      footprint.py     external peak-RSS/PSS and runtime-closure profiler

Run `python3 bench/footprint.py --agent <name>` after building an agent. The
profiler supplies a local SSE workload and measures the process externally;
agent binaries contain no benchmark-only `/proc` probing.

## House rules

1. **Every number is tagged.** `[M]` = measured on this box, `[E]` = estimate.
   A document may not assert an `[E]` where an `[M]` is obtainable in an hour.
2. **Numbers live in MEASUREMENTS.md.** Documents cite; they do not restate.
   The alternative produced `108.5 KB` in five files and a hand-written
   "superseded in part" header.
3. **Falsifiers, not conclusions.** Every verdict names the experiment that
   would overturn it. Several already have.
4. **Corrections are kept, not edited away.** `panel/corrections.md` and the
   "what I got wrong" sections exist because three of this project's load-bearing
   claims turned out to be wrong (fd limits, the compile-storm arithmetic, the
   "irreducible" memory floor).

## What is still nobody's job

- **FL13, checkpoint/restart.** At multi-hour effective task times, nothing
  survives a process restart. Raised in `panel/round2/converge.md`, never assigned.
- In-process footprint at n > 2,000 with **real compiling** tasks (two dots only)
- Actual granted rpm while the co-tenant Hermes fleet is hot
- What occupies ~170 MB in each Hermes lane — 11.85 GB across 139 lanes, the
  largest number on this box, and completely unexplained
