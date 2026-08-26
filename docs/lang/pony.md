# Pony — what a Pony fleet runner would actually be
Evaluated against ../features.md (F1–F6, FL1–FL11) and ../structures.md (S1–S15).
Companion files: c.md, ocaml.md.

> **MEASURED 2026-08-26 [M10]: the feasibility half of this file's prediction
> was FALSIFIED by the attempt.** ponyc 0.69.1 installed frictionlessly; a
> 450-line agent (one compile error total) went **12/12** on the live n=12
> fleet at **7.81 MB PSS/agent**, over HTTP/1.1 + system OpenSSL, with the
> now-stdlib JSON API — which is genuinely good. Costs confirmed: ~2× Go's LOC
> from actorising the blocking loop. What did NOT change: §3.1 (scheduler owns
> fairness) and §3.2 (no HTTP/2 → the 100× mux lever stays unreachable), which
> are the fleet-level grounds of the verdict.

> **Every number in this file is [E].** `ponyc` is ABSENT on this box
> (verified). Figures derive from Pony's documented runtime, not measurement.
> **[M]** marks a measured C/Go/Rust anchor.

---

# 1. The five questions

    Q1  How cheap is a parked agent?       (72 B in C [M], 2.69 KB in Go [M])
    Q2  How cheap is park/wake?            (S4)
    Q3  Can you express fairness yourself? (S8 — the thing that breaks first)
    Q4  Does the type system forbid the bugs we shipped?
    Q5  HTTP/2 multiplexing?               (S9 — the 100× lever)

Pony answers Q1/Q2 **better than anything else here**, Q4 well, and Q3/Q5
**badly** — and ../structures.md ranks Q3 and Q5 as the two highest-stakes axes.
That inversion is this entire document.

---

# 2. What Pony gives you for free

Pony's runtime *is* most of ../features.md Layer B. This is not a small claim:

    S3  run queue      → per-scheduler-thread work-stealing message queues. Built in.
    S4  wait list      → an actor with no messages is descheduled at zero cost. Built in.
    S11 event loop     → ASIO, integrated with the scheduler. Built in.
    backpressure       → explicit actor mute/backpressure semantics. Built in.
    GC                 → per-actor heaps, ORCA reference counting between actors.
                         **No global stop-the-world pause. Ever.**
    data races         → statically impossible (reference capabilities:
                         iso / val / ref / box / tag).

    actor overhead                ~240–256 B + a per-actor heap chunk   [E]
    × 10,000 agents-as-actors     ~2.5 MB + heaps                       [E]
    vs Go goroutine                2.69 KB × 10k = 26.9 MB              [M]

For a system defined as "thousands of independent things that mostly wait and
occasionally contend for one scarce shared resource," **this is the best-fitting
concurrency model of any language considered.** The lane (S5) is an actor. Each
agent is an actor. The verify pool (S10) is an actor with a queue. Messages
between them are causally ordered and race-free *by type*. A meaningful slice of
the ~1,460 lines of fleet code estimated in c.md §2.2 simply never gets
written.

Q4 is also decent: reference capabilities make the I1 invariant ("an agent in
TOOL/VERIFY holds no lane credit") expressible as an `iso` credit token that
cannot be duplicated or retained. Less elegant than OCaml's sum types
(ocaml.md §5), but real.

---

# 3. What it takes away — and this is what kills it

## 3.1 Q3: fairness is unreachable

../structures.md §6 ranks starvation as **the thing that breaks first**: 10,000
residents against 58 slots, and the tail agent waits hours while nothing
notices. The fix is S8 — stride scheduling over an explicit virtual-time
ordering that you control and can export as a metric.

In Pony you do not schedule actors. The runtime does, with work-stealing queues
tuned for aggregate throughput, not for a fairness property you get to define.
To get S8 you funnel every agent through a lane actor holding its *own* stride
queue of agent `tag`s — which means **you rebuild S8 anyway, inside an actor**,
having given up the ability to inspect, dump, or checkpoint it. You pay for the
runtime's scheduler and then write yours on top of it.

## 3.2 Q5: no HTTP/2

Pony's `net` and `net/ssl` give TLS over TCP, and there is an HTTP/1.1 package.
There is, to my knowledge, **no Pony HTTP/2 client with HPACK and stream
multiplexing.**

../structures.md §S9 identifies muxing as the single largest lever in the design —
and it is now confirmed *available*: openrouter negotiates `h2` via ALPN and
answers `HTTP/2 200` **[M]**. So this is no longer a hypothetical gap. Every
other candidate can take the 100× win and Pony cannot, unless you bind nghttp2
through the C FFI — which is precisely the work you would do in C, minus C's
tooling, plus a reference-capability type system to satisfy at the FFI boundary.

## 3.3 FL13: checkpointing gets no help

An actor's state is not serialisable to disk. Checkpointing 10,000 actors means
each hands out an `iso` snapshot and something writes it — buildable, but Pony
contributes nothing, and the `mmap`'d-arena trick (c.md §4.3, which makes
FL13 nearly free) is unavailable in principle because actor heaps contain
pointers.

## 3.4 What Pony is genuinely best at — and why it does not score here

