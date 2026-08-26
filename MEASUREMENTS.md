# MEASUREMENTS.md — the single source for every measured number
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
Elixir 1.14 · ponyc 0.69.1 (via ponyup) · jansson 2.14. Still absent: `nim`.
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
- Anything about Nim — no toolchain installed. (OCaml/Pony/BEAM agent-level
  figures now measured: M10. OCaml-5 effects and Pony-at-10k remain unmeasured.)
- Whether the scoring suite distinguishes good solutions from lucky ones
  (57/60 measures reliability, not discrimination)
