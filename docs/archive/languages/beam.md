# BEAM (Erlang / Elixir) — added because the Pony objection was half right
Evaluated against ../features.md (F1–F6, FL1–FL11) and ../structures.md (S1–S15).
Companion files: go.md, rust.md, c.md, ocaml.md, pony.md.

> **MEASURED 2026-08-26 [M10]** — no longer [E] at the agent level: a 300-line
> Elixir agent went **12/12** in both regimes, and the single-VM fleet was the
> fastest run of all five languages (36 s). The regime contrast is now a BEAM
> measurement: 12 forked VMs = 61.2 MB/agent vs one VM × 12 processes =
> 9.0 MB/agent, **marginal ~4 MB** — a 6.8× spread that is §1's thesis
> demonstrated. §2.4's "wash" call was wrong per-OS-process and right
> in-process. Ranking: 6.5 → **7.5**, exactly what §4's falsifier predicted.

> **[E] throughout.** No BEAM toolchain on this box. But unlike pony.md, the
> claims here are about a runtime with three decades of production evidence
> behind them, so the estimates are better anchored.

---

# 1. Why this file exists

The objection was: *"Pony is an Erlang derivative and this is used at scale."*

Half right, and the half that is right matters more than the half that is not.

**Not quite right on lineage.** Pony took the actor model from Erlang, but it is
not a derivative — it is statically typed, compiled to native code via LLVM,
garbage-collected per-actor by ORCA, and its distinguishing feature (reference
capabilities: `iso`/`val`/`ref`/`box`/`tag`) comes from capability-secure object
languages, not from Erlang. Different runtime, different type discipline,
different failure model.

**Not right on scale, for Pony specifically.** The at-scale record belongs to
Erlang/BEAM — Ericsson switches, WhatsApp, RabbitMQ, Discord. Pony's most
visible production user was Wallaroo Labs' streaming engine, and Wallaroo Labs
wound down. Pony is a well-designed language with a small production footprint.

**But the underlying instinct is correct, and I under-weighted it.** "Thousands
of mostly-idle things contending for a scarce shared resource, where the tail
must not starve and the system must survive partial failure" is *precisely* what
the actor model was built at scale to do. If that argument is going to be made,
it should be made with the runtime that actually proved it — which is BEAM, not
Pony. So: this file.

---

# 2. BEAM against the axes that ../structures.md says matter

## 2.1 S8, fairness — **BEAM is the only candidate that gives it for free**

../structures.md §6 ranks starvation as the thing that breaks first: 10,000
residents, ~58 slots [M9], and the tail agent waits hours while nothing notices.
Every other language in this directory requires you to *build* stride scheduling
(S8) to fix that.

BEAM's scheduler is **preemptive, by reduction counting**: every process gets a
budget of reductions and is descheduled when it exhausts it, regardless of what
it is doing. There is no cooperative yield point to miss and no work-stealing
heuristic to fight. Fairness is a runtime property, not a data structure you
maintain.

This is a genuine, structural advantage and it is on the axis this project
identified as most dangerous. **It is exactly what pony.md §3.1 penalised Pony
for lacking** — Pony's work-stealing scheduler optimises throughput and does not
hand you a fairness knob. Same actor model, opposite answer on the question that
matters.

## 2.2 FL13, checkpoint/restart — **BEAM's entire thesis**

FL13 is the largest unowned gap in this project (README, panel/round2/converge.md
item (c)(4)): at multi-hour effective task times, nothing survives a restart.

BEAM's answer is supervision trees, process isolation, and "let it crash" —
restart semantics are the language's central design commitment, not an add-on.
Combined with `mnesia`/DETS or plain disk logging for agent history, FL13 goes
from "nobody has designed this" to "use the standard pattern."

It is a *different* answer from c.md §4.3's mmap'd arena (which is cheaper and
more complete), but it is a real one, and it is the only other candidate that
brings anything to this axis at all.

## 2.3 S9, HTTP/2 — available, unlike Pony

`mint` (low-level HTTP/1+HTTP/2 client), `gun`, and `finch` cover HTTP/2 with
multiplexing. The provider negotiates h2 [M8]. So the 100× lever
(../structures.md §S9) is reachable — this is the axis where pony.md §3.2 took
a 480 MB penalty and BEAM does not.

## 2.4 Bytes — roughly Go-class, i.e. fine

    BEAM process, minimum heap    ~2.6 KB [E]  (≈ 300 words)
    Go goroutine, parked           2.69 KB [M] — near-identical
    C control block                   72 B [M]

At n=10,000 that is ~26 MB against a ~96 MB total, of which 90 MB is
conversation history [M2] and is language-independent. Bytes are not an argument
for or against BEAM. Per-process heaps do mean no global GC pause, which matters
more than the absolute number.

## 2.5 Where BEAM is weak

- **Dynamic typing.** The `MaxRetries = 0` defect class (go.md §4) is not
  eliminated. Dialyzer is optional, gradual, and success-typed — genuinely
  useful, materially weaker than ocaml.md §5 or Rust's `Result`.
- **Binary/JSON throughput.** BEAM is not fast at byte-bashing, and the agent
  loop is SSE framing + JSON parsing. At **2.3% CPU utilisation** [M6] this
  costs nothing measurable, which is the one place this project's headline
  measurement genuinely settles an argument.
- **No layout control.** ../structures.md's arenas, index handles and 72 B
  control blocks are inexpressible. You get processes and you like them.
- **Nothing measured on our task**, unlike go.md and rust.md.

---

# 3. Verdict

**The strongest candidate nobody had considered, and it does not displace Go.**

BEAM is the only language here that answers the two hardest open questions —
S8 fairness (the thing that breaks first) and FL13 restart (the thing nobody
owns) — with runtime guarantees instead of code you have to write and then
maintain. That is a real finding and it came from the Pony objection, not from
this project's own analysis.

It does not win because:

    the fleet-layer work (../plan.md items 1–5) is one engineer-week in Go
        and would be one engineer-week PLUS a rewrite here
    Go already has h2 muxing, the largest available lever [M8]
    bytes are a wash (§2.4), so there is no footprint case
    nothing is measured, against Go's 60/60 and Rust's 58/60 [M5]

**Where it would win:** if this became a long-lived, multi-provider,
fault-tolerant service where agents must survive node restarts and the operator
cares more about tail latency and uptime than about bytes or raw parsing speed.
That is a plausible future for this project and not its present.

# 4. What would falsify this file

1. Build the fleet layer's scheduler (S5–S8) in Elixir against a throttled mock
   at 50 rpm with n=1,000, per ../plan.md item 2's test. If reduction-based
   preemption alone bounds max-wait without an explicit stride queue, §2.1 is
   confirmed and BEAM moves ahead of Rust.
2. Measure a BEAM process holding a 9 KB agent history. If the per-process heap
   grows past ~15 KB with real conversation state, §2.4's "wash" is wrong.
3. Show `mint`/`gun` sustaining ~100 multiplexed streams on one h2 connection to
   this provider. That is the load-bearing assumption for every in-process design
   and it is unverified for every language except Go.
