# Rust — the measured candidate, and the recommendation
Evaluated against ../features.md (F1–F6, FL1–FL11) and ../structures.md (S1–S15).
Companion files: c.md, ocaml.md, pony.md.

> Unlike c.md, ocaml.md and pony.md, **this language was actually run on the
> real task.** Historical figures are preserved in the [consolidated report](../../evidence/report-history.json).

---

# 1. What was measured, not argued

    152 lines implementing F1 + F3(×3) + F4 only
    scored by running the real `go test` suite, not by self-report

    58/60 pass          vs pi-go's 57/60 with 86,206 lines      [M5]
    1.72 MB binary                                              [M5]
    3.81 MB RSS/agent · **0.36 MB PSS/agent**                   [M5]
    21.8 MB for a 60-agent fleet   (pi-go: 484.6 MB — 22×)      [M5]

The 0.36 MB PSS is the number that matters and it is worth understanding *why*
it is so much better than the 1.9 MB single-process figure [M1]: the binary is
1.72 MB and nearly all of it is shared text pages. Across a fleet the runtime
amortises to nearly nothing. This is also why binary size is **not** an
independent axis — it is the thing that gets shared.

# 2. Where it sits per-regime

../footprint.md §4.1 established two regimes with opposite answers. The h2
result [M8] settles which one we are in:

    PROCESS-PER-AGENT     cost = runtime baseline + 1 TLS conn
                          language matters ENORMOUSLY — 22× measured [M5]
    IN-PROCESS, MUXED     cost = task state + conversation + share of a conn
                          language worth ~2%; conversation history is 94% [structures §5]

**The provider negotiates h2 [M8], so the in-process muxed regime is available,
and in that regime Rust's 22× advantage collapses to ~2%.** Choosing Rust for
bytes is therefore choosing it for a regime we are leaving. Choose it for §3.

# 3. The actual case for Rust

1. **It can express c.md's entire design.** `#[repr(C)]` structs, `u32` index
   handles instead of pointers, slab + bump arenas, intrusive lists, an explicit
   state machine instead of a task per agent. Every layout guarantee in
   ../structures.md survives — including the 72 B control block.
2. **It reaches c.md's one unique prize.** The `mmap`'d agent arena that makes
   FL13 checkpoint/restart nearly free (c.md §4.3) is a small `unsafe` module in
   Rust, not a language change.
3. **It eliminates the bug class we shipped.** `Result`, ownership, and
   exhaustive `match` kill the `MaxRetries = 0` defect and make invariant I1
   (an agent in TOOL/VERIFY holds no lane credit) enforceable by the borrow
   checker. Less elegant than ocaml.md §5's sum types; equally effective and
   measured.
4. **Ecosystem is mature for exactly this program.** `h2`/`hyper` for HTTP/2,
   `rustls` or OpenSSL bindings for TLS, `serde_json`, `tokio` — all
   maintained, all widely deployed. Contrast ocaml.md §6 (narrow) and pony.md
   §3.2 (absent).

# 4. Against it

- **No existing port worth adopting.** `Dicklesworthstone/pi_agent_rust` is
  **925,692 lines across 672 files with 248 dependencies** — 10× pi-go, the same
  disease in a language where you would otherwise pay 22× less. Its README
  claims ~4.9 MB RSS idle; the 152-line version measures 3.9 MB [M1]. **Do not
  adopt it.** The language is the interesting artifact; that port is not.
- **Nobody tracks upstream pi for you.** Go's incumbency includes a maintained
  port with a differential parity harness. That is a real, recurring cost.
- **The 152 lines are not the whole agent.** They implement F1, F3(×3), F4. Add
  F5 (compaction — without it long tasks die when the window fills) and F6 (edit
  matching). Budget ~500–800 lines. Neither minimal agent streams; SSE adds
  ~100 lines and changes nothing about footprint.

# 5. Verdict

**If you write a new fleet runner, write it in Rust.** It is the only candidate
that is simultaneously measured on the real task, capable of C's layout
discipline and its mmap checkpoint trick, and backed by a mature h2 + TLS + JSON
stack.

**But note what that sentence does not say.** ../plan.md's build order — items
1–5, roughly one engineer-week — is a set of changes to the *existing Go
harness*, and every one of them is a fleet-layer feature (FL2, FL5, FL6, FL9,
FL11) that is language-independent. The measured 2.3% CPU utilisation [M6] means
a rewrite buys microseconds against a 12-second `Retry-After`.

So the honest form of the recommendation is:

    building the fleet layer now      → Go, in place, per ../plan.md
    if a rewrite ever happens         → Rust, not OCaml, not Pony, not C
    trigger for that rewrite          → ../plan.md's, unchanged; expected never to fire
