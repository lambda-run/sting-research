# Agent fleet: design brief v0.1 (for adversarial review)

## Measured ground truth (this box, real runs, not estimates)

Harness: sky-valley/pi, pure-Go port of pi.dev. 15 MB static binary.

Historical design brief: the maintained comparison now uses the original upstream
Pi CLI as its reference, not this Go port. See the [current rankings](../report.html#rankings)
and [pinned baseline](../../bench/baselines/pi/README.md).
Model: openrouter/stealth/ox-alpha (free, shared capacity).
Task: implement Median() in Go so a provided test suite passes. Scored by
actually running `go test`, not by trusting agent self-reports.

    12 agents   12/12 pass   35.7s wall   peak 225.8M RSS / 105.0M PSS
    60 agents   57/60 pass   ~48s wall    peak 1125M RSS / 484.6M PSS
                             -> 8.1-8.8 MB PSS per agent, flat with N

    In-process (goroutine per agent, same binary):
    2000 agents  peak 136M RSS  -> 63 KB marginal per agent

CPU during the 12-agent run: 13.13 core-seconds over 35.7s wall on a 16-core
box = 571 core-seconds available = 2.3% utilization. And a large slice of
that 13.13s was the Go compiler running `go test`, not the harness: 12 warm
`go test` runs alone cost 2.09 core-seconds.

Failures at n=60: 2x HTTP 429 (`limit_source: openrouter_shared_capacity`),
1x "Stream ended without finish_reason".

## The constraint

Not memory. Not CPU. Not language.

    10,000 agents resident        ~81 MB      (box has 27 GB available)
    10,000 agents in flight       500 req/min ceiling on the shared pool
                                  = 20 min to issue ONE request each

There are already 144 Hermes lanes on this box drinking from the same pool.
Adding agents to a saturated pool converts throughput into 429s.

## Known defect in pi-go

`coding/session.go:67` defaults MaxRetries to 0, and `cmd/pi` never sets it.
`ai/retry_loop.go` contains a complete 429-classifying exponential backoff
that is therefore dead code in the CLI. The 2 failures at n=60 were free to
recover. Evidence backoff works: in a 2000-agent in-process run with
retries=8, failures plateaued (~731) while successes kept climbing.

## Proposed architecture

    N agents (cheap, resident)          provider lanes (scarce, metered)
    ┌──────────────────────┐            ┌──────────────────────────┐
    │ agent 1 ─┐           │            │ key A / ox-alpha  500rpm │
    │ agent 2 ─┼─→ [ token bucket ] ──→ │ key B / model X   Nrpm   │
    │   ...    │   admission ctl        │ key C / model Y   Mrpm   │
    │ agent N ─┘                        └──────────────────────────┘
    └──────────────────────┘
      81 MB @ 10k                         the actual ceiling

    scheduler:
      loop:
        lane = pick_lane_with_capacity()      # least-loaded, respects per-lane rpm
        if lane is None: sleep(backoff); continue
        agent = queue.pop()
        dispatch(agent, lane)
      on 429:  mark lane cold for Retry-After; requeue agent; do NOT fail it
      on 5xx:  exponential backoff, cap 30s, up to MaxRetries

Decouples RESIDENT agents (free) from IN-FLIGHT requests (metered).

## The questions actually up for debate

1. Would rewriting the harness in OCaml/Pony/Rust improve anything that
   matters, given 2.3% CPU utilization and a network-bound workload?
   Steelman the yes case as hard as possible.
2. Process-per-agent (8 MB, crash isolation, real cwd) vs in-process
   goroutines (63 KB, shared fate)? Where is the crossover?
3. Is a byte-level map of the wire protocol worth building? pi-go's
   `difftest/` already captures exact HTTP request bodies. What does the map
   unlock that the existing harness does not -- caching? dedup? replay?
   multiplexing across providers?
4. Is "10k concurrent agents" even the right goal, or is it a proxy for
   something else (throughput? cost? latency? coverage?)
5. What breaks first at 10k that we have NOT measured?
