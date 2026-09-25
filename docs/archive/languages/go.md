# Go — the incumbent, and why it probably stays
Evaluated against ../features.md (F1–F6, FL1–FL11) and ../structures.md (S1–S15).
Companion files: c.md, rust.md, ocaml.md, pony.md.

> Measured on the real task. Historical figures are preserved in the [consolidated report](../../evidence/report-history.json).

---

# 1. What was measured

    Go minimal, 235 lines (F1 + F3×3 + F4)
        60/60 pass — the best score of anything tested        [M5]
        6.51 MB binary · 5.47 MB PSS/agent · 328.1 MB fleet PSS at n=60
    pi-go, 86,206 lines
        57/60 pass · 14.74 MB binary · 8.08 MB PSS/agent      [M5]
    in-process, 2,000 goroutine-agents (short tasks)
        63 KB marginal per agent                              [M6]

Note the ordering: **the 235-line Go agent outscored the 86,206-line one.** The
other 94% of pi-go is interactive-product surface (../features.md §Layer A), and
it is not free — it costs 2.6 MB PSS/agent and three test failures.

# 2. Where Go loses

    goroutine, parked        2.69 KB   [M2]  vs 72 B for a C control block [M3] — 38×
    crypto/tls connection  108.50 KB   [M2]  vs 48.2 KB for OpenSSL        [M2] — 2.25×
    PSS/agent                5.47 MB   [M5]  vs Rust's 0.36 MB             [M5] — 15×

The 15× is a **process-per-agent** number, and the h2 result [M8] moves us out
of that regime. In-process and multiplexed, ../structures.md §5 shows
conversation history is 94% of the footprint and it is 9 KB [M2] in every
language. Go's disadvantage shrinks to roughly the goroutine term: ~27 MB of
26.9 MB against a ~96 MB total.

The 108.5 KB TLS figure is the one that would have mattered — 1,085 MB at
n=10,000 with a connection each — and multiplexing removes it for everyone.

# 3. Where Go wins, and it is not close

1. **stdlib HTTP/2 with connection pooling, already working.** ../structures.md
   §S9 identifies muxing as the single largest lever in the design (~100×), and
   the provider supports it [M8]. Go is the only candidate where this is
   `net/http` defaults rather than a subsystem you assemble.
2. **A maintained port exists**, with a differential parity harness against
   upstream pi. Nobody else is tracking upstream for you.
3. **9-second builds**, a race detector, and a test story — against a workload
   whose defining measurement is **2.3% CPU utilisation** [M6]. There is no
   performance budget to spend a rewrite against.
4. **The whole ../plan.md build order is language-independent fleet work.**
   Items 1–5 (MaxRetries, AIMD scheduler, response recording + fault replay,
   verification pool, lane telemetry) are FL2/FL5/FL6/FL9/FL11. Doing them in Go
   costs one engineer-week; doing them in a new language costs one engineer-week
   *plus* the rewrite.

# 4. The defect Go let through, stated plainly

`coding/session.go:67` defaults `MaxRetries` to 0 and `cmd/pi` never sets it, so
the complete 429-classifying exponential backoff in `ai/retry_loop.go` is **dead
code in the CLI**. Found by reading, not by any test. Both 429 failures at n=60
[M6] were free to recover and did not.

This is a config-default-nobody-set bug. Rust's `Result` and OCaml's
no-default-record (ocaml.md §5) both make it unrepresentable; Go does not. It is
the single strongest piece of evidence against Go in this whole project — and it
is a **one-line fix** that is item 1 of ../plan.md.

# 5. Verdict

**Stay in Go.** Not because Go wins on bytes — it loses to Rust by 15× in the
regime we are leaving and by ~2% in the one we are entering — but because:

    the constraint is 500 rpm shared [M8], not CPU (2.3% used [M6])
    the work is the fleet layer, which no language gives you
    Go already has the h2 muxing that is the largest available lever
    the highest-ROI change in the entire project is one line of Go

Revisit only on ../plan.md's stated trigger: if at n ≥ 5,000 in-process with
real tasks, harness-attributed idle-token waste (GC pause overlap, dispatch p99,
retry-wave sync) exceeds ~5% of granted tokens sustained. Expected: never fires.
If it does, the target is rust.md.
