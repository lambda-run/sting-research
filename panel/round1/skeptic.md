## Premise problems first

- **"8.1–8.8 MB PSS per agent, flat with N" is not supported by two points.** n=12 and n=60 is a line through two dots; "flat with N" needs at least one more point (n=200, n=500). Go's GC and per-agent goroutine stacks can go superlinear once heap pressure kicks in.
- **The 63 KB marginal figure is not comparable to the 8 MB figure.** The 2000-agent in-process run never ran `go test` per agent (136M RSS / 2000 ≈ 68 KB — you're measuring an *idle resident* goroutine, not a *working* agent that compiles). The honest statement: in-process agents are cheap only if they don't each spawn compiler processes. If they do, the real cost is the `go test` process tree (~2.09 core-s per warm run × 10k = ~5.8 core-hours) plus hundreds of MB of transient compile memory each. That's your unmeasured elephant.
- **"Failures were free to recover" is asserted, not measured.** You have evidence backoff *runs* (plateau at ~731), not that it recovers within any latency budget. A retry loop with retries=8 and no cap on total delay means an agent can sit for minutes; you report no recovery-time distribution.
- **The 500 req/min ceiling is stated as a constraint but never measured under contention.** The 429s at n=60 came from *your own* 60 requests against a pool shared with 144 Hermes lanes. You have zero data on how many rpm this fleet actually gets when Hermes is busy. Your scheduler's `Retry-After` handling assumes OpenRouter sends it reliably.

## Q1: Would Rust/OCaml/Pony help?

**No, and the steelman still loses.** The strongest yes-case: (a) per-agent footprint drops from 63 KB to maybe 5–10 KB → 10k agents in tens of MB instead of 630 MB; (b) no GC pauses under 10k live goroutines; (c) a single static binary with better tail latency than Go's scheduler under load. But every term is dominated: 630 MB resident is 2% of the box, GC pauses are irrelevant when the bottleneck is 500 rpm of network I/O (agents spend >99% of wall time blocked on HTTP), and 2.3% CPU means the runtime isn't even warming up. The only defensible rewrite trigger would be if the byte-level protocol map (Q3) demands zero-copy parsing at high multiplexing rates — and even then, a Go rewrite using `io.Reader` streaming gets you there. Rewrite effort buys nothing measurable here.

## Q2: Process-per-agent vs goroutines

The crossover isn't memory, it's **`go test`**. A resident waiting agent: 63 KB vs 8 MB → crossover at trivially small N, goroutines win by 100×. A working agent spawning a compiler: both architectures pay the same subprocess cost, so the delta collapses to the harness overhead alone. The real question you didn't ask: **should scoring run in the agent process at all?** Batch `go test` runs through a worker pool sized to CPU (16 cores), decoupled from agent concurrency. Then goroutines win everywhere and the isolation argument matters only for adversarial/untrusted task code — which a median-sort task is not. Crash isolation is worth paying 8 MB/agent for only when agents execute untrusted code *in their own process*; currently the risky code already runs in a subprocess (`go test`), so you already have the isolation you need.

## Q3: Byte-level wire map

Hand-waving alert: the brief lists four possible unlocks as questions ("caching? dedup? replay?") without committing to one or showing demand. Attack:

- **Caching/dedup:** only valid if requests are actually duplicated. For distinct agents implementing Median() independently, prompts diverge after turn 1 — dedup applies to system prompt + prefix only, which is provider-side caching's job (and OpenRouter may or may not pass through Anthropic/OpenAI prefix caching). Measure your actual prefix-overlap ratio before building anything.
- **Replay:** `difftest/` already captures exact bodies. A byte-level *map* adds value over captured *bodies* only if you need to synthesize new valid requests (multiplexing across providers with different wire formats) — but then the map is per-provider and you've signed up to maintaining protocol diffs against vendors who change them.
- The one real unlock nobody mentioned: **deterministic fault injection**. A byte-level model lets you replay exact 429/timeout/truncated-stream sequences against the scheduler to test the retry logic you currently ship untested (the MaxRetries=0 bug was found by reading code, not by a failing test — that's the tell).

Verdict: build the fault-injection replay harness; skip the general map until a provider-multiplexing requirement is concrete.

## Q4: Is "10k concurrent agents" the right goal?

Almost certainly not — it's a vanity metric. Arithmetic: at 500 rpm shared, 10k agents each needing ~3 turns = 30k requests = **60+ minutes minimum**, assuming zero 429 losses and zero share for the 144 Hermes lanes. So "10k concurrent" delivers *lower throughput per agent* than 50 concurrent agents finishing in 2 minutes. If the goal is tasks/hour, the right number of resident agents is roughly `rpm × avg_requests_per_task × target_latency_minutes⁻¹` — likely low hundreds, not 10k. If the goal is coverage/diversity (many independent attempts at hard tasks), then resident-cheap/in-flight-metered is right, but the KPI should be **successful completions per hour per shared-pool**, and you've never measured it. State the goal or the scheduler design is unfalsifiable.

## Q5: What breaks first at 10k (unmeasured)

In order:

1. **File descriptors.** 10k in-flight HTTPS connections + `go test` subprocesses (each with pipes/stdin/stdout/stderr = 3+ fds each). Default ulimit 1024. Not mentioned anywhere in the brief.
2. **Ephemeral ports / conntrack** under 10k concurrent TLS sessions, if they truly overlap.
3. **Compile storm.** As computed above: even warm, 10k `go test` invocations ≈ 5.8 core-hours serialized onto 16 cores ≈ 22 min of pure CPU just compiling — which silently becomes your second bottleneck after the rate limit, and interacts badly with it (agents hold lanes while queued behind compilation).
4. **Disk:** 10k module caches / GOPATHs. Shared GOMODCACHE helps; concurrent `go build` cache writes contend on file locks. Unmeasured.
5. **Scheduler fairness/starvation:** least-loaded lane selection + requeue-on-429 has no per-agent deadline. With a saturated pool, some agents will be requeued indefinitely. The brief's own data shows 429s occur at n=60; at n=10k they're the steady state, not the exception, and "do NOT fail it" becomes "fail it never."
6. **Go runtime:** 10k goroutines each with an open HTTP body, timers, and backoff state — fine at 63 KB nominal, but you've never run more than 2000 idle ones. Measure n=10k in-process before believing the linear extrapolation.

**Bottom line:** the memory analysis is credible-ish but under-sampled; the CPU analysis ignores the compile cost entirely; the constraint section correctly identifies the rate limit but the proposed scheduler is untested against sustained saturation, which is precisely the regime 10k agents guarantees. Fix MaxRetries, add a per-agent deadline, measure fd/port/GOPATH limits at n≥1000, and restate the goal as completions/hour before writing v0.2.
