# OCaml 5 — what an OCaml fleet runner would actually be
Evaluated against ../features.md (F1–F6, FL1–FL11) and ../structures.md (S1–S15).
Companion files: c.md, pony.md.

> **MEASURED 2026-08-26 [M10]:** built (294 lines) and run — **12/12** on the
> live n=12 fleet, **4.52 MB PSS/agent**, opam→working agent in 64 s with zero
> compile errors. §6's "narrow" claim not borne out on the easy path — with the
> caveat that libcurl did the TLS; the pure-OCaml h2 stack remains untested.
> Toolchain is OCaml **4.14**, so §4's effects/fiber figures stay [E].

> **Every number in this file is [E].** `ocaml` and `opam` are ABSENT on this
> box (verified). Figures are derived from OCaml's documented runtime
> representation, not measured. Flagged loudly because ../footprint.md §5 lists
> "answered a memory question with an unmeasured figure" among its own errors.
> **[M]** marks a measured C/Go/Rust anchor.

---

# 1. The five questions

../structures.md §1.2 settled the shape: 10,000 residents against 58 justified
slots is a design that is **99.4% queueing**. So the language questions are:

    Q1  How cheap is a parked agent?       (72 B in C [M], 2.69 KB in Go [M])
    Q2  How cheap is park/wake?            (S4)
    Q3  Can you express fairness yourself? (S8 — the thing that breaks first)
    Q4  Does the type system forbid the bugs we actually shipped?
    Q5  HTTP/2 multiplexing?               (S9 — the 100× lever, CONFIRMED
                                            available: openrouter negotiates h2 [M])

OCaml's answers: Q1 mediocre-but-fixable, Q2 good, Q3 **yes**, Q4 **best of any
candidate**, Q5 yes with caveats.

---

# 2. Representation — what a struct becomes

The uniform value representation is the whole story:

    every value is one 64-bit word
    ints are 63-bit, tagged, UNBOXED — good, our fields are all u32-ish
    every record/block carries a 1-word header (size + tag + colour)
    int32/int64 AS FIELDS are BOXED: 8 B → pointer + 2-word block = 24 B
        ⇒ use plain `int`, never `int32`, inside hot records
    floats in a record are boxed unless the record is all-float (flat)

../structures.md S1's `AgentCB` — 17 fields, **72 B in C [M]** — as an idiomatic
OCaml record of `int`s:

    header                          8 B
    17 fields × 1 word            136 B
                                ───────
    AgentCB, idiomatic OCaml      144 B   [E]  = 2.0× C
    × 10,000                     1.44 MB  [E]  (vs 703 KB in C [M])

**2× on a term worth 0.7% of the fleet total.** Say it plainly and move on —
this is the number people reach for first and it decides nothing.

## 2.1 The representation decision that actually matters

Put the arenas *outside* the OCaml heap:

    Bigarray.Array1 of int32  →  flat C layout, never traversed by the GC
      S1 agent arena   : exactly C's 72 B/agent, via generated offset helpers
                         (mechanical, ugly, correct)
      S2 history arena : 90 MB of bytes the major GC never marks

Why this beats the 2× question: **S2 is 90 MB of live data at n=10,000
[M-derived].** On the OCaml heap that is 90 MB the major collector must mark on
every cycle. In a Bigarray it is invisible. The real design rule is not "OCaml
records are 2× C," it is **"keep the big arenas off the heap"** — which OCaml
supports natively and which C forces on you anyway.

---

# 3. GC

    minor heap   256 KB per domain, default; generational copying collector
    major heap   incremental mark-and-sweep; OCaml 5 runs it in parallel across
                 domains with short sync points, not a global STW pause
    domains      one per core (16 here). Domains are OS threads, NOT agents.

After §2.1 the allocation profile is short-lived JSON fragments and message
strings — minor-heap-friendly, most of it dying before promotion. With arenas
in Bigarray the major heap stays in the kilobytes, so GC pause is a non-issue
**by construction rather than by tuning**. [E]

Contrast with the thing this project actually feared: a Go GC scanning 10,000
live agent contexts. The Bigarray discipline removes that fear structurally.

---

# 4. Effects / fibers — Q1 and Q2

OCaml 5 effect handlers give one-shot continuations: the agent loop is written
as straight-line code (../structures.md §2's "stackful" style) and suspends at the
I/O points.

    fiber, small stack segment    ~a few hundred B to ~1 KB   [E]
    Go goroutine, parked           2.69 KB                    [M]
    C state-machine control block     72 B                    [M]

OCaml lands **between** Go and C — probably 3–10× cheaper than a goroutine,
5–15× more than an explicit control block. At n=10,000 that is ~10 MB vs
~0.7 MB against a ~96 MB total. Not decisive.

**What is decisive:** a suspended fiber, exactly like a parked goroutine,
cannot be `memcpy`'d to disk. FL13/S14 (checkpoint/restart — the largest
unowned gap in the whole design) still requires the explicit state machine.
Effects buy readable code and sell your free checkpointing. That is the same
trade Go already made, and it is the one place OCaml's nicest feature works
against the architecture.

