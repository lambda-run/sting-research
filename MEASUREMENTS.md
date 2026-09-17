# MEASUREMENTS.md — the single source for every measured number

**Latest reassessment: [M21 — 2026-09-17](#m21--reassessment-of-the-working-tree-2026-09-17).**
Report-quality score, current measurements, ranking and remaining gaps are there.
M1–M20 are dated historical results; M21 qualifications take precedence.

If a number appears in a document, it should be **cited from here**, not
restated. Before this file existed, `108.5 KB` lived in five places and a
correction had to be applied five times by hand — which is how `docs/footprint.md`
ended up needing a "superseded in part" header written by a human.

Box: AMD EPYC-Milan, 16 cores, 62 GB total / ~27 GB available, Linux 6.8,
page 4096, L1d 512 KiB ×16, L2 8 MiB ×16, L3 512 MiB.
Date of all measurements unless noted: **2026-08-26**.

Toolchains present: Go 1.27 · rustc 1.92 · CPython 3.11 · gcc 13.3.0 ·
clang 18.1.3 · OpenSSL 3.0.13 · nghttp2 1.59.0 · curl 8.5.0
Installed 2026-08-26 for the M10 evals: OCaml 4.14.1 + opam 2.1 · Erlang OTP 25 +
Elixir 1.14 · ponyc 0.69.1 (via ponyup) · jansson 2.14. Added later: Nim 1.6.14
(/usr/bin/nim), Zig 0.16, zenc (~/zenc, unversioned, drifts).
(Note: OCaml **4.14**, not 5 — the effects/fiber figures in docs/lang/ocaml.md §4
remain [E].)

---

## M1 — Runtime baselines (process startup only)

| | RSS | PSS | binary |
|---|---:|---:|---:|
| bare C | 1.36 MB | 0.11 MB | 16 KB |
| C + libssl loaded + `SSL_CTX` | +3.2 MB | — | 16,768 B (dyn, `-lssl -lcrypto`) |
| bare Rust (`opt-level=z`, LTO, `panic=abort`) | 3.9 MB | 1.9 MB | 1.72 MB |
| bare CPython 3.11 | 10.1 MB | 3.9 MB | — |
| bare Go runtime | 7.2 MB | 5.7 MB | 6.51 MB |
| Go + one HTTPS handshake | 14.2 MB | 12.8 MB | — |

## M2 — Concurrency and connection primitives

| | cost | method |
|---|---:|---|
| Go goroutine, parked | **2.69 KB** | 100,000 → 293.8 MB |
| Go `crypto/tls` connection, live | **108.50 KB** | 200 live conns |
| **OpenSSL 3.0 client conn** | **48.2 KB** | flat at n=1,000 and n=4,000; SSL obj + BIO pair + ClientHello written, pre-first-read |
| conversation state, one real task | **9.00 KB** | 6.3 KB text + ~2.7 KB struct headers, ~6 turns |

## M3 — C struct layouts (gcc 13.3, x86-64, real `sizeof`)

| struct | size | align |
|---|---:|---:|
| `handle_t` (idx+gen) | 8 B | 4 |
| `msg_hdr_t` | 16 B | 4 |
| `agent_t` (control block) | **72 B** | 8 |
| `lane_t` (AIMD + telemetry) | **88 B** | 8 |
| `cell_t` (MPMC ring) | 8 B | 4 |
| `conn_t` | 72 B | 8 |
| `verify_slot_t` | 24 B | 8 |

Source: `bench/sizeof-c/` (removed in cleanup; recoverable from git history @50bffbe).
Derived: 10,000 × 72 B = **703 KB** — fits in L2 (8 MiB).

## M4 — pi-go struct sizes (`unsafe.Sizeof`, pi-go's own types)

`TextContent` 32 · `ToolCall` 96 · `UserMessage` 40 · `AssistantMessage` 296 ·
`ToolResultMessage` 120 · `Usage` 96 · `ToolDef` 48 · `Context` 64 · `Model` 232
Source: `bench/sizeof-go/` (removed in cleanup; recoverable from git history @50bffbe).

## M5 — The fleet ladder (n=60, identical task, scored by running `go test`)

| harness | lines | binary | pass | RSS/agent | PSS/agent | fleet PSS |
|---|---:|---:|---:|---:|---:|---:|
| pi-go | 86,206 | 14.74 MB | 57/60 | 18.75 MB | 8.08 MB | 484.6 MB |
| Go minimal | 235 | 6.51 MB | 60/60 | 11.76 MB | 5.47 MB | 328.1 MB |
| Rust minimal | 152 | 1.72 MB | 58/60 | 3.81 MB | **0.36 MB** | 21.8 MB |
| Hermes (Python 3.11) | — | — | — | 212.1 MB | 179.5 MB | 11,851 MB (139 lanes) |

## M6 — Runs

    12 agents   12/12 pass   35.7 s wall   peak 225.8 MB RSS / 105.0 MB PSS
    60 agents   57/60 pass   ~48  s wall   peak 1,125 MB RSS / 484.6 MB PSS
                                           → 8.1–8.8 MB PSS/agent, flat over these two points
    2,000 in-process (goroutine/agent, short tasks, NO compilation)
                             peak 136 MB RSS → 63 KB marginal/agent

    CPU, 12-agent run: 13.13 core-s used of 571 core-s available = **2.3% utilisation**
    Failures at n=60:  2 × HTTP 429 (`limit_source: openrouter_shared_capacity`)
                       1 × "Stream ended without finish_reason"

## M7 — Verification (`go test`)

    warm GOCACHE    0.174 core-s/run   → 10,000 runs = 0.48 core-h = 1.8 min wall on 16 cores
    cold GOCACHE   14.011 core-s/run   → 10,000 runs = 38.9 core-h = 146 min wall
                   ────────────────────────────────────────────────
                   **80× lever, and it is a config decision**
    (12 warm runs cost 2.09 core-s in total — the figure once misread as per-run)

## M8 — Limits and provider facts

    ulimit -n            1,048,576 soft AND hard   → fd exhaustion is NOT a risk
    provider ceiling     500 rpm, shared pool
    co-tenancy           144 Hermes lanes on the same pool
    HTTP/2               ALPN `h2` accepted; `curl --http2` → HTTP/2 200   ← 2026-08-26
                         ⇒ multiplexing is AVAILABLE. Not yet read:
                           the advertised SETTINGS_MAX_CONCURRENT_STREAMS

## M9 — Derived (arithmetic on the above, not independent measurements)

    λ_req         500 rpm = 8.33 req/s
    λ_task        8.33 / 6 req-per-task = 1.39 tasks/s
    T_task        ~42 s uncontended
    N_justified   λ_task × T_task ≈ **58 resident agents**   (Little's law)
    at N=10,000   T_task = 10,000 / 1.39 ≈ 7,200 s ≈ 2 h, i.e. 99.4% queueing

## M10 — Five-language agent ladder (n=12, 2026-08-26)

Each agent independently implemented against the bench/agent-go/main.go
contract (same wire format, tools, prompts, retry policy), then run as a
12-agent fleet on the identical Median() task, scored by actually running
`go test`, memory sampled at 1 Hz via smaps_rollup (`bench/run.sh`).

| harness | LOC | binary | pass | wall | peak fleet PSS | PSS/agent |
|---|---:|---:|---:|---:|---:|---:|
| C (`bench/agent-c`) | 434 | 31 KB dyn | **12/12** | 55 s | 25.2 MB | **2.10 MB** |
| OCaml (`bench/agent-ml`) | 294 | 3.2 MB | **12/12** | 43 s | 54.3 MB | 4.52 MB |
| Pony (`bench/agent-pony`) | 450 | 660 KB | **12/12** | 61 s | 93.7 MB | 7.81 MB |
| Elixir, 1 VM × 12 procs | 300 | 1.2 MB escript | **12/12** | **36 s** | 108.2 MB | 9.02 MB |
| Elixir, 12 forked VMs | 300 | — | **12/12** | 48 s | 734.0 MB | 61.2 MB |
| (Go minimal, smoke n=1) | 235 | 6.51 MB | 1/1 | 47 s | — | 12.4 MB solo |

60/60 fleet-task passes across all five languages; zero retries exhausted.
Caveat for cross-ladder comparison: M5 was n=60 — larger n amortises shared
pages, so M5 and M10 PSS/agent figures are not directly comparable.

Findings:
- **The regime contrast, measured in a third language**: Elixir 12-VMs vs
  1-VM is **6.8×** (734 → 108 MB). Marginal agent inside one BEAM VM ≈ **4 MB**
  (builder-measured N=1→2: ~5 MB). Same code, same task, same model.
- **Pony feasibility prediction FALSIFIED at the agent level**: ponyup install
  frictionless (~4 min, no sudo), ponylang/http 0.6.4 + ssl 2.0.1 against
  system OpenSSL worked over HTTP/1.1, JSON is now in the ponyc stdlib and is
  good. ONE compile error in the whole build. Structural cost is real: the
  blocking loop becomes an actor state machine, ~2× Go's LOC.
  The fleet-level h2 argument (docs/lang/pony.md §3.2) is untouched: still no
  HTTP/2 client, so the 100× mux lever remains unreachable.
- **OCaml ecosystem-narrowness claim not borne out on the easy path**: opam
  init → working agent in ~64 s via yojson + curl bindings, zero compile
  errors. Caveat: libcurl (C) did the HTTP/TLS; the pure-OCaml stack
  (cohttp/piaf + ocaml-tls) that the claim targets went untested.
- Solo-agent PSS: C 2.7 MB · OCaml 8.4 MB · Pony 10.1 MB · Elixir 64.1 MB
  (BEAM VM boot 0.30–0.38 s, ~68 MB before any work; Go ≈ 5 ms).

## M11 — v2 ladder: six byte-identical agents (n=12, 2026-08-26)

All six agents upgraded to the v2 contract (F5 deterministic compaction, F6
edit tool, endpoint override) and PROVEN identical before the run: request
bytes captured against a scripted mock and diffed across languages — tools
array, system prompt, message shapes, and the compacted-history profile are
byte-identical in all six. Behavior validated black-box per language:
22 checks — tool error paths, HTTP-429/5xx/body-429 fault injection with
retry-same-body assertion, 20-turn cap, on-disk edit/write effects.

| agent | LOC | pass | wall | fleet PSS | PSS/agent |
|---|---:|---:|---:|---:|---:|
| agent-rs (Rust) | 224 | 12/12 | 90 s | 5.9 MB | **0.49 MB** |
| agent-c (C) | 502+107 test | 12/12 | 71 s | 25.0 MB | 2.08 MB |
| agent-ml (OCaml) | 310 | 12/12 | 74 s | 51.2 MB | 4.27 MB |
| agent-go (reference) | 317 | 12/12 | 68 s | 80.9 MB | 6.74 MB |
| agent-pony (Pony) | 585 | 12/12 | 84 s | 108.3 MB | 9.03 MB |
| agent-ex (Elixir, 12 VMs) | 316 | 12/12 | 57 s | 632.1 MB | 52.7 MB |

72/72. Because the agents are wire-identical, the per-agent spread is now a
pure language/runtime cost, not implementation noise.

Defects found BY THE VALIDATION MACHINERY, not by review or live runs:
- agent-go (reference), v1 AND v2: stale `r.Error` across retries — a body-level
  429 (HTTP 200 + {"error":{"code":429}}) poisoned the response struct; every
  later successful decode left the stale error in place → retries exhausted.
  Present through every 60/60 live run; body-level errors are exactly the
  shared-pool 429 shape from the n=60 failures. Fixed + regression-tested.
- agent-rs v1: tool results capped at 30000 bytes with no "...[truncated]"
  marker (wire bytes silently differed from Go through all v1 runs).
- ponylang/http 0.6.4: `finished()` never fires for Content-Length responses
  (invisible live: OpenRouter always answers chunked). Fixed in-tree.
- 3× independent misreadings of the F5 truncation rule (lazy vs unconditional)
  and 2× improvised tool-schema wording — the byte-diff caught all five.

## M12 — agent-rs fleet mode: the in-process regime, measured (2026-08-26)

Round 4 moved the M11 winner into the regime the design docs argue for:
`--fleet N` runs N agents in ONE process (thread per agent, 256 KB stacks),
sharing one HTTP/1.1 keep-alive connection pool (no h2: kept ureq, zero new
deps; binary went DOWN 6.8 KB). Offline probes against a threaded fleet mock
playing full 9-request conversations (zero API cost):

    N=1     3.9 MB peak RSS          (intercept)
    N=12    9.3 MB   -> 492 KB marginal/agent
    N=50   29.4 MB   -> 529 KB marginal/agent   [builder]
    N=50   21.1 MB   -> ~350 KB marginal/agent  [independent re-run]
    N=200  77.9 MB   -> 323 KB marginal (50->200), 389 KB/agent absolute
    conn pooling at N=200: 88 conns / 1800 requests = 0.44 conns per agent

    vs Elixir one-VM marginal      ~3-5 MB/agent    (M10)  -> ~10x better
    vs process-per-agent Rust      ~490 KB PSS + a TLS conn each

Live check: --fleet 2 against the real endpoint — both agents solved Median
concurrently in one process, TLS conns reused across turns, 2/2 pass.

The structures.md tens-of-KB target was NOT reached, and the floor analysis
says why honestly: per-agent cost is now dominated by the CONVERSATION —
compacted history (~60 KB steady in the probe scenario), in-flight request
bodies, parsed responses, 200 KB tool captures in flight. Below ~300 KB/agent
the lever is history spilling/streaming (S2 arena discipline), not transport.

Freeze held: single-agent wire bytes re-verified identical (the diff caught a
real regression during development — direct struct serialization emits keys in
declaration order vs the old alphabetized path — fixed and pinned by test);
22/22 behavioral; fleet-mode request bodies byte-identical to single mode.

10,000 agents at 389 KB/agent extrapolates to ~3.9 GB in one process —
UNMEASURED above N=200, and §M9's arithmetic still says ~58 residents is
what the shared pool justifies.

## M13 — agent-rs streaming (R5, 2026-08-26)

SSE streaming behind --stream (default off; non-streaming path stays the frozen
conformance baseline — re-verified byte-identical). Deltas assemble into the
exact non-streaming response shape, so history/compaction/dispatch and all
subsequent request bytes share one code path. Stream-ends-without-finish_reason
(the measured n=60 failure class) classifies as retryable.

The one live streaming run hit a REAL truncated stream: logged
"decode: stream ended without finish_reason", backed off, retried, recovered,
solved the task (used edit unprompted), go test ok. The failure class is now
measured as recovered-in-production. +165 LOC, +12.1 KB binary.

## M14 — Round 7: F5 spec correction (all six) + agent-rs hardening (2026-08-26)

A cold-eyes red team (docs/redteam-agent-rs.md) found 6 issues; 4 confirmed
with repros. Two were HIGH:
- **F5 undercounted (SPEC bug, all six agents):** the budget counted
  message.content but not tool_call arguments, where big write/edit payloads
  live (assistant content=None). Repro: a 100KB-write-per-turn history reached
  602 KB — 5x budget — with compaction reporting "under budget". CORRECTED:
  budget = sum(len content) + per tool_call len(name)+len(arguments); step 1
  also truncates old tool-call arguments to 500B+"...[compacted]". Re-baselined
  and re-verified byte-identical across all six (argument lengths now part of
  the conformance profile; the harness was extended so a fat argument actually
  ages past the protected tail and truncates — the first attempt left the fix
  untested).
- **Workdir escape (agent-rs, fleet mode):** read/write/edit accepted absolute
  and ..-containing model-supplied paths; in --fleet N (sibling workdirs) one
  agent could corrupt another's scoring dir. Fixed with safe_join; verified by
  an independent 2-agent repro (bench/conformance/pathescape.py): ../a2/PWNED
  blocked, /tmp absolute blocked, victim's file intact, legit relative write OK.

agent-rs also took: per-agent jittered backoff (was lockstep → fleet
thundering herd), no sleep after the final attempt, an SSE idle/no-progress
guard alongside the 180s wall, and real spawn-failure isolation (with an honest
caveat that panic=abort limits catch_unwind). agent-rs 909→1175 LOC, +4.1 KB.

Clean under the red team (equally a result): no untrusted-input panic paths
(serde returns Null, not panic), retry accounting sound, no fd leaks, no
cross-agent log interleaving.

Final round-7 state: all six agents byte-identical on the R7.2-corrected wire,
22/22 behavioral each; agent-rs additionally passes the fleet path-escape check.

## M15 — agent-erl: pure Erlang, the BEAM-floor control (2026-08-26)

Built to test whether agent-ex's Elixir numbers were inflated by Elixir's extra
stdlib apps. Single self-contained source escript, vendored ~200-line JSON, zero
deps, 714 LOC (472 excl. selftests), 29,331 bytes. Conformance PASS (byte-length
profile identical to canonical), 22/22 behavioral, live Median run passed.

    Elixir (agent-ex) solo PSS   64.1 MB   ~10 BEAM apps (+elixir,logger,compiler)
    Erlang (agent-erl) solo PSS  62.8 MB    7 BEAM apps (kernel stdlib crypto
                                            asn1 public_key inets ssl)
    delta                        ~1.3 MB   NOT a category win

HYPOTHESIS (pure Erlang meaningfully lighter) = FALSIFIED. Erlang loads 3 fewer
apps but the ~60 MB BEAM VM floor dominates both. On BEAM the language choice is
ergonomics, not footprint — and Elixir is materially pleasanter to write. This
retroactively validates using agent-ex as the BEAM data point in M10-M13.

Note on "byte-identical": the conformance differ re-parses captured JSON, so key
ORDER is free across languages; what is pinned is valid JSON with identical
tools/system/shape and identical content + per-tool_call-argument byte-lengths.
Erlang's vendored encoder emits a different key order and still passes — correct,
because the wire semantics (not the serializer's field order) are what matter.

## M16 — Round 8: footprint golf + universal path confinement (2026-08-26)

Completeness probe (bench/conformance/complete.py) found a real workdir-escape
bug: read/write/edit accepted model-supplied absolute or ..-containing paths in
5 of 7 agents (rs + erl already confined). Fixed in all seven — each rejects
such paths in-band before any filesystem touch. Re-verified: seven-way
conformance PASS, 22/22 behavioral each, and complete.py shows CONFINED across
the board. Feature completeness now: core+compaction+retry+confinement
universal; fleet mode = rs+ex; streaming = rs only.

Footprint golf (memory/binary, wire + behavior frozen, no live runs):

    agent   solo PSS      fleet PSS/agent   binary        lever
    ml      13.4 -> 9.0M                     3.3 -> 2.2MB  GC tune + link strip
    go      12.0 -> 8.2M   6.4 -> 3.1M       6.8MB (=)     GOMAXPROCS=1, GC off, 4MiB soft limit
    ex      56  -> 37.6M   3.0 -> 1.4M       1.2MB (=)     +S 1:1, busy-wait off, +P/+Q table caps
    erl     245M -> 43.7M (heavy)   see note                29K (=)       +S 1:1, +P/+Q table caps
    (rs 0.35M and c 2.08M already at the floor)

BEAM workload-sensitivity (erl, the round's most interesting finding): default
16 schedulers each carve their own allocator carriers, so under heavy binary
churn Erlang ballooned to 245M PSS — which is why M15's light-run 62.8M and a
heavy run disagree 4x on the SAME VM. Pinning +S 1:1 flattens it to ~44M
regardless of workload. This applies to Elixir too (same VM); agent-ex's +S 1:1
is the same lever. So the honest BEAM solo floor is ~38-44M golfed, workload-flat
 — not the 55-63M light figures.

All tuning is env-overridable (explicit GOGC/GOMAXPROCS/emu_args win). Rejected
as wrong-direction: upx (Go — decompresses into private pages, destroys fleet
sharing), static libcurl (OCaml — inflates PSS by un-sharing lib pages),
flambda -O3 (OCaml — a compiler rebuild for speculative gains).

Comparison across all metrics (footprint, build, dev ease/speed, AI-friendliness,
type completeness, testing, feature completeness) is in docs/comparison.md and
the published bench artifact (docs/bench.html).

## M17 — Total fleet memory at scale, real workload (2026-08-26)

In-process fleet (--fleet N, one process), heavy-context mock (120KB+ histories
+ tool-output churn — realistic work, not the toy Median task), peak PSS of the
whole process, all agents scored:

    agent    N=1000 total   /agent    wall   model
    C          93.9 MB       0.093 MB  228s    pthreads, conn-per-attempt (no TLS in mock)
    Rust      185.6 MB       0.185 MB   14s    threads + shared conn pool
    Go        489.0 MB       0.489 MB  114s    goroutines, Go recover isolation
    OCaml     537.9 MB       0.537 MB  123s    systhreads, per-thread curl handle
    Elixir   1358.0 MB       1.36  MB  132s    BEAM processes, one VM (+S 1:1 serialises)
    Pony     1443.1 MB       1.44  MB  286s    actors — see correction below
    Erlang   1157.0 MB       1.12  MB          BEAM processes (after +P 16384 fix)
    N=58 earlier: Rust 22.9M / Elixir 114.5M, same trend (per-agent drops with N)

All feature-complete (SSE + fleet) as of round 9, so this is apples-to-apples.
C's 93.9M is lowest but flattered by the offline mock (no TLS; a live TLS fleet
adds per-connection OpenSSL buffers C opens one-per-attempt). Rust's 186M holds
under real TLS (pooled shared conns) AND is 8-16x faster at N=1000 (14s vs
114-286s) — the others' memory-tuned configs serialise CPU at the goal size.

TWO SCALE FINDINGS the low-N measurements hid:
- Pony's builder extrapolated ~0.38 MB/agent from a LIGHT mock at N<=64. Under
  real heavy-context load at N=1000 it is 1.44 MB/agent (1443 MB total) — it does
  NOT converge on Rust; the actor + per-agent connection cost grows with real
  history. A caution against extrapolating fleet cost from light/small runs.
- Erlang's round-8 footprint golf (+P 1024 process cap) CRASHES --fleet 1000
  (VM exceeds the process table at ~2s, 0/1000). The memory golf and fleet mode
  conflict directly; fix in progress (raise +P). A concrete example of an
  optimization for one scale breaking another — only exposed by measuring at the
  goal size, not the toy size.

Both 58/58 and 1000/1000 passed. Two findings:
1. Per-agent memory DROPS with N (base + conn pool amortize): Rust 0.39 -> 0.185,
   Elixir 1.97 -> 1.36. Scale makes the fleet cheaper per agent, not costlier.
2. Elixir's 132s wall at N=1000 vs Rust's 14s is the footprint-golf trade-off:
   +S 1:1 (one scheduler, tuned for the ~58 real-work size) SERIALIZES CPU at
   N=1000. The memory golf cost concurrency at the goal size. For a genuine 1000
   fleet, Elixir would want +S restored (more schedulers, more memory). A real
   tension the low-N numbers hide.

"1000 real coding agents for 185 MB in one Rust process" is the headline: the
whole fleet fits in L3-scale memory. Contrast process-per-agent (no fleet mode,
N x solo): Rust 1000x1.8=1.8GB, Go 1000x8.2=8.2GB, Elixir 1000x37.6=37.6GB.
In-process fleet mode is a 10-40x memory lever — which is why feature parity
(every agent getting --fleet, round 9) is required before the 1000-number can
be compared apples-to-apples across all seven.

Caveat: at N=1000 the threaded mock staggers agents, so not all 1000 hold
peak-history simultaneously; true synchronized-peak would be somewhat higher.
The pass rate (1000/1000) and per-agent trend are the solid signal.

## M18 — Nim (8th agent) + C arena rewrite + verdict report (2026-08-26)

Nim (agent-nim): compiles through C via gcc, ARC/ORC memory. Conformance PASS,
22/22, source-pure. Binary 178 KB, solo PSS 2.3 MB — C/Rust tier on footprint
with real memory safety (a middle path between C's manual memory and Rust's
borrow checker). Answers "Nim is surprisingly good sometimes":
SOLO footprint confirmed C-tier (2.4M). But FLEET is a different story —
measured N=200 = 200MB, exactly 1.0 MB/agent (per-thread OpenSSL TLS client
dominates), extrapolating to ~1GB at N=1000 (mid-pack, ~BEAM tier); the
thread-per-agent model STRAINED at N=1000 (two 1000-agent runs failed/timed out,
where Rust's shared-pool threads do 1000 in 14s). Build flags that won:
`nim c -d:release -d:danger --opt:size --mm:arc --threads:on -d:ssl -d:useMalloc
--passC:-flto --passL:-flto --passL:-s` (ARC beat ORC: acyclic data, no cycle
collector needed). 170KB binary, 429 LOC. Verdict: "between Rust and C — closer
to C on solo numbers, closer to Rust on ergonomics (ARC = deterministic
manual-free memory, value-semantics clarity), at the cost of one sharp stdlib
edge" (Nim 1.6 startProcess is fork-based and deadlocks under threads; fixed
with posix_spawn — a genuine footgun the C impl sidesteps). So: great SOLO agent,
mid-pack at fleet density.

C arena/typed-handle rewrite (conformance PASS + 22/22 held; internal
memory-layer change, wire frozen). The structures.md answer to "can C have type
safety + custom allocators + easy memory": YES on all three —
- Type safety: Role-discriminated MsgRec with checked accessors (refuse wrong
  variant), MsgIdx wrapper vs raw sizes, MsgHandle{idx,gen} where structural
  edits bump the generation so a stale handle derefs NULL. It guards a real
  hazard the moving-vector layout introduces (holding a MsgRec* across a push).
- Allocator: chained-mmap bump arena (256KB blocks), reset-to-free per turn.
- Easy/checkpointable: anonymous now, one flag from file-backed = checkpointable.
HONEST MEMORY RESULT (the null-ish part, as asked): the arena ALONE was a NET
REGRESSION (+8.5KB/agent) — jansson's transient request/response trees dominate
per-agent cost, not the agent's own buffers, and mmap granularity adds overhead.
Net came out ~3% POSITIVE only because the arena enabled a static tools-bytes
splice (jansson dumps the constant tools array ONCE/process instead of a
per-thread tree per agent, killing ~8-10KB/agent). Real wins are malloc-churn
reduction + checkpoint-ready layout + the safety, NOT headline MB. Confirms the
dispatch caveat: keeping jansson for wire JSON means jansson bounds the memory,
so the arena's value is safety/checkpointing, not bytes. Binary +544B, no
pre-existing latent bug found (old jansson nodes were heap-stable).

Independent rating audit (docs/rating-audit.md): a separate reviewer, no priors,
1-10, corrected two house ratings — Pony concurrency-model up (buried strength,
now 9/10) and Pony memory-at-scale down (measured worst, 3.5/10); C behind Rust
on memory (no-TLS caveat). Verdict report: docs/report.html (published artifact),
ranked by the 4 priorities that decide it (features=tie, then memory, run/spawn,
dev). Rust wins 2 of 3 live axes; Go wins dev-iteration.

---

## M19 — Round 13: ten-codebase fix/clean pass, re-verified (2026-09-03)

One reviewer per codebase, same brief: rebuild from clean, run every gate,
fix defects without changing the wire, score. Then a single final sweep from
the lead rebuilt all ten from source and re-ran unit tests + `check.sh` +
`diff.py cap-go-ref` + `validate.py`. Nothing below is self-reported: the
gate columns are the sweep, the footprint columns are `bench/footprint.py`.

`diff.py` gained a top-level-keys check this round. Before it, agent-c had
been sending `"stream":true` on every request (default flipped on in cc23b73)
and still printed CONFORMANCE PASS. agent-zig and agent-zen are streaming-only
by design and now fail that one check honestly; every other check passes.

| agent | build+unit | check | diff (keys) | validate | unit tests before→after | LOC excl tests | artifact | solo PSS |
|---|---|---|---|---|---:|---:|---:|---:|
| rust   | ok | 15 | PASS | 22/22 | 17→23 | 880  | 1.72 MiB | 1.35 MiB |
| go     | ok | 15 | PASS | 22/22 | 24→29 | 752  | 6.52 MiB (static, stripped) | 8.01 MiB |
| nim    | ok | 15 | PASS | 22/22 | 34→81 checks | 621 | 0.16 MiB | 2.37 MiB |
| ocaml  | ok | 15 | PASS | 22/22 | 37→56 | 919  | 2.15 MiB | 7.45 MiB |
| c      | ok | 15 | PASS | 22/22 | +27 checks, ASan/UBSan clean | 1607 | 0.05 MiB | 0.92 MiB |
| pony   | ok | 15 | PASS | 22/22 | 16→18 | 1493 | 0.70 MiB | 5.78 MiB |
| elixir | ok | 15 | PASS | 22/22 | 12→18 | 799  | 1.16 MiB | 38.12 MiB |
| erlang | ok | 15 | PASS | 22/22 | 4→6 groups | 864 | 0.05 MiB (source) | 51.47 MiB † |
| zig    | ok | 15 | keys: `stream` | 22/22 | 0→14 | 1068 | 0.21 MiB | 1.26 MiB |
| zen    | ok | 15 | keys: `stream` | 22/22 | 0→74 checks | 1945 | 0.13 MiB | 0.90 MiB |

† erlang rose from 38.6 MiB because `-mode(compile)` now keeps the compiler
app loaded. In exchange the 15-request mock run went 11.4 s → 0.8 s and
`--fleet 50` went 205 s / 1.66 GB → 6.2 s / 143 MB: the escript had been
running interpreted through `erl_eval` since it was written.

Feature probes (`complete.py`): all ten CONFINED; fleet YES for all except
zig and zen (no `--fleet`); stream YES for all (zig/zen unconditionally).

Worst defect found per codebase, all fixed unless marked:
- **zen** — did not build: `Net.http` in ~/zenc lost its allocator parameter;
  the stale binary kept passing. Also bash inherited stdin (`cat` hangs the
  run) and invalid UTF-8 in tool output went onto the wire raw (provider 400).
- **c** — `"stream":true` shipped by default; `fork` failure fell through to
  `waitpid(-1)` (reaps another fleet thread's child); uninitialised error text
  on non-object tool args (UB); unbounded `tool_calls[].index` allocation.
- **erlang** — ran interpreted (above); a crashing fleet member took the whole
  VM down with a crash dump; `1e5`-style JSON numbers decoded as 0.
- **nim** — bash pipe not CLOEXEC: a sibling fleet thread's child inherited
  the write end and the reader never saw EOF; `-C` as last arg indexed past
  argv under `-d:danger`; `--fleet 0` silently ran single mode.
- **elixir** — `--fleet 0` ran two agents (`1..0` is a descending range);
  a non-string tool arg raised and killed the conversation; no crash isolation.
- **zig** — bash output over 300 KB returned `error: bash: StreamTooLong`
  instead of the 30014-byte truncated result; an H2 reset after bytes had
  arrived fell back to HTTP/1.1 and spliced two responses into one decoder.
- **ocaml** — `Yojson.Safe.Util.member` raises on non-objects: crash on usage
  chunks, delta-less chunks, non-object tool args; a raised transfer left
  partial bytes in the buffer, corrupting the next retry; harness binary was a
  stale hand copy not reproducible from source.
- **rust** — bash inherited stdin; `null` for choices/delta/tool_calls burned
  all 9 retries; usage errors SIGABRT'd under `panic=abort`.
- **pony** — no per-request wall clock and no SSE idle guard: a keepalive-only
  stream hung forever (now retries at 31 s, silence at 182 s).
- **go** — no jitter, slept up to 30 s after the final failed attempt, no
  SSE stall guard. The reference was the cleanest at baseline.

Not fixed anywhere, needs a spec decision: bash tool has no timeout; path
confinement is lexical (symlinks inside the workdir can point out); non-JSON
non-429 4xx bodies are retried through the whole budget in most agents
(agent-c now fails fast); zig/zen default model/URL differ from the pinned
`stealth/ox-alpha`/openrouter (deliberate since cc23b73, model bytes are not
diffed); zig/zen have no `--fleet`; zen cannot implement the SSE stall guard
because zenc's sockets have no timeout API.

## M20 — Round 14: zen onto the spec contract, fleet-50 sweep (2026-09-03)

agent-zen was the last agent besides zig on the cc23b73 contract
(always-stream, no `--fleet`, b.ai defaults). It now implements UPGRADE.md
§6/§9/§12 like the other eight: `--stream` default OFF (no `stream` key on
the wire; the reply is one JSON document decoded into the same accumulator
the SSE path fills), `--fleet N <dir> <prompt>` on zenc OS threads with one
arena and one transport per slot, OpenRouter URL and `stealth/ox-alpha`
defaults with the old env names kept as aliases. The SSE stall guard is still
impossible (zenc sockets have no timeout API); the fs floor has no mkdir, so
fleet workdirs are created through the shell.

Gate on the final formatted binary: check 15/15, `diff.py cap-go-ref` PASS
including top-level keys, validate 22/22, PURE, probes CONFINED / fleet YES /
stream YES. Offline checks 74 → 89 (plain decoder: positional tool_calls
index, null content, string and numeric error codes, truncated body, empty
object, non-JSON 5xx; request shape with and without `--stream`).
`footprint.py` on the standard flags (`-C`, `--stream`): 0.89 MiB PSS,
0.14 MiB artifact, 2176 LOC excl. tests (was 1945; the fleet slot and the
CLI parser are the growth).

Fleet 50 under `conformance/fleetmock.py` (one process, 50 slots, 10 turns
each, `/usr/bin/time`; wall s / max RSS MB; every agent 50/50 slots exit 0):

| agent | wall s | max RSS MB |
|---|---:|---:|
| go | 0.64 | 34 |
| zen | 1.87 | 25 |
| c | 2.38 | 25 |
| rust | 2.43 | 32 |
| ocaml | 2.45 | 48 |
| nim | 2.94 | 54 |
| elixir | 5.45 | 126 |
| pony | 11.28 | 110 |
| erlang | 13.43 | 159 |
| zig | — | no `--fleet` |

zen fleet 8: 0.06 s / 11.5 MB. One run each on one box; use for ranking,
not as a benchmark.

Round 14b, same day: the parts of agent-zen that were working around the
std moved into the std (~/zenc, uncommitted there): `Jsons.text_at /
text_or / whole_or / count`, `Res.ignore / without_err`, `Vec.at` with a
named `OutOfBounds`, `std.core.Rng`, and an `fs.mkdir` floor (env + cap +
fs + runtime, corpus test for created / already there / file in the way /
missing parent). zenc `make verify` is green: 1116 corpus tests, fmt,
determinism. agent-zen ported onto them and onto field defaults (which the
language already had, spelled `field :: T = default`): 2176 → 2035 LOC
(the last 24 from restructuring `call_model` the way agent-nim does: a
classified `attempt` verdict and a nine-line retry loop, 109 → 33 lines),
match blocks 120 → 97, closer-only lines 327 → 295, 89 offline checks,
gate unchanged (15 / PASS / 22 / PURE / probes YES), fleet 50 2.87 s /
27 MB, PSS 0.90 MiB. The remaining size is the language: every `Res` is a
`match`, and `Res<T>` and `Res<T, E>` are distinct types so helpers exist
for one or the other.

Per-metric /10 scores built on M19 + M20 are in `docs/codebase-ranking.md`.
Still open for a spec decision: bash timeout, lexical path confinement,
non-JSON non-429 4xx retry policy, and zig's contract.

---

## M21 — Reassessment of the working tree (2026-09-17)

**Report quality: 6.0/10 before → 8.4/10 after this audit.** These are reviewer
judgments about the report, not agent correctness probabilities. Equal-weight
rubric, applied to the pre-audit document and this revision:

| Report criterion | Before /10 | After /10 | Reason |
|---|---:|---:|---|
| Traceable evidence | 5 | 9 | Added source/artifact hashes, actual toolchains, retained command logs and reference captures |
| Measurement method | 6 | 8 | Three runs, explicit aggregation/units, seeded fleet tasks and on-disk checks; still one host and a mock |
| Validity of verification | 5 | 8 | Fixed false-green exit/count gates and UTF-8/budget accounting; broader semantic coverage remains incomplete |
| Currency and consistency | 6 | 9 | Rebuilt current sources, reran gates, refreshed measurements and ranking; old rounds retained as history |
| Separation of fact and inference | 8 | 8 | Corrected unsupported transport/runtime claims and marked reused subjective scores; live/scale uncertainty remains |

This audit covers the **dirty working tree**, not just commit
`cc23b730d3b59528c69901d239a23e29b25c11c4`. Existing user changes were preserved.
The [evidence directory](docs/evidence/2026-09-17/README.md) contains input source
hashes, compiler versions, build/test logs, reference requests, individual
memory samples and fleet repeats. Reproduce with `bench/reassess.py`; commands
and methodological limits are in that README. Builds used existing caches;
this is not a clean-room reproducibility claim. No live API calls were made.

Environment: AMD EPYC-Milan, 16 logical CPUs, Linux 6.8.0-138. Actual Go compiler
is **1.23.4**, not the historical header's 1.27. Rust 1.92.0, GCC 13.3.0, Nim
1.6.14, OCaml 4.14.1, Pony 0.69.1 and Zig 0.16.0; full versions in
`toolchains.json`. zenc builds successfully at recorded HEAD `937132fd`, with
local changes: the dependency is still not reproducibly pinned.

### Fresh verification and measurement repairs

- All ten rebuilt successfully and passed their offline unit suites, including
  Zen's separately executed test binary. These are rebuilds with installed
  dependencies, not evidence that installation from scratch succeeds.
- All ten produced the expected capture count and passed **22/22 behavioral
  checks each (220 total)**. Nine pass the conformance comparison; Zig still
  sends `stream` by default and fails that comparison. Purity scan passes.
- `check.sh` previously printed the agent's exit code but returned the status
  of `echo`. It now fails on agent failure or an incomplete scripted capture.
- `diff.py` now rejects incomplete captures, counts UTF-8 bytes rather than
  characters, includes tool names/arguments in the final budget, and fails if
  this fixture exceeds its budget. Previously `under-budget=FAIL` was only
  printed. Six regression tests pass, including false-success and non-ASCII
  cases. This does **not** establish all-agent Unicode correctness.
- The feature probe initially failed because a randomly selected port was
  occupied. It now asks the kernel for a free port and closes each server;
  fleet detection also requires successful slot exit files. The initial
  failure log is retained separately from the rerun. The rerun observes lexical
  confinement and streaming for all ten, with fleet support for nine (not Zig).
- `footprint.py` now retains all three untraced samples instead of only their
  maximum. Its raw source-line count includes embedded tests; production LOC
  below excludes the trailing test sections in C, Rust, Erlang and Zig.

### Current measurements

Solo PSS is the **maximum of three sampled process-tree peaks**, with min–max
shown. Artifact MiB is file size, not deployment closure. Fleet figures are
three sequential runs of **50 seeded slots**, plain local HTTP, scripted
read/edit/bash/write calls, no TLS or compiler workload. Wall is median
(min–max); RSS is the maximum `/usr/bin/time` process RSS across repeats,
converted from KiB to MiB. It is not fleet PSS or simultaneous process-tree RSS.

| Agent | Artifact MiB | Solo PSS MiB, min–max | Fleet wall s, median (range) | Fleet max RSS MiB | Production LOC |
|---|---:|---:|---:|---:|---:|
| rust | 1.719 | 1.298–1.435 | 2.43 (2.39–2.45) | 37.61 | 880 |
| nim | 0.162 | 2.988–3.023 | 3.28 (3.25–3.28) | 50.12 | 621 |
| go | 5.375 | 5.920–6.307 | 0.58 (0.57–0.58) | 33.00 | 752 |
| c | 0.042 | 1.080–1.084 | 2.13 (2.09–2.15) | 24.87 | 1607 |
| zen | 0.131 | 0.992–0.992 | 2.70 (2.70–2.77) | 19.65 | 1758 |
| ocaml | 2.153 | 7.410–7.466 | 2.44 (1.68–2.48) | 46.95 | 919 |
| pony | 0.702 | 6.076–6.146 | 11.23 (11.18–11.37) | 110.99 | 1493 |
| elixir | 1.160 | 37.832–37.961 | 32.16 (3.87–96.44) | 124.86 | 799 |
| erlang | 0.046 | 50.240–51.354 | 48.92 (4.20–94.49) | 157.88 | 864 |
| zig | 0.210 | 1.402–1.408 | no fleet | — | 1081 |

Every measured fleet run passed all exit-file, marker-content and source-edit
checks: **27 runs, 1,350 successful slots**. These are scripted task executions,
not 1,350 independently solved coding problems. All solo probes succeeded.

Go has the lowest wall time; Zen has the lowest process RSS at fleet 50 in this
sweep. Elixir and Erlang show large timing ranges despite successful slots.
The cause was not isolated; mock-server capacity, connection/retry behavior
and scheduling are possible contributors. These timings cannot establish
intrinsic language speed. This is a sequential, fixed-order, single-host
experiment with three repeats, not randomized benchmarking or a tail-latency
study. OCaml also crosses a scoring threshold between repeats.

### Updated codebase ranking /10

Use the existing ten equal-weight metrics in `docs/codebase-ranking.md`.
M1 was rechecked; M7–M10 were recomputed using the table above. M2–M6 are
**carried-forward review judgments**, with the observed feature surface
rechecked; they are not a new exhaustive security/code-quality review.
The ranking is therefore provisional. M9 uses median wall time and maximum
RSS, with the single highest applicable time penalty and memory penalty
(non-cumulative within each category); RSS thresholds here are MiB. M10 uses
production LOC. M8 uses maximum PSS. The complete metric vectors and arithmetic
are in `scores.json`. Before scores are the recorded round-14 scorecard, not
measurements taken at the start of this session.

| Rank (ties share rank) | Agent | Before /10 | Now /10 | Interpretation |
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

Differences of a tenth are threshold effects, not demonstrated quality margins.
Zen's PSS is particularly close to the one-MiB threshold. Keep Rust and Nim as
the leading tier under this rubric, and Go/C/Zen as a tied group with different
tradeoffs. This does not replace the fleet-layer language decision or prove
that rewriting the production system is worthwhile.

### Corrections to historical interpretations

M1–M20 remain historical records; these qualifications take precedence when
using them to make current decisions:

1. **“Byte-identical” is too strong for the shared differ.** It checks tools,
   system text, message shape, top-level keys and the final compaction byte-length
   profile. Equal-length different content can pass, and model values are not
   compared. M11's “pure language/runtime cost” conclusion also exceeds the
   evidence: transport, allocation, compiler and tuning still differ.
2. **M17 did not establish the fleet memory figure under real TLS.** Its table
   is an offline mock measurement. Small live checks elsewhere establish
   feasibility, not a TLS fleet density result at that scale. Pooling is a
   plausible advantage, not a substitute for that measurement.
3. **M8/M9 are dated assumptions, not today's provider capacity.** The
   resident-agent target remains conditional on the recorded request rate,
   task duration and requests per task. No current quota/co-tenancy or provider
   settings were revalidated here. The same applies to the README's recommendation.
4. **Source lines and artifact size are limited proxies.** `footprint.py`'s
   raw LOC includes embedded tests, and dynamic artifacts omit their runtime
   dependencies. The observed file closure is workload dependent too.
5. **The old Zen score mixed revisions.** M20's final refactor recorded a
   slower fleet result, while its ranking reused the earlier faster result.
   The current score uses the current source and repeated runs together.

### Remaining gap to a defensible 10/10 report

| Gap | Next evidence needed | Status after this audit |
|---|---|---|
| Live transport and capacity | Matched local TLS/H2 runs, then dated provider quota/throughput observations | Not measured; do not extrapolate HTTP memory to TLS |
| General semantic conformance | Full normalized message comparisons, Unicode and malformed-input fixtures across every agent | Shape/profile checks improved; semantic gap remains |
| Operational robustness | Bounded bash execution, symlink-aware file policy, permanent-4xx tests, stall recovery distributions | Existing spec/runtime gaps remain; not resolved by this report |
| Zig contract | Default-off streaming, fleet implementation, pinned defaults and gates | Still fails the shared default-wire contract; no fleet |
| Reproducible deployment | Locked compiler/dependency builds from clean environments, including zenc | Source/artifact hashes captured; external toolchain remains dirty |
| Scale and tail behavior | Repeated compiling workloads at large N, controlled server load, p95/p99 latency and retry telemetry | Fleet-50 repeats only; observed variance needs explanation |

This change closes reporting gaps in provenance, repeated sampling and gate
reliability. The remaining experiments and runtime work are listed explicitly;
giving the report or any implementation 10/10 would conceal those limits.

---

## Explicitly NOT measured (do not cite these as facts)

- In-process footprint at n > 2,000 **with real compiling tasks** (the n=2,000
  run's agents never invoked the compiler)
- Actual granted rpm while the Hermes fleet is hot
- Recovery-time distribution under `retries=8`
- What occupies ~170 MB in each Hermes lane (11.85 GB across 139 lanes — the
  largest single number on this box)
- OpenSSL established-conn cost after a full handshake + first record read
  (48.2 KB is pre-first-read; ~64 KB is an estimate)
- Effect of `SSL_MODE_RELEASE_BUFFERS` on idle-connection RSS
- OCaml-5 effects and Pony-at-10k remain unmeasured. (Nim is now measured: M18, M19.)
- Whether the scoring suite distinguishes good solutions from lucky ones
  (57/60 measures reliability, not discrimination)
