# Independent rating audit — 8 languages × 9 axes (1–10)

Independent re-rating, no priors, anchored to MEASUREMENTS.md (M1–M17) and to
firsthand reads of the agent sources. Where a number is measured I anchor to the
measurement, not to the house prose. Where I disagree with comparison.md /
docs/lang/* I say so in §2. Scale is 1–10 (10 best on that axis).

**Nim is not built yet** (no toolchain on the box, no `agent-nim/` source — see
MEASUREMENTS.md "Explicitly NOT measured"). Its row is `[EST]` throughout,
derived from language properties only, and carries the most uncertainty. Revise
once builder-nim lands real numbers.

Two guardrails I held to, given the brief:
- **Operation speed is NOT an axis.** The workload is 2.3% CPU / network-bound
  [M6]; every language ties. The old "Pony 1/5 on speed" error is not repeated —
  and on axis 9 (concurrency-model *quality*, not throughput) Pony scores high.
- Concurrency-model quality (axis 9) is judged as a *runtime design* property,
  deliberately decoupled from this workload's network-bound fitness and from
  memory-at-scale (axis 1). A language can have a world-class concurrency model
  and still cost more memory at N=1000 — Pony is exactly that case.

---

## 1. The table

| Axis | Rust | C | OCaml | Go | Pony | Elixir | Erlang | Nim `[EST]` |
|---|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|
| 1. Memory footprint (fleet /agent, M17 N=1000) | **10** | 9 | 6.5 | 7 | 3.5 | 4 | 4.5 | 8.5 |
| 2. Exe/artifact footprint (deps-honest) | **9** | 7 | 6.5 | 7 | 6.5 | 4.5 | 5 | 8 |
| 3. Compile/build time (measured clean) | 3 | **10** | 9.5 | 7 | 5.5 | 8 | **10** | 6 |
| 4. Dev ease | 7 | 5 | 7.5 | **9** | 4.5 | 8 | 4 | 6.5 |
| 5. Dev speed (time-to-working) | 7 | 5 | 8 | **9** | 5 | 8 | 4.5 | 6.5 |
| 6. AI-friendliness | **8.5** | 6 | 7 | 8 | 4.5 | 6.5 | 5.5 | 5 |
| 7. Type completeness | 9.5 | 2 | **10** | 4 | 8 | 3.5 | 3.5 | 6.5 |
| 8. Testing ergonomics | **9** | 5.5 | 8 | **9** | 7 | 8.5 | 6 | 7 |
| 9. Concurrency/runtime-model quality | 8 | 4.5 | 5.5 | 7.5 | 9 | **10** | **10** | 6 |
| **Unweighted mean (orientation only)** | **7.9** | 6.0 | 7.6 | 7.5 | 5.9 | 6.8 | 5.9 | 6.7 |

The mean is flat/unweighted and is **not** a recommendation — the real decision
needs axis weights (ranking.md §1 is correct that "the weights are the
argument"). It's here only to orient. Per-axis justifications below.

### Axis 1 — Memory footprint (MEASURED, M17 N=1000, total /agent)
Raw numbers: C 0.093 · Rust 0.185 · Go 0.489 · OCaml 0.537 · Erlang 1.12 ·
Elixir 1.36 · Pony 1.44 MB/agent.
- **Rust 10** — 185 MB for 1000 agents in one process, holding under *real* TLS
  (pooled conns). The genuine best.
- **C 9** — 93.9 MB is the lowest raw number but M17 flags it flattered (no TLS
  in the mock; C opens a conn per attempt with no pool, so a live TLS fleet adds
  per-conn OpenSSL buffers). Docked below Rust for that, not above it.
- **Go 7** (0.489) · **OCaml 6.5** (0.537) — solid native middle.
- **Erlang 4.5 / Elixir 4 / Pony 3.5** — the three heaviest at goal size; the
  ~60 MB BEAM floor (Erlang/Elixir) and Pony's actor+per-agent-conn cost that
  *grows* with real history. Pony is the single highest total measured.

### Axis 2 — Exe/artifact footprint (deps honest)
- **Rust 9** — 1.8 MB and *self-contained* (nothing to install). Best real
  deployable.
- **Go 7 / C 7** — Go 6.8 MB self-contained vs C's 42 KB that needs
  libssl/crypto (near-universal) + jansson (an install). comparison.md is right
  that C's 42 KB "is a lie once you add its three shared libs"; they roughly
  wash. **Pony 6.5** (685 KB + libssl). **OCaml 6.5** (3.3 MB + libcurl).
- **Erlang 5 / Elixir 4.5** — the 29 KB escript / 1.2 MB escript are cosmetic;
  the real deployable unit includes ~40 MB of BEAM. Penalized honestly for that.

### Axis 3 — Compile/build (MEASURED clean)
erl ~0 (source escript) · c 0.31s · ml 0.41s · ex 2.9s · go 7.3s cold/1–2s warm
· pony 8.2s · rs 18.4s. → **Erlang/C 10, OCaml 9.5, Elixir 8, Go 7, Pony 5.5,
Rust 3.** Rust is the clear loser here (LTO + opt-z + codegen-units=1) — house
agrees, and I keep the 3 rather than softening it.

### Axis 4 — Dev ease
Go's stdlib does everything (HTTP/JSON/TLS/test), 317 LOC → **9**. Elixir (mix,
316 LOC) **8**. OCaml (dune/yojson, 310 LOC, clean) **7.5**. Rust (224 LOC,
borrow-checker friction but great tooling) **7**. C (502+107 LOC, vendor JSON,
own bounds-checks) **5**. Pony (585 LOC, must actorize the loop) **4.5**. Erlang
(714 LOC, no mix, vendored JSON) **4**.

### Axis 5 — Dev speed (time-to-working)
Anchored to M10: OCaml opam→working in 64 s zero compile errors → **8**; Elixir
**8**; Go reference **9**; Rust **7**; Pony/C **5** (Pony's one-compile-error
build still paid the actorize-rewrite tax; C's build "just worked" but is more
LOC); Erlang **4.5**.

### Axis 6 — AI-friendliness (corpus + guardrails-that-catch-AI-mistakes + iteration)
Composite tension. **Rust 8.5** — big/growing corpus + the strongest compile
guardrails (Result/Option/exhaustive match/borrow checker catch AI errors before
runtime; agent-rs was "clean under the red team" M14); only drag is slow
iteration. **Go 8** — largest corpus, most AI-fluent, fast warm iteration, but
weak guardrails (its dynamic-ish typing is *how* the MaxRetries=0 / stale-error
bug shipped). **OCaml 7** — best guardrails but a thinner corpus (AI fumbles
ppx/dune). **Elixir 6.5.** **C 6** — huge corpus (AI fluent) but zero guardrails
turn AI mistakes into silent memory bugs on a network-fed parser. **Erlang
5.5.** **Pony 4.5** — thin training corpus is the real drag and ref-cap errors
are hard for a model; partly offset by strong compile guardrails and the
empirical result (one compile error in the whole build, 12/12).

### Axis 7 — Type completeness (firsthand from sources)
**OCaml 10** — `type t = Bash|Read|Write|Edit`, option types (no null),
exhaustive match, ppx-typed JSON (message.ml/tools.ml). **Rust 9.5** — enums +
Option + Result + serde, no null. **Pony 8** — reference capabilities +
match, race-free by type. **Nim 6.5[EST]** — object variants + Option, but refs
nil-by-default. **Go 4** — structs + string-switch-with-default + nil, no sum
types, no Result (the shipped bug's home). **Elixir/Erlang 3.5** — dynamic;
pattern matching helps at runtime, Dialyzer optional/gradual. **C 2** — enums
are ints, null pointers, no Result.

### Axis 8 — Testing ergonomics
`cargo test`/`go test`/`mix test` are first-class → **Rust 9, Go 9, Elixir
8.5**. OCaml (dune, 30 tests) **8**. Pony (`ponyc test` built-in) **7**. Erlang
**6** (eunit/common_test are mature even though agent-erl used raw selftests —
this is where I nudge erl *above* C, see §2). C **5.5** (you build the harness
behind `#ifdef TEST`).

### Axis 9 — Concurrency/runtime-model quality (design, not throughput)
**Erlang 10 / Elixir 10** — preemptive reduction-counted scheduler (fairness
for free — the axis structures.md says breaks first), per-process heaps (no
global STW pause), supervision trees + "let it crash" + process isolation + hot
reload. The gold standard; reward the fault-tolerance as briefed. **Pony 9** —
actor model, per-actor ORCA heaps, *no global STW pause ever*, data races
statically impossible, built-in backpressure + integrated event loop; docked
from 10 only because the work-stealing scheduler gives no fairness knob (S8) and
actor state isn't serializable (FL13). This is the axis where Pony's genuine
strength shows — high, as it should be. **Rust 8** — no GC, fearless
concurrency, but you *assemble* it (threads + pool); panic=abort limits
catch_unwind isolation. **Go 7.5** — goroutines/channels, mature, recover-based
isolation, but a global GC. **Nim 6[EST].** **OCaml 5.5** — the *measured*
toolchain is 4.14 (systhreads + per-thread curl + runtime lock), not the OCaml-5
effects/domains the lang doc projects. **C 4.5** — pthreads, max control, every
primitive and every bug is yours.

---

## 2. Where I disagree with the house ratings

1. **Pony's memory at scale — house's low-N figure is optimistic; anchor to
   M17.** comparison.md's "fleet PSS/agent" row lists Pony at 9.0 MB, *ahead* of
   the BEAM pair (~53 MB), implying Pony is far lighter than Elixir/Erlang. The
   goal-size measurement says the opposite: at N=1000 under heavy context, Pony
   is **1.44 MB/agent — the highest total of all seven** (worse than Erlang 1.12
   and Elixir 1.36). M17 itself calls out that Pony's builder extrapolated
   ~0.38 MB from a light N≤64 mock and it "does NOT converge on Rust." I rate
   Pony memory **3.5**, same heavy tier as BEAM — not the top-tier the low-N row
   suggests. (Note: being fair to Pony on concurrency does not mean inflating
   its memory — these are different axes and the evidence points opposite ways.)

2. **Pony's overall standing — house 4.3/last undersells the model.** ranking.md
   folds concurrency into "fairness" (weight 3, Pony=3) and "speed" (weight 0),
   so Pony's actual concurrency-*model* quality never scores. On my axis 9 it's a
   **9** (second only to BEAM), and on type completeness an **8**. That lifts my
   unweighted Pony to 5.9, not 4.3. This is a disagreement in *emphasis*, not
   fact: house is right that for *this* network-bound, h2-levered, single-provider
   workload Pony ranks low; I'm scoring the language properties the brief asked
   for, where Pony's model is genuinely strong. Neither the fairness-knob gap nor
   the h2 gap is a concurrency-*model* defect — they're fitness-for-this-fleet
   gaps.

3. **C's fleet memory — I rank it *behind* Rust, not ahead.** The house
   "fleet PSS/agent" row (from low-N M11/M16) and the "42 KB binary" framing can
   read as C being the footprint champion. M17's honest caveat is that C's
   93.9 MB is "flattered by the offline mock (no TLS)" and C has no conn pool. I
   put C at 9 and Rust at 10 on axis 1, because Rust's 185 MB is measured under
   real TLS and C's would rise. I side with comparison.md's own "42 KB is a lie"
   honesty on axis 2 and dock the artifact score accordingly.

4. **Testing: Erlang slightly above C, not below.** comparison.md's ease-of-
   testing order puts erl last, below C. BEAM's eunit/common_test ecosystem is
   materially more complete than C's (which the same doc admits you "build
   yourself"). agent-erl merely didn't lean on it. I rate Erlang 6 > C 5.5.

5. **OCaml concurrency — score the 4.14 that's installed, not the OCaml-5 that
   isn't.** ocaml.md §4 leans on OCaml-5 effects/fibers for its concurrency
   story, but the box has 4.14 (MEASUREMENTS.md header; the effects figures are
   flagged [E]). I rate axis 9 on the measured systhreads reality (5.5), not the
   projected effects runtime.

6. **No disagreement that Rust leads — but I did not inflate the favorites.**
   Rust takes its real loss on compile time (3) and C takes a 2 on type
   completeness; Go takes a 4 on type completeness for the bug class it shipped.
   The favorites earn their top spots on the axes where they're actually strong,
   and eat the axes where they're weak.

---

## 3. Overall read

On the language properties the brief asks about — decoupled from this project's
specific fleet-decision weighting — **Rust is the most complete all-rounder**
(7.9): it wins memory-at-scale under real TLS, ships the only small
self-contained binary, has the guardrails that catch AI mistakes, and its one
genuine weakness (18 s builds) is a dev-time cost, not a runtime one. **OCaml
(7.6) and Go (7.5) are effectively tied behind it** for opposite reasons — OCaml
on the strongest type story measured (sum types, no-null, exhaustive match) and
fast builds, Go on unbeatable dev ease/speed and mature tooling, each paying on
the other's strength. **Elixir (6.8)** rides a genuinely world-class
concurrency/fault-tolerance runtime plus excellent testing, held back only by
BEAM's memory floor and dynamic typing. **C, Pony, and Erlang cluster at
~5.9–6.0 for three different reasons**: C on type-safety and dev friction (right
language for the *structs*, wrong one for a network-fed parser), Pony on
memory-at-scale and a thin AI corpus (despite the best-in-class concurrency
model and strong types), Erlang on dev ergonomics and dynamic typing (its BEAM
runtime scores identically to Elixir's — the choice between them is ergonomics,
which favors Elixir). **Nim (6.7 [EST]) is a projection only** — expected to land
near C/Rust on footprint via the C backend with far better ergonomics, but every
cell is unmeasured until it's built. The headline that survives the audit: no
language dominates every axis; the ranking is entirely a function of which axes
you weight, and the memory/concurrency strengths people reach for first (Pony's
actors, C's tiny binary) are precisely the ones the goal-size measurements most
complicate.