Recommendation if OCaml is chosen: **state machine over Bigarray for the agent,
effects/eio only for the I/O plumbing.** You give up the pretty agent loop and
keep serialisability.

---

# 5. Q4 — the type system. This is OCaml's entire case.

The defect this project actually shipped: `MaxRetries` defaults to 0,
`cmd/pi` never sets it, and a complete, working, 429-classifying backoff in
`ai/retry_loop.go` is therefore **dead code in the CLI [M]**. Found by reading,
not by any test.

That is a *config-default-nobody-set* bug, and it is unrepresentable if you
simply decline to provide a default:

    type retry_policy = { max : int; base : float; cap : float }
    type session = { ...; retry : retry_policy }   (* no default; must construct *)

The compiler refuses to build a `session` without a decision. Same treatment for
the invariants ../structures.md could only state as prose:

**I1 — "state ∈ {TOOL, VERIFY, COOLING} ⇒ holds no lane credit"**

    type agent =
      | Runnable of ready
      | Inflight of ready * credit        (* only this variant carries credit *)
      | Tool     of ready
      | Verify   of ready
      | Cooling  of ready * deadline

An agent in `Tool` *structurally cannot* be holding lane credit. ../../panel/round2/converge.md
item (c)(1) — "does an agent hold a metered lane while `go test` runs?" — stops
being a question a reviewer has to remember to ask, which is the only kind of
question that reliably goes unasked.

**The 8-state machine (../structures.md §2)** → a sum type with exhaustive
matching. Add a state and the compiler enumerates every site that must handle
it.

**Tool dispatch (F3)** → a sum type, not a string switch with a silent default
that drops unknown tool names.

This is the strongest argument in any of the three language files. It is not a
footprint argument and it must not be scored on the footprint axis.

---

# 6. Q5 — ecosystem

    eio           effects-based IO; the OCaml 5 concurrency story    good fit
    h2 / httpaf   HTTP/2 + HTTP/1.1 (anmonteiro et al.)              EXISTS
    piaf          HTTP client over h2 + eio                          EXISTS
    ocaml-tls     pure-OCaml TLS; or `ssl` (OpenSSL bindings)        EXISTS
    yojson/jsonm  JSON, including streaming                          EXISTS

*This corrects ../footprint.md §4.2, which called the ecosystem "thin."* It is not
thin — h2 and piaf are real HTTP/2 client implementations, and the provider
does negotiate h2 **[M]**, so they are usable here. It is **narrow**: few
maintainers, and you would be an early user of the exact combination this design
leans on (eio + piaf + h2 + streaming SSE + long-lived connection reuse). The
risk is not "the library doesn't exist"; it is "you own the bug when
`SETTINGS_MAX_CONCURRENT_STREAMS` interacts badly with your reuse pattern, at
11pm, alone."

---

# 7. Footprint rollup [E]

```
  runtime baseline                    ~2–4 MB RSS, ~1–2 MB binary        [E]
  S1 arena, idiomatic records          1.44 MB @ 10k  (2× C)             [E]
  S1 arena via Bigarray                 703 KB @ 10k  (= C exactly)      [E]
  S2 history (Bigarray, off-heap)        90 MB @ 10k  (same in every language) [M-derived]
  fibers @ 10k                         ~3–10 MB                          [E]
  TLS × 2 conns, h2-muxed              ~100–220 KB                       [M-anchored]
                                     ──────────────
  TOTAL @ n=10,000                    ~100–110 MB    [E]

  vs C          ~96 MB   [M/E mixed]
  vs Go, in-process, 1 conn/agent  ~1.2 GB   [M-derived]
```

**Within ~10% of C.** Footprint is not a reason to choose OCaml and not a reason
to reject it.

---

# 8. Verdict

**Credible, for exactly one reason, and it is not bytes.**

Footprint is a wash against C (§7). Fibers are cheap but cost you FL13 (§4).
The case is §5: the two defect classes this project has *actually produced* — a
config default nobody set, and an invariant that exists only as prose in a
design document — are both compile-time impossibilities in OCaml.

Against it: you are an early user of the eio+piaf+h2 streaming combination, and
the effects story pulls against checkpointing.

**Score OCaml on correctness. If it wins, it wins on §5 alone.**

Note the gap to the incumbent recommendation: Rust already eliminates most of
that bug class (`Result`, ownership, exhaustive `match`) less elegantly, *and*
is measured — 0.36 MB PSS/agent, 58/60 on the real suite, 152 lines **[M]**.
The OCaml-vs-Rust gap on Q4 is real but narrow; the gap on ecosystem maturity
is real and wider.

---

# 9. What would falsify this file

1. `opam install eio piaf h2` and a ~200-line OCaml agent scored on the same
   Median() suite. **≤250 lines and ≥58/60 ⇒ §6's ecosystem risk is overstated
   and OCaml moves ahead of Rust on the strength of §5.**
2. Measure a parked OCaml 5 fiber. ≤300 B ⇒ §4's range is wrong at the top and
   the stackful ergonomics come nearly free.
3. Measure a Bigarray-backed arena against the C `sizeof` numbers. If the offset
   helpers cost more than ~10% in dispatch overhead, §2.1's whole trick is
   weaker than claimed.
