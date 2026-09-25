# Fleet runtime structures — pseudocode, and what each one costs
Layer B of features.md (FL1–FL14) worked out as data structures.
Sizes tagged **[M]** are measured on this box (16 cores, 62 GB, Linux 6.8,
gcc 13.3, OpenSSL 3.0.13); **[E]** is estimate. C layouts measured with a real
`sizeof` program, not counted by hand.

footprint.md answered "what does one agent cost." This file answers "what does
the machinery that runs ten thousand of them cost, and what is it made of."

---

# 1. First, the arithmetic that decides everything else

## 1.1 This is not C10K

C10K was 10,000 sockets against a box with the CPU to serve them; the fix was
structural (epoll instead of select). Our shape is inverted:

    resource            supply           demand at 10k       ratio
    memory              27 GB free       ~1.1 GB [E]         fine
    CPU                 16 cores         2.3% used [M]       fine
    file descriptors    1,048,576 [M]    ~10k                fine
    PROVIDER REQUESTS   500/min [M]      60,000/task-sweep   120x SHORT

Everything except the last row is a non-issue at 10k. The last row is 120x
short. So the structures below are not there to make 10k agents *fit* — they
fit trivially — they are there to decide, fairly and cheaply, **which 8 of the
10,000 get to speak this second.**

## 1.2 Little's law, which nobody in the panel ran

    λ_req    = 500 rpm            = 8.33 req/s              [M]
    per task = ~6 requests                                   [M]
    λ_task   = 8.33 / 6           = 1.39 tasks/s
    T_task   = ~42 s wall (uncontended, n=12 and n=60 runs)  [M]

    Little:  N_justified = λ_task × T_task = 1.39 × 42 ≈ 58 resident agents

**58.** The n=60 run was not a small experiment; it was, by accident, exactly
the box's saturation point. That is why it 429'd.

Run it the other way for the target:

    N = 10,000  ⇒  T_task = N / λ_task = 10,000 / 1.39 ≈ 7,200 s ≈ 2 hours

10,000 residents is arithmetically identical to "each task now takes two hours,
of which 41 seconds is work and 7,159 seconds is queueing." 99.4% queue.

**Therefore the only interesting properties of a 10k design are queue
properties**: fairness, starvation bound, wake cost, requeue amplification,
deadline behaviour, and what happens when the process dies holding 10k × 2
hours of unpersisted work. Memory is a rounding error and this file will show
that in bytes.

---

# 2. The agent as a state machine, not a stack

