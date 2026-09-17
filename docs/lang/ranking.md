# Ranking — six candidates, scored

Historical fleet-layer language comparison (August 26). For the current
ten implementations, including Nim, Zig and Zen, see the
[September codebase ranking](../codebase-ranking.md) and
[M21 measurements](../../MEASUREMENTS.md#m21--reassessment-of-the-working-tree-2026-09-17).

Scored against the axes ../structures.md and ../features.md identified as
load-bearing, weighted by what the measurements in ../../MEASUREMENTS.md
actually showed. Detail per language: go.md · rust.md · beam.md · c.md ·
ocaml.md · pony.md.

---

# 1. The axes, and why they are weighted this way

| # | Axis | Weight | Justification |
|---|------|:---:|---|
| A1 | **S8 fairness controllable** | 3 | ../structures.md §6 ranks starvation as what breaks first — at n≈200, not 10k |
| A2 | **S9 HTTP/2 muxing** | 3 | ~100× lever (1,085 MB → 11 MB); provider negotiates h2 [M8] |
| A3 | **Ecosystem: TLS + h2 + SSE + JSON** | 3 | the entire external surface; where unbuilt languages actually die |
| A4 | **Time to ship a working fleet layer** (calendar, not CPU) | 3 | ../plan.md items 1–5 ≈ 1 engineer-week; a rewrite adds to it, never subtracts |
| A5 | **FL13 checkpointability** | 2 | largest unowned gap; 2-hour effective tasks, nothing persists |
| A6 | **Bug-class elimination** | 2 | we shipped `MaxRetries=0`; invariant I1 exists only as prose |
| A7 | **Evidence — measured on the real task** | 2 | three of this project's load-bearing claims were wrong until measured |
| A8 | **Bytes per agent** | 1 | in-process + muxed, conversation history is 94% of footprint and is language-independent |

**A8 is weighted 1 on purpose.** It was the axis this project spent most of its
argument on, and the h2 confirmation [M8] is what demoted it: once connections
are shared, the 22× spread between languages collapses to ~2% of the total.

---

# 2. Scorecard

**Revised 2026-08-26 after the M10 evals** (../../MEASUREMENTS.md §M10): all
five candidates now have real agents scored on the real task — 60/60 fleet
passes. A7 is no longer hypothetical for anyone.

|   | A1 fair | A2 h2 | A3 eco | A4 ship | A5 ckpt | A6 bugs | A7 proof | A8 bytes | **weighted** |
|---|:---:|:---:|:---:|:---:|:---:|:---:|:---:|:---:|:---:|
| **Rust** | 9 | 9 | 9 | 5 | 8 | 9 | 9 | 10 | **8.3** |
| **Go** | 8 | 10 | 10 | 10 | 4 | 3 | 10 | 5 | **8.1** |
| **BEAM** | 10 | 8 | 8 | 5 | 8 | 5 | 9 | 5 | **7.5** |
| **OCaml** | 9 | 6 | 6 | 4 | 6 | 10 | 9 | 9 | **7.1** |
| **C** | 10 | 7 | 6 | 2 | 10 | 1 | 9 | 10 | **6.6** |
| **Pony** | 3 | 1 | 4 | 3 | 3 | 8 | 9 | 9 | **4.3** |

Score changes vs the pre-eval table, with the evidence:
- **A7 → 9 for BEAM, OCaml, C, Pony**: each shipped a contract-conformant agent
  that went 12/12 on the live fleet [M10]. (Not 10: none has Go's n=60 run.)
- **OCaml A3 5→6**: opam→working agent in 64 s, zero compile errors — but via
  libcurl doing the TLS in C, so the pure-OCaml h2 path stays unproven.
- **Pony A3 2→4**: stdlib JSON is good, http+ssl work over HTTP/1.1, one compile
  error total. Still no h2 (A2 unchanged), still ~2× LOC from actorising the loop.
- Everything else unchanged — the evals measured feasibility and bytes, not
  fairness, ship-time, or checkpointing.

Note the unweighted column: C, OCaml and BEAM tie at 6.1 and Rust/Go separate
only under weighting. **The weights are the argument.** If you disagree with the
verdict, disagree with §1, not with the cells.

---

# 2.1 The axis that is deliberately absent: runtime performance

**Nothing in this table scores execution speed.** That is not an oversight and
it is the single most counter-intuitive decision in the whole document, so it
is worth defending explicitly.

If the axis existed, the column would look roughly like this:

    Pony    10    designed for low-latency actor systems; HFT was the
                  motivating domain. Native via LLVM, no global GC pause,
                  per-actor heaps. It is genuinely one of the fastest ways
                  to run millions of concurrent entities.
    C       10    the floor everything else is measured against
    Rust    10
    OCaml    8
    Go       7    GC pauses, but stdlib h2 pooling
    BEAM     4    not fast at byte-bashing, and the agent loop is SSE + JSON

And it would carry **weight 0**, because of one measurement:

    CPU used, 12-agent run   13.13 core-s over 35.7 s wall on 16 cores
    CPU available                       571 core-s
    utilisation                        **2.3%**                        [M6]

The workload is >97% blocked on the network, against a **500 rpm shared pool**
[M8] and 12-second `Retry-After` values. A runtime that is 10x faster buys
microseconds against a twelve-second wait. There is no performance budget here
to spend, which is why ../plan.md cut the language rewrite in the first place
and why a one-line `MaxRetries` fix outranks every rewrite in the build order.

**So Pony's A4 = 3 is not a claim that Pony is slow.** Pony is fast. A4 is
*calendar time to a working fleet layer*, and Pony scores 3 there because
pony.md §3.2 says you would be writing an HTTP/2 client with HPACK and stream
multiplexing before you could take the largest lever in the design — while Go
has it in the standard library today.

The general form of this, which applies to every candidate: **this project's
defining measurement disqualifies speed as a tiebreaker.** If 2.3% ever becomes
60%, add the axis, give it weight 3, and Pony/C/Rust reshuffle to the top
immediately.

---

# 3. Ranking, with the one-line reason

    1.  Rust   8.3   Only candidate strong on every axis except calendar time.
                     Measured 58/60 in 152 lines; expresses C's layouts and
                     reaches C's mmap checkpoint trick; mature h2 + rustls.
    2.  Go     8.1   Loses on bytes (irrelevant now) and bug-class (it let the
                     one real defect through). Wins A2/A3/A4 outright: stdlib h2
                     muxing, a maintained port, and the entire ../plan.md build
                     order is already Go work.
    3.  BEAM   7.5   Now MEASURED: 12/12 both regimes, and the 1-VM run was the
                     fastest fleet of all (36 s). The 6.8x forked-vs-one-VM
                     contrast [M10] is its thesis demonstrated. Still behind Go
                     only on ship-time and the type story.
    4.  OCaml  7.1   12/12 in 294 lines, 4.52 MB/agent, 64 s of opam setup.
                     Best type story here (A6 = 10). Overtakes C now that both
                     are measured: same evidence, far fewer footguns.
    5.  C      6.6   12/12 in 434 lines at 2.10 MB/agent — the leanest fleet
                     measured. Still wrong for the program: A6 = 1 on a
                     network-fed parser outweighs bytes nobody needs.
    6.  Pony   4.3   Feasibility prediction FALSIFIED at agent level [M10]:
                     12/12, one compile error, good stdlib JSON. The fleet-level
                     verdict stands: no h2, scheduler owns fairness.

---

# 4. The result that matters more than the ordering

**Rust and Go are within 0.2 of each other, and the gap is entirely A4.**

Strip A4 (time to a working fleet layer) and Rust wins clearly. Keep it and they
tie. That is not a fudge — it is the actual decision structure:

    greenfield fleet runner, no schedule pressure   →  Rust
    an existing Go harness and a 1-week build order →  Go, and it is not close

We are the second case. ../plan.md items 1–5 are FL2/FL5/FL6/FL9/FL11 — all
**language-independent fleet features**. Building them in Go costs one
engineer-week. Building them in Rust costs one engineer-week *plus* re-earning
Go's 60/60 [M5].

So the ranking's top two are best read as: **"Rust is the better language and Go
is the better decision."** The rewrite trigger in ../plan.md is unchanged and is
still expected never to fire.

---

# 5. What would reshuffle this table

| Change | Effect |
|---|---|
| ~~Anyone runs a BEAM or OCaml agent on the real Median() suite~~ | **DONE [M10]: BEAM 7.5, exactly as predicted.** Gap to Go is now ship-time + types, nothing else |
| FL13 promoted to a hard requirement (survive `kill -9`, zero loss) | A5 weight 2 → 3. C and Rust rise, Go falls |
| A second provider / many lanes appears | A1 weight rises; BEAM's preemptive fairness starts paying |
| Provider caps `SETTINGS_MAX_CONCURRENT_STREAMS` low | A8 weight rises sharply; the 22× spread returns and Rust/C win on bytes |
| A native Pony HTTP/2 client ships | Pony A2 1 → 8, total ~4.9. Still last |
