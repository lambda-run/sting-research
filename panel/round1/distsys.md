# Adversarial review

**Premise check first:** your architecture is right about the bottleneck but the scheduler loop as written is wrong. `pick_lane_with_capacity() → queue.pop()` inverts causality at 10k. The correct shape is: agents park on a condition variable; a token-bucket release wakes exactly one agent per token. Your loop adds a middleman that can only add latency and bugs (thundering requeue on shared-pool cold-marking). Also: "500 rpm ceiling" is *observed*, not contractual — shared free capacity will silently shrink below it under load from the other 144 Hermes lanes. Design for the pool being adversarial, not metered.

## 1. OCaml/Pony/Rust — steelman then verdict

Steelman: the one real argument isn't CPU (2.3% used) or memory, it's **tail control under failure storms**. At 10k agents × retries, a provider brownout creates a synchronized retry wave. A GC-free runtime (Pony/Rust) gives you deterministic pause behavior for the admission path, and Pony's actors give you backpressure-by-construction instead of hand-rolled buckets. Also: single static binary with no Go runtime scheduler contention at 10k goroutines blocked on timers — Go's timer wheel degrades around ~1M pending timers, you're fine there, but 10k agents × per-agent state machines × retry timers is where runtime overhead starts to show up as jitter.

Verdict: **no.** You measured the workload: network-bound, 20 min to issue one request each. A rewrite buys microseconds against a 12-second Retry-After. Every hour on the rewrite is an hour not spent fixing `MaxRetries=0` (a one-line fix that recovers your actual n=60 failures). The steelman loses to arithmetic.

## 2. Process-per-agent vs goroutines

Crossover math: process = ~8 MB PSS → 27 GB box caps at **~3,000 processes** before swap, before you count fd limits (~1M default ulimit, fine) and scheduler/fork pressure. Goroutines = 63 KB marginal → 10k costs nothing. So the crossover for *capacity* is ~3k agents.

But capacity isn't the axis. The real tradeoffs:
- **Crash isolation**: matters if agents run untrusted/generated code or leak fds. Your agents call an API and run `go test` — the test subprocess is already isolated regardless.
- **Real cwd**: solvable in-process by giving each agent a scratch dir and passing cwd to `exec.Command`. You don't need OS processes for this.
- **Shared fate**: in-process, one panicking agent can take down the fleet — recover per-goroutine, and make `go test` timeout-kill its child.

Verdict: goroutines + sandboxed subprocess-per-test-execution. Processes are paying 130× memory for isolation you don't need above the exec boundary.

## 3. Byte-level wire map

Be honest about what difftest gives you: exact request bodies = a **content-addressed request identity**. That unlocks:

- **Dedup**: at 10k agents running similar tasks, near-duplicate prompts are guaranteed. Exact-byte hashing catches only identical requests — worth having, cheap, but low hit rate. The interesting version is prefix-cached prompt reuse across providers (Anthropic/OpenAI prompt caching keyed off stable prefixes), which requires knowing exactly what bytes go on the wire per provider.
- **Replay/regression**: pin a failing interaction, replay against harness changes without spending tokens. This is the highest-value use — your failure modes (429, truncated stream) are reproducible offline.
- **Multiplexing**: a wire-level map lets you route semantically-equivalent requests to whichever lane has tokens. But note dedup across agents changes semantics (agents must be independent runs); only safe for identical-prefix system prompts.

Not worth building as a "map" project. Worth building as: capture → hash → replay fixture library. Two days of work.

## 4. Is 10k concurrent the right goal?

No — it's conflating three things:

- **Resident agents** (81 MB): trivially achievable today, meaningless as a metric.
- **Throughput**: bounded at ≤8.3 req/s by the shared pool no matter what you build. Your measured utilization says you're using 2.3% of the machine to deliver <0.5% of possible request rate. Throughput work belongs in lane acquisition (multiple keys/models), not concurrency.
- **Coverage/completions per hour**: the number that matters. At 500 rpm and ~35s median task wall time, theoretical completion rate is pool-bound: ~300 tasks/min if requests were one-shot. Your 57/60 pass rate says quality, not quantity, is the constraint.

Reframe the goal: **maximize successful completions per pool-token**, i.e., minimize wasted requests (retries, failures, redundant work). 10k resident is just the standing army; celebrate when in-flight stays at ~50 and everything else waits free.

## 5. What breaks first at 10k (unmeasured)

Ordered by when it bites:

1. **Retry storm coupling.** One shared-pool brownout → all lanes mark cold → thousands of agents requeue simultaneously → synchronized wake → 429 wall. Measured seed already exists (your two 429s). Fix: per-lane jittered backoff, and cap global retry concurrency.
2. **fd/proc exhaustion from `go test`.** 10k concurrent test runs = 10k compiler invocations. Even at 0.17 core-s each, serialized through 16 cores that's ~2 min of pure compile per full sweep — and GOCACHE contention plus /tmp churn becomes real. You'll need a build cache strategy or a compile-server long before 10k.
3. **Hermes co-tenancy.** Your 500 rpm was measured alongside 144 lanes. If Hermes scales up, your ceiling drops below your floor and every agent starves uniformly. Need pool telemetry that distinguishes "my fault" 429s from "pool shrank" 429s (`limit_source` field helps — instrument it).
4. **Stream-truncation class errors scale linearly with N.** 1/60 failed with "no finish_reason." At 10k that's ~170/hour of ambiguous states needing reconciliation logic you haven't written (did the agent finish? do we resume or rerun?).
5. **State persistence.** Nothing in the design says where 10k agents' transcripts live. In-memory at 10k × growing context = the 63 KB marginal cost is pre-first-turn; post-context it's MBs each. This is the thing that actually kills the 10k-resident claim.

**Priority list:** fix `MaxRetries=0` (one line), replace scheduler loop with bucket-wakes-agent, add per-lane jittered cooldown + Retry-After parsing, write the stream-truncation reconciler. Everything else is decoration.