The single largest structural decision. Two ways to hold "an agent that is
waiting":

    stackful (goroutine / thread / OCaml fiber)
        agent state lives in a call stack, parked mid-function
        Go goroutine, parked:            2.69 KB  [M]
        × 10,000                        26.9 MB
        pro: the agent loop reads like the pseudocode in footprint.md §2

    stackless (explicit state machine + control block)
        agent state lives in a struct; the loop is a switch
        C control block:                    72 B  [M]
        × 10,000                          703 KB
        pro: 38x smaller, trivially serialisable (→ FL13 checkpointing),
             inspectable (dump the fleet's state as a table)
        con: you write the state machine by hand

38x on a term that is 2% of the total (§9) — so **this is not a memory
decision.** It is a *checkpointability* decision. A parked goroutine cannot be
written to disk; a 72-byte control block can. FL13 is the reason to prefer the
state machine, and FL13 is currently unowned.

The state set, which is small enough to be worth naming:

    NEW      → RUNNABLE                     admitted to the fleet
    RUNNABLE → INFLIGHT                     got a token, request on the wire
    INFLIGHT → TOOL      (tool_calls)       local work, holds NO lane
    INFLIGHT → COOLING   (429/5xx)          on a timer wheel slot
    INFLIGHT → DONE      (no tool_calls)    finished
    TOOL     → VERIFY                       wants a `go test` slot
    TOOL     → RUNNABLE                     wants to talk again
    VERIFY   → RUNNABLE | DONE
    COOLING  → RUNNABLE                     timer fired, requeued with aging
    any      → DEAD                         deadline exceeded / unrecoverable

Two invariants worth enforcing in the type system (see lang/ocaml.md §5):

    I1: state ∈ {TOOL, VERIFY, COOLING} ⇒ agent holds no lane credit
    I2: state = INFLIGHT ⇒ exactly one conn+stream is charged to this agent

I1 is ../panel/round2/converge.md's missed item (c)(1) — lane-holding during verification —
expressed as something a compiler can check rather than something a reviewer
must remember.

---

# 3. Structure catalogue

Each entry: what it is, the pseudocode, the bytes, and the failure it prevents.

## S1 — Agent arena (FL1)

Slab of fixed-size control blocks, index-addressed. No pointers, no per-agent
allocation, no GC pressure, O(1) alloc/free from a free-list threaded through
the dead slots.

```
Handle = { idx: u32, gen: u32 }                          // 8 B [M]

AgentCB = { gen:         u32          // ABA guard: stale handle ⇒ gen mismatch
          , state:       u8           // §2 state machine
          , lane:        u8           // which provider lane
          , attempt:     u8           // retry counter (feeds backoff)
          , turn:        u8           // agent-loop turn counter
          , wq_next:     u32          // S4 intrusive wait list
          , wq_prev:     u32
          , tw_next:     u32          // S7 intrusive timer wheel
          , hist_off:    u32          // S2 offset into history arena
          , hist_len:    u32
          , hist_tokens: u32          // cached; never re-tokenise to decide compaction
          , conn:        u32          // S9 pool index
          , stream_id:   u32          // H2 stream on that conn
          , cwd_id:      u32          // S12 interned path
          , rng:         u32          // per-agent seed → decorrelated jitter
          , enqueued_ms: u32
          , vtime:       u64          // S8 stride virtual time
          , deadline_ns: u64
          }                                              // 72 B [M]

Arena = { slots: AgentCB[CAP], free_head: u32, live: u32 }
```

    10,000 × 72 B  =  703 KB  [M]
    L2 cache/instance = 8 MiB [M]  ⇒ the entire fleet's scheduling state fits in L2

72 B is two cache lines; dropping `deadline_ns` to a u32 relative-ms makes it
exactly 64 B = one line. Worth doing if the scheduler ever becomes hot, which
at 8.33 req/s it will not.

**Prevents:** per-agent allocation, pointer chasing, and use-after-free of a
recycled agent (the `gen` field turns it into a cheap error instead).

## S2 — History arena (FL1) — *the only structure that is actually large*

```
MsgHdr = { len: u32, tool_id: u32, tokens: u32, role: u16, flags: u16 }  // 16 B [M]
         followed inline by `len` bytes of payload

History = bump-allocated region per agent; messages appended, never patched
```

    measured mean conversation, real coding task:  9.0 KB/agent [M]
      of which struct headers ~2.7 KB, text payload 6.3 KB
    × 10,000 = 90 MB [M-derived]

This is 8x the *entire rest of the fleet's structures combined* (§9) and it is
the one term that grows with task depth. Three levers, in order of value:

    F5 compaction        cap history at a token budget; summarise the middle
    S12 interning        system prompt + tool defs are identical across 10k agents;
                         store once, reference by id — saves ~2 KB × N [E]
    arena, not malloc    9 KB in ~13 appends via malloc = 13 headers + fragmentation;
                         bump allocation makes free O(1) (reset the offset)

**Prevents:** the only genuine memory growth curve in the design.

## S3 — Run queue (FL2) — bounded MPMC ring

Vyukov bounded MPMC: array of cells with a sequence number, CAS on the
sequence, no locks, no allocation, and — critically — **bounded**.

```
Cell  = { val: u32, seq: u32 }                           // 8 B [M]
Ring  = { cells: Cell[N]              // N power of two
        , head: u64  @cacheline       // padded: producers and consumers
        , tail: u64  @cacheline       //   must not share a line
        }

push(h):  if full → REJECT (backpressure), never grow
pop():    → Handle | EMPTY
```

    16,384 cells × 8 B = 128 KB [M]  (headroom over 10k residents)

Boundedness is the feature, not a limitation. An unbounded queue converts
overload into unbounded latency and then into OOM, silently; a bounded one
converts it into a rejection you can log, count, and act on. This is the
structure that makes "we are 120x short on provider capacity" *visible* rather
than merely slow.

**Prevents:** invisible overload; lock contention on the hot path.

## S4 — Wait list (FL3) — intrusive, zero-allocation park

Parked agents live on a doubly-linked list threaded **through the agent control
blocks themselves** (`wq_next`/`wq_prev` in S1).

```
WaitList = { head: u32, tail: u32 }                      // 8 B per list

park(list, h):    O(1), zero allocation, agent consumes no CPU
unpark_one(list): O(1) → exactly ONE agent wakes
```

    per list: 8 B. One per lane (64 lanes → 512 B) plus a global. [M]
    per agent: 0 additional bytes (fields already counted in S1's 72 B)

**`unpark_one`, never `unpark_all`.** This is plan.md's condvar decision
expressed structurally: each token release wakes exactly one agent. Broadcast
wake of 10,000 agents to hand out 8 tokens is the thundering-herd bug, and the
data structure — not the discipline of whoever writes the call site — should be
what forbids it.

**Prevents:** thundering requeue; polling middlemen; allocation on the park path.

## S5 — Lane table (FL2/FL5/FL11) — AIMD controller per provider lane

```
Lane = { rate:           f64   // AIMD estimate of GRANTED req/s — the control variable
       , credit:         f64   // token bucket — a SAFETY CAP, not the controller
       , last_refill_ns: u64
       , cold_until_ns:  u64   // Retry-After parked here; lane is dark until then
       , granted:        u64   // ── telemetry (FL11) ──
       , r429_pool:      u64   //    limit_source = openrouter_shared_capacity
       , r429_self:      u64   //    our own fault — different bug, different fix
       , inflight:       u32
       , inflight_cap:   u32
       , wq_head:        u32   // S4 wait list of agents parked on THIS lane
       , wq_tail:        u32
       , deficit:        u32   // S6 DRR accumulator
       , ok_window:      u32
       , err_window:     u32
       , model_id:       u32
       }                                                 // 88 B [M]

    64 lanes × 88 B = 5,632 B  [M]   ← the entire capacity-management subsystem

on_success(lane):  lane.ok_window++
                   every W successes: lane.rate += ADDITIVE_STEP      // probe up
on_429(lane, hdr): if hdr.limit_source == shared_capacity:
                       lane.rate *= 0.5                               // yield fast
                       lane.r429_pool++
                   else lane.r429_self++
                   lane.cold_until_ns = now + retry_after + jitter(agent.rng)
                   requeue(agent)                                     // NEVER fail it
```

Splitting `r429_pool` from `r429_self` is one `u64` and it is the difference
between "the pool shrank, yield" and "we have a bug, fix it." Today we cannot
tell those apart, which is why plan.md's falsifier needs 24 hours of logging.

**Prevents:** the static-bucket failure mode (over-fill when Hermes is hot →
manufactures its own 429 wall; under-fill when cold → silently wastes capacity).

## S6 — Lane selection (FL4): the round-robin question, properly

Four candidates. Only one survives contact with lanes of *unequal, unknown, and
time-varying* capacity — which is what ours are.

```
1. plain round robin       cursor = (cursor+1) % nlanes
   state: 4 B.  O(1).  Ignores capacity entirely.
   FAILS: a cold lane (Retry-After 12s) gets 1/n of traffic anyway → 429 storm.

2. least-loaded            argmin over lanes of inflight/cap
   state: 0 extra.  O(nlanes).  Fine at n≤64, and it is correct.
   FAILS: herd effect — every dispatcher picks the same "least loaded" lane
          simultaneously between observations.

3. power of two choices    pick 2 at random, take the lesser
   state: 0 extra.  O(1).  Removes the herd effect for one line of code.
   Exponentially better tail than (2) — the classic result.

4. deficit round robin     each lane gets a quantum ∝ its OBSERVED grant rate;
   (DRR, weighted)         serve while deficit > cost, else carry forward
   state: 4 B/lane (already in S5).  O(1) amortised.
   Handles unequal capacity WITHOUT needing to know it in advance — the
   quantum is fed by S5's AIMD estimate.

RECOMMEND: DRR weighted by lane.rate, with power-of-two-choices as the
tie-break among lanes whose deficit is positive.  ~20 lines, 4 B/lane.
```

At one lane (today) all four are identical and this is dead code. At two lanes
it is the difference between using both and hammering one. Build it when lane
#2 exists; design the interface for it now.

## S7 — Timer wheel (FL6) — cooldowns and deadlines

10,000 agents each with a deadline, plus a cooldown per 429. A binary heap is
O(log n) per op with 80 KB of nodes; a hierarchical timing wheel is O(1) with a
4 KB array, and cancellation is O(1) too — which matters, because most timers
here are *cancelled* (the response arrives before the deadline), not fired.

```
Wheel = { slots: u32[4][256]        // 4 levels × 256 slots, u32 list heads
        , now_tick: u64
        }                                                // 4,096 B [E]
  level 0: 1 tick   = 10 ms   → 2.56 s span
  level 1: 256 tick =  2.56 s → 11 min
  level 2:                    → 46 h        (covers any Retry-After ever seen)

timer node: `tw_next` in the agent CB                    // 0 additional bytes
add / cancel / expire: O(1)
```

The jitter must be seeded from `agent.rng`, not a global RNG:

```
cool_until = now + retry_after + uniform(0, retry_after × 0.5, seed=agent.rng)
```

Without per-agent seeding, one shared-pool 429 sets 10,000 identical
`cool_until` values and the fleet wakes as one — ../panel/round2/converge.md item (c)(3),
which was raised and then not specified. It is specified now: it is a `u32` in
S1 and one line here.

**Prevents:** synchronised retry waves; O(n log n) timer churn; the "cancel is
expensive" trap.

## S8 — Fairness / aging (FL7) — stride scheduling, not a priority heap

The failure this prevents is the one that actually breaks first at 10k
(features.md §"What 10k means"): an agent requeued behind 9,999 others waits
hours, and *nothing in the system notices*.

```
per agent:  vtime: u64      // already in S1's 72 B
per lane:   global_vtime: u64

dispatch:   pick the runnable agent with the smallest vtime
            on dispatch: agent.vtime += STRIDE / weight(agent)

    ⇒ an agent that has been served k times has vtime ≈ k × STRIDE
    ⇒ an agent never served keeps the minimum vtime and is served NEXT
    ⇒ starvation is impossible by construction, not by an aging heuristic

structure: a bucket queue over vtime (vtime advances monotonically and slowly,
so a 256-bucket ring works and stays O(1)) — 1 KB [E], or a pairing heap at
80 KB / O(log n) if you want it exact.

metric to export (FL11): max_wait = now − min(enqueued_ms over runnable)
                         if that exceeds T, you are not slow, you are BROKEN
```

**Prevents:** invisible starvation; "it's still running" as an unfalsifiable
status.

## S9 — Connection pool (FL8) — where 90% of the bytes are

```
Conn = { fd: i32, lane: u32, tls: ptr
       , rx: ptr, rx_len: u32, rx_cap: u32
       , tx: ptr, tx_len: u32, tx_cap: u32
       , streams_open: u32, streams_max: u32
       , hpack_ins: u32, hpack_out: u32
       , last_used_ns: u64
       }                                                 // 72 B [M] ← the struct
```

The struct is 72 bytes. The *connection* is not:

    Go crypto/tls conn, live         108.5 KB  [M, 200 conns]
    OpenSSL 3.0 client conn          48.2 KB   [M, flat at 1k and 4k]
      (SSL object + BIO pair + ClientHello written; add ~16 KB read buffer
       on first record ⇒ ~64 KB established [E])
    OpenSSL with SSL_MODE_RELEASE_BUFFERS   drops record buffers while idle —
      the single highest-value flag for a fleet of mostly-idle connections [E]

The arithmetic that decides the whole design:

    10,000 agents × 1 conn each      Go 1,085 MB   OpenSSL 482 MB  [M-derived]
    10,000 agents / 100 shared conns          11 MB          4.8 MB
                                     ───────────────────────────────
                                     ~100x, and it dwarfs every other lever

HTTP/2 gives ~100 concurrent streams per connection by default
(SETTINGS_MAX_CONCURRENT_STREAMS), so 100 conns covers 10,000 agents — *if the
provider permits it*. **MEASURED 2026-08-26 [M]: it does.**

    openssl s_client -alpn h2 -connect openrouter.ai:443   → ALPN protocol: h2
    curl -sv --http2 https://openrouter.ai/api/v1/models   → HTTP/2 200

This was the load-bearing assumption of every in-process design in this project
and it now holds. The 100× lever is available. (Still unread: the server's
actual `SETTINGS_MAX_CONCURRENT_STREAMS` value, which sets conns-per-fleet.)

Note the shape: with muxing, in-flight requests are bounded at ~58 by §1.2
anyway, so you need ~1–2 connections, not 100. The pool exists for failure
isolation and head-of-line-blocking, not for capacity.

## S10 — Verification worker pool (FL9)

```
VerifySlot = { pid: i32, owner: u32, started_ns: u64, out_fd: i32, state: u32 }
                                                          // 24 B [M]
Pool = { slots: VerifySlot[16], sem: counting_semaphore, wait: WaitList }
                                                          // 16×24 = 384 B + 8 B

acquire():  if no slot free → park on S4 wait list
            PRECONDITION (invariant I1): caller has already released lane credit
```

    warm GOCACHE   0.174 core-s/run  [M]   → 10k runs = 1.8 min wall on 16 cores
    cold GOCACHE  14.011 core-s/run  [M]   → 10k runs = 146 min wall
                                                   80x, and it is a config flag

The 384 bytes are irrelevant; the *invariant* is the whole point. An agent that
holds a provider lane while queued behind a compiler converts local CPU time
into wasted rpm — and rpm is the resource we are 120x short of. Transient
compiler RSS (absent from the 63 KB/agent figure, per ../panel/corrections.md item 3) is
bounded by the pool size, which is the second reason the pool exists.

## S11 — Event loop (FL10)

```
Loop = { epfd: i32, events: epoll_event[4096], nthreads: ncores }
        epoll_event = 12 B packed ⇒ 4096 × 12 = 48 KB per thread
        16 threads → 768 KB [E]

one loop per core, SO_REUSEPORT or hand-off by conn hash; agents are not
threads (§2), they are state machines resumed by socket readiness
```

With H2 muxing the fd count is ~100, not 10,000, so epoll is comically
over-provisioned here. `io_uring` buys nothing at 8.33 req/s. Listed for
completeness and to record that it is *not* the interesting part — which is
exactly the inversion versus real C10K.

## S12 — Interning (FL12)

```
Intern = { blob: bytes[], index: hashmap<hash, u32> }

  system prompt   ~1–2 KB, IDENTICAL across all N agents
  tool defs        ~0.5–1 KB, IDENTICAL, sent every request (F-list note)
  cwd paths        ~40 B, one per agent

  stored per-agent today:  ~2 KB × 10,000 = 20 MB [E]
  interned:                ~2 KB + 4 B × 10,000 = 42 KB
```

Cheap, ~22% off S2's 90 MB, and it is also the prerequisite for any future
prefix-cache work (identical prefixes are only detectable if they are
canonically represented).

## S13 — Retry state (F4/FL5)

No structure of its own: `attempt: u8` and `rng: u32` in S1, cooldown in S7,
classification in S5. Recorded here so that the count in §9 is honest and so
that "retry" is not mistaken for a subsystem. It is three fields.

Backoff should be **decorrelated jitter**, not exponential-plus-jitter:

```
sleep = min(CAP, uniform(BASE, sleep_prev × 3))     // seeded per agent
```

## S14 — Checkpoint ring (FL13) — *unowned, and the largest gap in the design*

At 10k residents a task takes ~2 hours (§1.2). Nothing survives a restart today.

```
WAL = { fd, ring: bytes[N], head: u64 }

  per-agent record = AgentCB (72 B) + history delta since last checkpoint
  full fleet snapshot at 10k = 703 KB control + 90 MB history
  incremental (append-only history) = only the delta since last flush

  a state-machine agent (§2) serialises by memcpy; a parked goroutine does not
```

This is the second reason §2's stackless choice matters, and it is the answer
to ../panel/round2/converge.md item (c)(4), which is still assigned to nobody.

## S15 — Replay lane (FL14)

A lane (S5) whose transport reads recorded response bytes from disk instead of
a socket, with scripted fault injection (429 + `limit_source`, mid-stream EOF).
Costs one `u32` tag in `Lane` and a different function pointer. It is the only
piece of the byte-level-wire-map idea that survived the panel, and it is what
makes S5/S7/S8 testable offline, at zero tokens, without touching the shared
pool that our own Hermes fleet is drinking from.

---

# 4. What the scheduler actually looks like, assembled

```
dispatch_tick():                                  # runs at ~100 Hz, costs ~nothing
    now = monotonic()
    wheel.expire(now) → for each expired agent: agent.state = RUNNABLE
                                                runq.push(h)          # S7 → S3
    for lane in lanes:
        if now < lane.cold_until_ns: continue                          # S5
        lane.refill(now)                                               # S5 token bucket
        while lane.credit >= 1 and lane.inflight < lane.inflight_cap:
            h = pick_by_stride(lane.wq)          # S8 fairness, NOT FIFO
            if h is NONE: break
            lane.credit -= 1; lane.inflight += 1
            unpark_one(h)                        # S4 — exactly one agent wakes
            send(h, conn_pool.stream_for(lane))  # S9 — H2 stream, not a new conn

on_response(h, resp):
    lane.on_success()                            # S5 AIMD probes upward
    if resp.tool_calls: h.state = TOOL           # I1: lane credit ALREADY released
    ...

on_429(h, hdr):
    lane.on_429(hdr)                             # S5 halve rate, classify source
    wheel.add(h, now + retry_after + jitter(h.rng))   # S7 per-agent seed
    h.attempt += 1
    # h is NEVER failed here
```

Four structures do all the work: a wheel, a wait list, a lane table, a ring.
Everything else is the agent, which does not know N exists.

---

# 5. Total footprint at scale

Per-agent, in-process, H2-multiplexed:

```
    agent control block (S1)                 72 B    [M]
    history / conversation (S2)           9,000 B    [M]
    run-queue cell (S3)                       8 B    [M]
    wait-list links (S4)                      0 B    (in S1)
    timer node (S7)                           0 B    (in S1)
    stride vtime (S8)                         0 B    (in S1)
    share of a pooled TLS conn (S9)         ~5 B     (48.2 KB / 100 streams) [M-derived]
    interned refs (S12)                       4 B
                                          ───────
                                          ~9,089 B   ≈ 8.9 KB/agent
```

Fleet totals:

```
                        n=60        n=1,000      n=10,000
    S1 arena            4.3 KB      72 KB        703 KB   [M]
    S2 history        540   KB       9 MB         90 MB   [M]
    S3 ring           128   KB     128 KB        128 KB   [M]
    S5 lanes            5.6 KB       5.6 KB        5.6 KB [M]
    S7 wheel            4   KB       4 KB          4 KB   [E]
    S9 TLS ×100 conns   4.8 MB       4.8 MB        4.8 MB [M]
    S10 verify pool     0.4 KB       0.4 KB        0.4 KB [M]
    S11 epoll         768   KB     768 KB        768 KB   [E]
                    ─────────────────────────────────────
    STRUCTURES          6.2 MB      14.8 MB       96 MB
    + runtime baseline  (see footprint.md §3.3: C 1.36 / Rust 3.9 / Go 7.2 MB)
```

Compare against the same fleets built the naive way:

```
    10,000 agents, 1 TLS conn each, Go            1,085 MB   [M-derived]
    10,000 agents, muxed, C structures                96 MB
    10,000 Hermes-style Python lanes             852,000 MB   [M-derived, 179.5 MB/lane]
```

**96 MB.** The 10k memory question is closed, and it was closed before any
language was chosen. Which is the finding: *the language argument was never
about the fleet, and the fleet structures are ~100 lines of definitions.*

---

# 6. What actually breaks first (revised, queue-theoretic)

Superseding the memory-flavoured risk lists in brief.md:

    1. FAIRNESS (S8).  At 10k residents against 58 slots, FIFO gives the tail
       agent a multi-hour wait and no structure notices. Fix: stride + export
       max_wait. This breaks at n≈200, not n=10,000.
    2. SYNCHRONISED WAKE (S7).  One shared-pool 429 → 10k identical cooldowns.
       Fix: per-agent-seeded jitter. Breaks the moment a pool-wide 429 lands.
    3. RESTART (S14).  2-hour tasks, nothing persisted. Breaks on the first
       deploy, and loses everything.
    4. H2 MULTIPLEXING (S9).  RESOLVED [M]: the provider negotiates h2. The
       11 MB figure stands; the 1,085 MB branch is dead. Remaining unknown is
       the SETTINGS_MAX_CONCURRENT_STREAMS value, which sets pool size, not
       whether a pool works.
    5. VERIFY/LANE COUPLING (S10, invariant I1).  Silently converts CPU into
       lost rpm. No error, no log, just less throughput than you paid for.
    6. Memory.  703 KB of control blocks. It is not on this list.

---

# 7. Still unmeasured after this file

- ~~Whether the provider permits H2 multiplexing~~ — **RESOLVED [M]: yes, h2
  negotiated.** Now open: the advertised SETTINGS_MAX_CONCURRENT_STREAMS value
- Real granted rpm while the Hermes fleet is hot — every number in §1.2 scales off it
- In-process footprint at n>2,000 with real compiling tasks (still two dots)
- OpenSSL established-connection cost after a real handshake + first record
  (48.2 KB is pre-first-read [M]; ~64 KB established is [E])
- Timer-wheel and stride figures are [E]: no implementation exists to measure
