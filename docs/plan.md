# Agent fleet v0.2 — plan of record
Date: 2026-08-26. Inputs: measured runs on this box + 2-round adversarial
panel (5 panelists round 1, 4 round 2, all on stealth/ox-alpha, zero cost).
Raw transcripts: ../panel/round1/*.md, ../panel/round2/*.md.
Referee corrections: ../panel/corrections.md.

## Verdict on the question asked

Rewriting in OCaml / Pony / Rust: NO. Unanimous, after steelmanning.

    CPU used, 12-agent run   13.13 core-s over 35.7s wall on 16 cores
    CPU available             571 core-s
    utilization              2.3%   <- what a language rewrite optimizes

The workload is >97% blocked on network. A faster runtime buys microseconds
against a 12-second Retry-After. The one-line MaxRetries fix recovers more
real failures than any rewrite could.

Rewrite trigger (resolved by measurement, not argument): if at n>=5000
in-process with real tasks, harness-attributed idle-token waste (GC pause
overlap, dispatch p99, retry-wave sync) exceeds ~5% of granted tokens
sustained. Below that, stay in Go. Expected: never fires.

Also: if it ever does fire, the target is Rust, not Pony. Pony's HTTP/SSE/JSON
ecosystem is thin enough that you would rebuild what Go gives you today.

## The correction that matters most (red team, and they are right)

A token bucket is a model in which YOU set the rate and the provider honors
it. That is false here. The rate is set by OpenRouter's shared allocator plus
144 co-tenant Hermes lanes, and you observe it ONLY through rejections
(`limit_source: openrouter_shared_capacity`).

A bucket pinned at 500 rpm therefore fails both ways:
  - Hermes hot  -> bucket over-fills -> manufactures the 429 wall it exists to prevent
  - Hermes cold -> bucket under-fills -> silently wastes the throughput it exists to capture

Correct mechanism is a feedback controller, not a configured constant:

    AIMD over observed grant rate
      on success window:  rate += additive_step        # probe upward
      on 429 (pool-source): rate *= 0.5, jittered      # yield fast
      bucket = SAFETY CAP, not the control variable

    agents park on a condvar; each token release wakes exactly ONE agent
    (no polling middleman -> no thundering requeue)
    on 429: parse Retry-After + limit_source, cool THAT lane w/ per-agent-seeded
            jitter, requeue the agent, never fail it
    per-agent deadline + aging so requeued agents cannot starve invisibly

Falsifier: log granted-vs-requested rpm for 24h across Hermes load swings.
If granted rate varies <20% around a stable value, a static bucket is fine and
the red team is wrong. If it swings 2x+ intraday, static bucket is structurally
mismatched. The n=60 429s at a mere 60 agents predict the latter.

## Build order (ROI-ranked, ~1 engineer-week for 1-5)

1. MaxRetries=8 in cmd/pi (session.go:67 default is 0; ai/retry_loop.go is
   dead code in the CLI).            <1h.  Test: n=60 under saturation >=59/60,
   plus a recovery-time distribution, which does not exist today.
2. AIMD scheduler + condvar wake + jittered per-lane cooldown + aging. 1-2d.
   Test: n=1000 vs a throttled mock at 50 rpm for 30min. Zero livelocks,
   dispatch tracks granted rate within +/-10%, no burst >2x steady state.
3. Record RESPONSE bytes next to difftest's request bodies; scripted fault
   injection (429, mid-stream EOF).  2-3d.  Test: replay the exact
   "Stream ended without finish_reason" failure offline, zero network.
   This is the ONLY slice of the byte-level-map idea worth building.
4. Verification worker pool for `go test`, capped at 16, on a persistent
   shared GOCACHE. 1d. Warm 0.174 core-s/run vs cold 14.011 = 80x lever.
   Agents must NOT hold a provider lane while queued for a test slot.
5. Lane telemetry: granted rpm, 429 count split by limit_source, observed
   Retry-After values. 0.5d. Feeds #2's controller.
6. Honest scale curve: in-process n=200/500/2000 with REAL coding tasks
   (the n=2000 run's agents never compiled anything). 1d. Decides whether
   anything past week one gets built.

## Cut

- Language rewrite (see above).
- Process-per-agent: 130x the memory for isolation you already have at the
  exec.Command boundary. Goroutines + sandboxed subprocess-per-test.
- General byte-level protocol map, provider multiplexing, cross-agent dedup:
  zero protocol-attributed failures, one provider. Revisit at lane #2.
- Any goal phrased as "N concurrent agents."

## The goal, restated

Not "10k concurrent agents." At 500 rpm shared, 10k residents each progress
once per 20 minutes -- an 81 MB waiting room. The KPI is:

    verified passes per hour per shared-pool-token

and resident N is a DERIVED quantity (~ rpm x requests/task x task duration
+ headroom), landing in the hundreds to low thousands. Celebrate when
in-flight sits at ~50 and everything else waits for free.

Note the co-tenancy ethics: aggressive client-side retry on a saturated shared
pool converts your retries into your own Hermes fleet's 429s. AIMD is not just
better engineering here, it is the only self-consistent policy when you are
both tenants.

## Settled, do not relitigate

fd limits (ulimit is 1,048,576, not 1024 -- struck from every risk list);
compile storm (config decision, not architecture); memory (non-issue at every
N considered).

## Genuinely unmeasured — nobody may assert here

- in-process memory at n>2000 with real coding tasks
- actual granted rpm while Hermes is hot
- recovery-time distribution under retries=8
- whether ox-alpha can resume a truncated stream or whether every truncation
  re-bills the full context (decides if the reconciler is cheap or expensive)
- harness restart / checkpointing: the 10k-resident claim assumes an
  immortal process, and nothing persists agent state today
- whether the scoring suite distinguishes good solutions from lucky ones
  (57/60 measures reliability, not discrimination)