Pony is fast. It was designed for low-latency actor systems with
high-frequency trading as the motivating domain: native compilation via LLVM,
per-actor heaps, ORCA reference counting, and **no global stop-the-world pause
at any fleet size**. On a latency-bound or throughput-bound workload that
combination is close to unbeatable, and nothing in this file disputes it.

It does not appear in the scorecard because **runtime performance is not an axis
in this project** (ranking.md §2.1). Measured CPU utilisation on the real
workload is **2.3%** [M6] against a **500 rpm shared pool** [M8] with 12-second
`Retry-After` values. A faster runtime buys microseconds against a twelve-second
wait. Pony's strongest property is therefore worth approximately zero here —
which is a statement about this workload, not about the language.

## 3.5 Q1 is fine and irrelevant

256 B/actor beats Go's 2.69 KB **[M]** by ~10×, on a term worth ~25 MB out of
~96 MB at n=10,000 — and it still loses to C's 72 B **[M]**. The concurrency
primitive was never the constraint. ../structures.md §5 shows conversation history
is 94% of the footprint, and that is text; it costs the same in every language.

---

# 4. Footprint rollup [E]

```
  runtime baseline               ~1–2 MB RSS, small static binary        [E]
  10,000 actors                  ~2.5 MB + per-actor heap chunks         [E]
  S2 history                      ~90 MB (identical everywhere)          [M-derived]
  TLS via net/ssl (OpenSSL)        48.2 KB/conn                          [M, C-anchored]
    ...but with NO h2 muxing:      10,000 × 48.2 KB = 482 MB             [M-derived]
                                ──────────────
  TOTAL @ 10k, no muxing            ~575 MB   [E]
  TOTAL @ 10k, with FFI'd nghttp2    ~95 MB   [E]  — i.e. you wrote the C anyway
```

**The rollup is the argument.** Pony's elegant part (actors, 2.5 MB) saves
~25 MB. Pony's missing part (HTTP/2) costs ~480 MB. The language's strength lands
on the small term and its weakness on the large one.

---

# 5. Verdict

**No — and now for a specific reason rather than the vague one.**

Not "the ecosystem is thin." The arithmetic in §4, plus §3.1. Pony is being
asked to do the two things it is worst at:

    the thing that breaks first  (S8 fairness)  → owned by a scheduler you
                                                  cannot direct
    the largest lever available  (S9 h2 mux)    → absent, and confirmed
                                                  available at the provider [M]

while excelling at the thing that was never the constraint (cheap concurrent
entities, worth 25 MB of 96 MB).

**Revisit only if both:** (a) someone ships a native Pony HTTP/2 client, and
(b) the design becomes genuinely message-shaped across many providers and lanes,
where the actor model's causal-ordering and race-freedom guarantees start paying
for themselves. Neither is true today; the design has one provider and one lane.

---

# 6. What would falsify this file

1. **A native Pony HTTP/2 client existing.** That single fact moves the rollup
   from 575 MB to ~95 MB and reopens the whole evaluation.
2. A demonstration that Pony's work-stealing scheduler already bounds tail
   latency well enough that S8 is unnecessary — i.e. measure max-wait across
   10,000 actors contending on one lane actor. If the tail is bounded without
   stride scheduling, §3.1 collapses.
3. The provider *refusing* h2 (it does not — ALPN `h2` accepted, `HTTP/2 200`
   **[M]**). Had that gone the other way, every language would pay 482–1,085 MB
   for TLS, §3.2's penalty would vanish as a *relative* disadvantage, and Pony
   would rank on §2's merits instead.

---

# 7. Lineage and production record — an objection, answered

**Objection raised:** *"Pony is an Erlang derivative and this is used at scale."*

**On lineage:** Pony takes the actor model from Erlang but is not a derivative.
It is statically typed, LLVM-compiled to native code, per-actor GC'd via ORCA,
and its signature feature — reference capabilities (`iso`/`val`/`ref`/`box`/
`tag`) — comes from capability-secure object languages, not Erlang. Shared
concept, different runtime, different type discipline, different failure model.

**On scale:** the at-scale record belongs to **Erlang/BEAM** — Ericsson,
WhatsApp, RabbitMQ, Discord — not to Pony. Pony's most visible production user
was Wallaroo Labs' streaming engine, and that company wound down. Pony is a
well-designed language with a small production footprint.

**But the instinct behind the objection was right, and this evaluation
under-weighted it.** "Thousands of mostly-idle entities contending for one
scarce resource, where the tail must not starve and the system must survive
partial failure" is exactly what the actor model proved itself on. That argument
deserves to be made with the runtime that proved it — so it now is, in
**beam.md**, which scores materially better than this file.

The decisive contrast, and it is worth stating because it is the same actor
model reaching opposite conclusions:

    §3.1 penalises Pony because its work-stealing scheduler owns fairness and
         gives you no knob — S8, the thing ../structures.md says breaks first
    BEAM's scheduler is PREEMPTIVE by reduction counting, so it hands you that
         fairness for free (beam.md §2.1)

    §3.2 penalises Pony for having no HTTP/2 client — a 480 MB penalty on the
         largest lever in the design
    BEAM has mint / gun / finch, so it takes the 100x win (beam.md §2.3)

Pony's verdict is unchanged. What changed is *why*: not "the actor model is a
poor fit" — it is the best fit here — but "Pony is the wrong actor runtime for
these two specific axes."
