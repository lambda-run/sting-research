## Premise check

The brief's own numbers argue against the headline goal, so let me say it plainly: **"10k concurrent agents" is not a goal, it's a vanity metric.** Your ceiling is 500 req/min on one shared pool. At one request per agent-turn, 10k agents in flight means each agent makes progress once every 20 minutes. You'd have built an 81 MB waiting room. Nobody is buying "agents resident"; they're buying *completed tasks per dollar per hour*.

## Q4: What is actually being bought?

Decompose "10k agents" into the four things it might proxy for:

- **Throughput (tasks/hr):** Bounded by lane RPM, not agent count. 500 req/min = ~30k requests/hour regardless of whether you have 60 or 10,000 resident agents. The scheduler in your proposal changes *who waits*, not *how much work completes*. Correct architecture? Yes — resident/queued vs. metered/in-flight is the right decoupling, and the retry-loop defect fix (`session.go:67`) is the single highest-ROI change in the whole brief. But it buys **reliability at fixed throughput**, not more throughput.
- **Coverage/breadth:** If the real goal is "run this task across many models/keys/prompts," that's a fan-out problem sized by lanes × variants — dozens to hundreds, not 10k.
- **Latency:** More resident agents make latency *worse* (queueing). If someone says "10k agents" and means "fast," they're confused.
- **Cost:** Free model + shared pool means marginal cost is 429s imposed on the 144 Hermes lanes. Scaling N up actively taxes other tenants. That's the real reason not to do it.

**The honest reframe:** the right target is *"keep every available lane saturated with useful work, with zero wasted requests"* — i.e., utilization of the 500 rpm budget approaching 100% with retry-on-429 absorbing jitter. Whether that requires 100 or 5,000 resident agents depends on per-task turn count and duration; pick N empirically as `rpm × mean_task_duration`, plus headroom. My guess from your data: hundreds, low thousands max.

## Q1: Language rewrite?

Steelman for yes: (a) goroutine-per-agent at 63 KB marginal means GC pause scales with heap; Pony/Rust give per-actor isolation with no GC pauses — matters if p99 latency per turn is contractual; (b) Rust's ownership makes the admission-control token bucket provably race-free; (c) a static binary with no runtime scheduler avoids Go's netpoller contention at very high connection counts.

Verdict: irrelevant here. 2.3% CPU on 16 cores, network-bound, 571 idle core-seconds. A rewrite costs engineer-months to fix problems you don't have. The measured bottleneck is HTTP 429s; no language fixes those.

## Q2: Process-per-agent vs goroutines

Crossover math: process = ~8 MB PSS → 27 GB / 8 MB ≈ **~3,400 processes max**, and fork/exec + warm `go test` (~0.17 core-s/run) will saturate CPU long before that. Goroutines: 63 KB → 10k = 630 MB, trivial. But isolation isn't symmetric: at n=60 you already saw shared-fate failure (stream drops, 429s) — the failure mode is upstream, not agent crashes. Use goroutines + supervisor/restart-per-agent; go process-isolated only if agents execute untrusted code beyond `go test` sandboxed already.

## Q3: Byte-level wire map?

The captured bodies unlock exactly three things worth having:
1. **Deterministic replay/regression** — you mostly have this via difftest/.
2. **Dedup/cache** — only if tasks repeat prompts; Median()-style benchmark tasks likely have high prefix overlap → prompt caching cuts effective RPM pressure. This is real but provider-side caching usually suffices.
3. **Multiplexing across providers** — requires normalized protocol map, genuinely valuable when you add keys B and C.

But none of these increase the 500 rpm ceiling on key A. Build the normalization layer when the second lane arrives; don't build it speculatively.

## Q5: What breaks first at scale that you haven't measured?

Ordered:
1. **Scheduler correctness under sustained 429 storms** — unmeasured. Requeue loops can live-lock (agent dispatched, 429, requeue, forever) and burn your rpm budget on doomed retries. Need Retry-After honored globally per lane, not per agent.
2. **Filesystem contention** — 10k agents doing `go test` in parallel share GOCACHE/build locks; wall-time per task will balloon. Never measured above 60 external agents.
3. **Openrouter shared-capacity fairness** — 144 Hermes lanes + yours = your 500 rpm assumption is optimistic and time-varying; the scheduler needs to observe actual granted rate, not assume nominal.
4. **Memory**: fine (81 MB–1 GB), genuinely a non-issue.
5. **Observability**: at 10k agents, "which of my agents are stuck?" is unanswered — you'll find out the first time 731 plateau like the in-process run.

**Bottom line:** fix `MaxRetries=0` today; build the token-bucket scheduler sized to observed lane capacity, not to 10k; treat agent count as an emergent output, not an input.
