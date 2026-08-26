## Q1: The OCaml/Pony rewrite — steelman, then honesty

**Steelman (strongest case):**

1. **The scheduler is where correctness lives, and Go's concurrency makes it easy to get wrong.** Your whole architecture reduces to: one token-bucket admission controller + per-lane rate state + a requeue path that must never lose or double-dispatch an agent. At 10k agents with 429-driven requeues, you need *structured* concurrency: cancellation trees, backpressure, no leaked goroutines. Pony's actors give you this by construction — no data races possible, no `select` over 10k channels. OCaml's Eio/effect handlers give you structured concurrency with 1000× cheaper tasks than goroutines (OCaml fibers are ~200 bytes vs Go's ~2–8 KB stacks). At 10k resident agents, in-process, that's real: **Go ~20–80 MB of stacks alone; OCaml ~2 MB.** Your own number proves the regime you're heading into: 63 KB/agent at n=2000 is fine; at n=10k with deeper per-agent state (conversation history buffers!) it's not obviously flat anymore.

2. **Tail latency under contention.** Go's GC pauses are sub-ms these days, but at 10k live heap objects streaming SSE chunks through JSON decoders, you'll get allocation storms. OCaml's multicore minor-heap design and Pony's per-actor GC (no global pause, ever) keep p99 dispatch latency flat as N grows. If your scheduler loop stalls behind a GC cycle while lanes have capacity, you're burning metered rpm for nothing — and rpm is your actual scarce resource.

3. **Single static binary, smaller than 15 MB, no runtime surprise** — marginal.

4. **The retry bug class disappears structurally.** "MaxRetries defaults to 0 and nobody sets it" is exactly the bug a typed config record (OCaml) or capability-based construction (Pony) makes unrepresentable. That defect cost you 2/60 agents on free capacity; at paid capacity it costs money per failure.

**Honesty:** CPU utilization is 2.3% and the workload is network-bound. A rewrite will NOT make agents finish faster — the wall time is set by ox-alpha's shared queue and the 500 rpm ceiling. The realistic wins are: (a) memory density at 10k in-process (~10× fewer bytes/agent), (b) elimination of an entire bug class in the scheduler/retry layer, (c) tail latency stability at high N. If you cap at ~1k resident agents, **the rewrite buys almost nothing measurable.** Say that out loud before writing any code.

Also: Rust belongs in this list more than Pony does. Pony's ecosystem for HTTP/SSE/JSON is genuinely thin; you'll spend weeks rebuilding what Go gives you today. OCaml with eio + httpaf/ocaml-tls is viable but also thin. If you rewrite, Rust (tokio, ~1–2 KB/task, mature HTTP stack) dominates both on ecosystem and matches Pony's memory story within noise.

## Q2: Process-per-agent vs in-process

- 8.1–8.8 MB PSS/agent process vs 63 KB goroutine = **~130× density gap.** 27 GB / 8.5 MB ≈ **3,000 processes max**, hard ceiling, regardless of what the language is.
- Crossover logic: you need process isolation only when agents execute *untrusted code* (`go test` on agent-written code — they already do!). But note the harness doesn't isolate that today either way; the compile step is the dangerous part, not the agent runtime.
- Right answer is neither pole: **in-process residents + a process sandbox only around `go test` execution**, which you can bound to N-way parallelism matching your CPU budget instead of letting it scale with agent count. Crash isolation for the agent loop itself is worth very little — an agent crash should be a requeue, not a containment event.
- If you insist on full process-per-agent: crossover is never, on this box. 10k × 8 MB = 80 GB. You'd need the rewrite just to shrink the binary's baseline RSS, and even a heroic OCaml runtime won't take a Go toolchain process below a few MB.

## Q3: Byte-level wire protocol map

The premise deserves scrutiny: a byte-level map of *what*? OpenRouter's wire format is fixed by them; you don't control it. What a canonical byte-level capture actually unlocks:

- **Dedup/cache**: only if prompts repeat. Agent coding tasks with distinct seeds mostly won't. Measured value here: near zero unless you're doing eval sweeps with shared prefixes.
- **Replay/regression**: yes, real value — `difftest/` bodies become golden tests for a new transport implementation. This is the thing that de-risks Q1's rewrite. If you build anything, build this.
- **Multiplexing across providers**: the win isn't byte-level parsing, it's normalizing to an internal IR so lane selection can treat key A/model X/model Y uniformly. You need semantic mapping, not byte mapping.
- **Prefix caching at provider**: if ox-alpha's backend supports prompt-prefix KV caching, keeping conversation prefixes byte-identical across retries saves real tokens/money. That's the one concrete economic unlock, and it requires byte-stability of serialized history.

Verdict: build it as *replay fixtures + serialization-stable history*, skip it as a general architecture investment.

## Q4: Is "10k concurrent agents" the right goal?

Almost certainly not — it's a vanity metric given your constraint math. 500 rpm shared means 10k agents each get one request per 20 minutes. Median-coding tasks took tens of seconds of model time; even generously, 10k agents complete in **days**. What you presumably actually want:

- **Throughput**: completed verified tasks/hour → capped by rpm, not by N. Optimal resident N is roughly `rpm × avg_requests_per_task × task_duration`. With 500 rpm and ~10 req/task at ~30s each: sustained in-flight ~250, resident pool maybe 2–5k for pipeline filling. Not 10k.
- **Coverage/diversity** (many independent attempts): argues for large *resident* N at low issue rate — fine, that's cheap in-process.
- **Cost**: 429s are pure waste; admission control (your diagram) is worth more than any language decision.

Reframe the goal as "maximize verified-passes per minute under 500 rpm," then N falls out of the math instead of being picked first.

## Q5: What breaks first at 10k, unmeasured

In order:

1. **File descriptors.** Each in-flight HTTPS connection = 1+ fd; 10k agents with keep-alive sockets, plus pipes if any subprocesses. Default ulimit 1024. First crash, guaranteed, before memory ever matters.
2. **Conversation-history memory.** Your 63 KB/agent was measured on short tasks. Coding agents accumulate multi-turn context — 50–200 KB/agent of history at depth is plausible → 0.5–2 GB at 10k. Measure it before trusting "flat with N."
3. **Scheduler fairness/starvation.** With requeue-on-429, unlucky agents can starve indefinitely while greedy ones lap them. Nothing in the design has aging. This is a correctness bug at scale, invisible at n=60.
4. **`go test` compile contention.** 12 warm runs cost 2.09 core-s. 10k agents completing in a burst = compile storm; cold-cache GOMODCACHE fetches will also hammer the disk/network. Throttle verification independently of dispatch.
5. **OpenRouter account-level behavior beyond rpm**: concurrent-connection caps, burst penalties, per-key degradation under sustained saturation. Your Retry-After handling assumes well-behaved semantics; shared free capacity may just drop streams ("Stream ended without finish_reason") — that failure mode needs mid-stream resume/idempotency, which no amount of backoff fixes.
6. **Observability**: at 10k, log-per-agent becomes its own I/O bottleneck.

**Bottom line:** fix MaxRetries today (one line, recovers 2/60 failures), build the token-bucket admission scheduler in Go first — it's the actual product. Revisit OCaml/Rust only when measured resident-N exceeds ~2k in-process or GC tail latency demonstrably costs you lane capacity.
