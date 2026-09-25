## Q3: Byte-level map of the wire protocol — is it worth building?

**Premise check first.** The framing smuggles in a false equivalence: "difftest captures exact HTTP request bodies" ≠ "we have a byte-level map." difftest gives you *golden samples* — point-in-time recordings you diff against. A byte-level map is a *specification* — a model that lets you generate, mutate, and re-emit frames you've never seen. Those are different tools. Whether the second is worth building depends entirely on which of the four unlock-candidates is actually load-bearing.

**What difftest already covers (don't rebuild it):**

- **Regression detection.** If pi-go or a ported harness changes serialization, difftest catches it. This is its job and it's cheap. Nothing below argues otherwise.
- **Correctness of the happy path.** Your measured workload is one model family (`ox-alpha` via openrouter), one request shape, `go test`-scored. 57/60 at n=60 with 0 protocol-attributed failures. There is no evidence the encoding layer is wrong.

**What a byte-level map unlocks, ranked by actual value to *your* numbers:**

1. **Dedup / prefix caching — real value, modest effort.** At 10k resident agents doing near-identical work (same Median() prompt skeleton), the system prompt + task prefix is likely identical across thousands of requests. Providers bill and rate-limit per request; your ceiling is 500 req/min shared. A canonicalized request representation lets you (a) detect duplicate prefixes before dispatch, (b) exploit provider-side prompt caching deterministically by keeping prefix bytes *byte-identical* — which requires knowing exactly which fields (timestamps, seed, session IDs) poison the prefix. difftest can't tell you this; it only shows you what one request looked like. **This is the strongest yes-case.**

2. **Multiplexing across providers — real, but premature.** A normal form (canonical messages/tool-calls → per-provider encoder) makes key B / model X lanes actually usable instead of decorative. But your failure data shows all 3 n=60 failures were capacity-class on ONE pool. You don't have evidence you need heterogeneous providers yet; you have evidence you need retries=8 set (the dead-code defect). Fix `MaxRetries` first; it's free and already written.

3. **Deterministic replay/resume — medium value at 10k.** When an agent crashes mid-stream ("Stream ended without finish_reason"), replay-from-bytes lets you resume without re-billing the whole context. At 500 rpm × 10k agents this becomes a cost line item. But note: replay needs recorded response bytes too, which difftest (request-side) doesn't give you. Scope creep warning.

4. **Fuzzing/adversarial testing — low value now.** Worth it when you have downstream consumers of the format other than one provider.

**Cost:** the OpenAI-compatible chat surface is small (messages, tools, tool_calls, stream SSE chunks). A faithful map is maybe 2–4 days including streaming chunk grammar — the SSE reassembly rules (`finish_reason`, deltas, usage frames) are where the real edge cases live, not the JSON body. Ongoing cost: every provider quirk becomes a spec entry you maintain. That maintenance tax compounds with each added lane.

**Verdict:** Not worth building as a general "map." Worth a *narrow slice*: a canonical-prefix normalizer for dedup/caching (unlock #1), plus recording response bytes alongside difftest's requests so replay becomes possible later. Do NOT build provider multiplexing until you add a second provider lane for real. And regardless: set `MaxRetries = 8` today — that recovers 2 of your 3 known failures for one line of code, which beats anything the byte map buys you this quarter.

**difftest alone is enough?** For correctness: yes, provably — zero protocol failures in your data. For throughput economics at 10k agents against a 500 rpm ceiling: no, because difftest observes bytes but cannot *transform* them, and dedup/caching is a transformation problem.
