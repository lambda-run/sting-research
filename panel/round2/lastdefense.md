## Concessions

I concede nearly everything. The rewrite loses on arithmetic: 2.3% CPU, network-bound, a one-line `MaxRetries` fix recovers more real failures than any language change could. I concede the process-per-agent position (goroutines + sandboxed subprocess-per-test, crossover ~3k and never worth crossing), that "10k concurrent" is a vanity metric (the goal is verified completions per pool-token), that the byte-level map should be narrowed to replay fixtures + prefix-stable serialization + fault injection, and per the referee: fd limits are off the risk list, and the compile storm is a GOCACHE config decision, not an architecture decision. I also accept that my strongest steelman claim (memory density: OCaml fibers ~200B vs Go goroutines) is dominated by the fact that 630 MB of goroutine stacks is 2% of the box.

## The one surviving condition

**Go's runtime tail behavior measurably burns metered lane tokens.**

The only resource that matters is granted rpm, and it is adversarial and shared. If, under sustained saturation at high N, Go GC cycles or scheduler contention delay token consumption long enough that lanes go idle while holding capacity — or cause synchronized retry waves after brownout recovery — then a deterministic-runtime implementation converts otherwise-wasted tokens into completions. That is the only axis where a language choice touches the actual ceiling.

## The measurement that triggers it

At n≥5,000 in-process agents with real coding tasks (not the idle fanout), instrument per-lane **idle-token seconds**: tokens available minus tokens consumed, attributed to harness-side causes (GC pause overlap, dispatch latency p99, retry-wave synchronization). If harness-attributed waste exceeds **~5% of granted tokens sustained**, the rewrite earns its cost. Below that threshold — which I expect — no such condition exists, and the answer is plain: stay in Go.
