# Build list v0.1 → v0.2 (strictly ordered by ROI)

## 1. Set `MaxRetries = 8` in `cmd/pi` (or fix the default at `session.go:67`)
- **Why:** `ai/retry_loop.go` already contains a working 429-classifying backoff that is dead code in the CLI. The n=60 run's only capacity-class failures (2× HTTP 429) were recoverable for free. One line recovers ~3% of runs at zero cost.
- **Effort:** <1 hour including the commit.
- **Falsifiable test:** rerun n=60 under artificial pool saturation (or fault injection per item 3); assert pass rate ≥ 59/60 and that no agent fails with an unhandled 429. Also record recovery-time distribution — skeptic is right that "retries work" is currently asserted, not measured.

## 2. Replace scheduler loop with token-bucket-wakes-agent; per-lane cooldown
- **Why:** your loop as written (`pick_lane → queue.pop`) adds a middleman and a synchronized requeue path. At n=60 you already saw 2×429 from one shared-pool cold-marking; at 10k that becomes a thundering requeue wave — the one failure mode guaranteed to scale linearly with N. Also: 500 rpm was *observed* alongside hot Hermes lanes, not contractual; design for adversarial.
- **What:** agents park on a condition variable; each bucket release wakes exactly one. On 429: parse `Retry-After` + `limit_source`, mark only that lane cold with **jittered** cooldown, requeue the agent (never fail it). Add per-agent deadline/aging so requeued agents can't starve invisibly.
- **Effort:** 1–2 days.
- **Falsifiable test:** sustained-saturation soak — run n=1000 against a *deliberately throttled mock provider* (see item 3) at 50 rpm for 30 min. Pass criteria: zero livelocked agents, granted-rpm within ±10% of mock's advertised rate, retry-wave amplitude bounded (no synchronized burst > 2× steady-state dispatch).

## 3. Record response bytes + deterministic fault-injection replay
- **Why:** the MaxRetries=0 bug was found by reading code, not by a test — that's the tell that your retry/scheduler logic ships untested. difftest captures requests only; you need recorded responses plus scripted 429/truncated-stream sequences to regression-test items 1–2 offline, without spending tokens or touching the shared pool.
- **Scope:** capture responses next to difftest bodies; add a mock lane that replays captured bytes and injects faults (`limit_source: openrouter_shared_capacity`, mid-stream EOF). This is the narrow slice of the byte-map question worth building. Skip: general protocol map, provider multiplexing, prefix-cache normalizer — none have demonstrated demand (0 protocol-attributed failures; single provider).
- **Effort:** 2–3 days.
- **Falsifiable test:** replay the exact truncated-stream failure ("Stream ended without finish_reason") and the 429 sequence through the scheduler; assert the reconciler classifies, resumes-or-reruns correctly, and the fixture suite runs green with zero network access.

## 4. Decouple verification: worker pool for `go test`, sized to CPU
- **Why:** warm cache is 0.174 core-s/run (non-issue: 10k = 1.8 min wall), but **cold cache is 14.0 core-s/run = 146 min wall on 16 cores** — GOCACHE warmth is an 80× lever, and it's a config decision. Additionally, transient compiler memory is absent from the 63 KB/agent figure; verification cost must be budgeted separately. Agents holding metered lanes while queued behind compilation wastes rpm either way.
- **What:** shared persistent GOCACHE/GOMODCACHE on the box (warm forever); a fixed-size exec pool (≤16 concurrent) so compile load never scales with N. Never let an agent hold a provider lane while waiting on its test slot.
- **Effort:** 1 day.
- **Falsifiable test:** n=500 in-process run after wiping GOCACHE: total verify CPU ≤ budgeted, no agent blocked >T_test on the pool, RSS peak stays within `agent-loop cost + 16 × compiler footprint`.

## 5. Instrument lane telemetry: actual granted rpm vs nominal, split by `limit_source`
- **Why:** all capacity math rests on an unmeasured number — real granted rpm when the 144 Hermes lanes are hot. If Hermes scales, your ceiling drops below your floor and every agent starves uniformly; you cannot distinguish this today.
- **Effort:** half day (log + dashboard of granted/min, 429 count by `limit_source`, Retry-After values observed).
- **Falsifiable test:** during a Hermes-heavy window, the dashboard shows measured grant rate; scheduler's effective dispatch rate tracks it within jitter rather than assuming 500.

## 6. Scale probe before believing any extrapolation: in-process n=200 / 500 / 2000 with **real coding tasks**
- **Why:** "flat with N" rests on two points (n=12, n=60) plus an idle-goroutine run (n=2000) whose agents never spawned `go test`. Measure the honest curve — agent-loop cost + verification cost separately — before anyone says "10k resident" again.
- **Effort:** 1 day (it's just running the harness you have).
- **Falsifiable test:** plot marginal MB/agent across three points with real tasks; if superlinear above ~500, cap resident N there and update the brief. Expected outcome per current data: resident N settles at hundreds-to-low-thousands = `rpm × mean task duration`, which is the correct derived number anyway.

---

**Cut entirely:** OCaml/Pony/Rust rewrite (2.3% CPU on 16 cores, network-bound — the steelman loses to arithmetic; revisit only if item 6 shows GC/runtime overhead costing lane capacity, which it won't below ~2k agents); process-per-agent (130× memory for isolation you already get at the `exec.Command` boundary); general byte-level wire map (no second provider, zero protocol failures); any target phrased as "N concurrent agents" — the KPI is **verified passes per hour per shared-pool-token**, and N falls out of item 6's measurement.

Items 1–5 are roughly one engineer-week. Item 6 is the measurement that decides whether anything beyond week one gets built at all.
