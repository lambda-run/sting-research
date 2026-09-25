# Feature list — the agent layer and the fleet layer

Current verification: [September 24 live refresh and feature audit](../report.html#features).
The tables below describe the target feature set, not a claim that every item
is implemented. The minimal agents implement four tools, exact-string editing,
deterministic context trimming, retry/backoff and streaming. Nine have concurrent
fleet execution; Zig does not. Semantic summarization, fuzzy editing and the
planned admission/AIMD/fairness/checkpoint control layer remain outside that
implemented contract. File-tool path checks do not sandbox shell commands.

Split out of footprint.md §1 (which is now the *byte* doc, not the *feature* doc).
Two layers, because they have different owners and different failure modes:

  Layer A  THE AGENT   — what one agent does. Ported/copied from pi.
  Layer B  THE FLEET   — what runs N of them. Not in pi at all. This is new code.

Everything downstream (structures.md, lang/c.md, lang/ocaml.md, lang/pony.md) keys off
the IDs here.

---

## Layer A — agent features (source: pi-go, 86,206 lines)

| # | Feature | pi-go LOC | Fleet needs it? | Notes |
|---|---------|----------:|-----------------|-------|
| F1 | Agent loop: prompt → stream → tool calls → repeat | 1,764 | **REQUIRED** | the whole product |
| F2 | Provider adapter: request/response encoding | 11,067 | 1 of 6 | one provider, hardcoded |
| F3 | Tools: bash, read, write, edit, glob, grep | 1,734 | 3 of 6 | bash/read/write suffice |
| F4 | Retry/backoff: classify 429/5xx, exponential | 426 | **REQUIRED** | dead code in pi CLI today |
| F5 | Context compaction: summarise when window fills | 831 | **REQUIRED** | long tasks die without it |
| F6 | Edit matching: fuzzy patch apply | 273 | strongly wanted | pure token-cost lever |
| F7 | Session store / resume / branching | 1,211 | see FL13 | fleet needs a *different* one |
| F8 | Model catalog (999 models, 35 providers) | 548 KB JSON | **no** | hardcode one model |
| F9 | Server + client + protocol + CBOR | 16,940 | **no** | |
| F10 | Remote session over socket | 1,224 | **no** | |
| F11 | Resources / @-mentions | 915 | **no** | |
| F12 | Image handling + resize | 603 | **no** | |
| F13 | Glob engine | 455 | **no** | shell out |
| F14 | OAuth + credential store | ~1,100 | **no** | env var |
| F15 | Telemetry | 392 | superseded by FL11 | |
| F16 | Constrained sampling, reasoning traces | 814 | **no** | |

**Required agent set: F1–F6 ≈ 5,000 of 86,206 lines (5.8%).**

Empirically confirmed, not asserted — F1 + F3(×3) + F4 only, scored by running
the real `go test` suite:

    Go   minimal  235 lines → 60/60
    Rust minimal  152 lines → 58/60
    pi-go      86,206 lines → 57/60

The other 94% is interactive-product surface. It is not wrong, it is just not
fleet.

### The bloat ratio, stated plainly

    567x the code, for one fewer passing test.

For scale: **86,206 lines is larger than many complete language compilers.**
F9 alone — server + client + protocol + CBOR, none of which a fleet touches —
is 16,940 lines, i.e. **111x the entire Rust agent that outscored it**.

This is not a criticism of pi. It is an interactive coding tool, a human sits in
front of it, and 94% of that code is the surface that human needs. It is a
statement about what a *fleet* needs: the 5.8% marked REQUIRED above, plus a
fleet layer (FL1-FL14, below) that pi does not have at all — and that layer is
the larger half of what remains.

The trap worth naming: every candidate rewrite in this project so far has
recreated the bloat. `Dicklesworthstone/pi_agent_rust` is **925,692 lines across
672 files with 248 dependencies** — 10x pi-go, in the language measured at 22x
less memory. Choosing a smaller language does not get you a smaller program.
Choosing fewer features does.

---

## Layer B — fleet features (source: nothing; this is the work)

pi has zero of these. This is where "10k" actually lives, and where the pools /
queues / wait lists / round-robins go.

| # | Feature | Structure (see structures.md) | Priority |
|---|---------|-------------------------------|----------|
| FL1 | **Agent residency**: N agents alive, addressable, cheap | S1 arena + S2 history | **REQUIRED** |
| FL2 | **Admission control**: who gets to talk to the provider now | S3 run queue + S5 lane | **REQUIRED** |
| FL3 | **Wait/park**: an agent with no lane costs zero CPU | S4 intrusive wait list | **REQUIRED** |
| FL4 | **Lane selection**: spread load over keys/models/providers | S6 DRR / stride | REQUIRED at ≥2 lanes |
| FL5 | **Rate feedback (AIMD)**: discover granted rate, don't assume it | S5 lane controller | **REQUIRED** |
| FL6 | **Cooldown timers**: honour Retry-After per lane, jittered per agent | S7 timer wheel | **REQUIRED** |
| FL7 | **Fairness / aging**: no agent starves invisibly behind a requeue | S8 stride vtime | **REQUIRED** |
| FL8 | **Connection pooling / H2 multiplexing** | S9 conn pool | **REQUIRED** ≥1k |
| FL9 | **Verification pool**: `go test` capped at cores, lane released first | S10 worker pool | **REQUIRED** |
| FL10 | **Event loop / readiness**: one thread per core, N sockets | S11 epoll | **REQUIRED** |
| FL11 | **Lane telemetry**: granted rpm, 429 split by limit_source, Retry-After | S5 counters | **REQUIRED** |
| FL12 | **Interning**: tool defs, cwd paths, system prompt shared once | S12 intern tables | high |
| FL13 | **Checkpoint / restart**: 10k residency assumes an immortal process today | S14 WAL ring | high, **unowned** |
| FL14 | **Fault injection / replay**: recorded response bytes, offline 429 + EOF | S15 replay lane | high (only wire-map slice worth building) |

**Required fleet set: FL1–FL11.** FL13 is the one ../panel/round2/converge.md flagged as raised
by nobody; it is still nobody's.

---

## The honest size of the job

    Layer A required (F1–F6)          ~500–800 lines   (Rust measured: 152 for F1/F3/F4)
    Layer B required (FL1–FL11)     ~1,500–2,500 lines  ESTIMATE
    ------------------------------------------------------
    a fleet runner                  ~2,000–3,300 lines

Against pi-go's 86,206. The fleet layer is *larger than the agent layer* and
does not exist in any harness we have looked at. That is the actual finding of
this file: we have been comparing agent implementations when the agent is the
small half.

---

## What "10k" means, per feature

Ranked by how badly each feature degrades as N goes 60 → 10,000:

| Feature | Behaviour at 10k | |
|---------|------------------|--|
| FL7 fairness | **breaks first** — tail agent waits hours, invisibly | queueing, not memory |
| FL2 admission | thundering requeue on shared 429 | one wake per token fixes it |
| FL6 cooldown | 10k synchronised wakeups from one Retry-After | per-agent-seeded jitter |
| FL8 conns | 1.09 GB of TLS if 1 conn/agent | mux → 11 MB |
| FL9 verify | cold GOCACHE = 146 min of compiler | config, 80× lever |
| FL13 restart | total loss of 10k × hours of work | nothing persists today |
| FL1 residency | 703 KB of control blocks | **non-issue, measured** |
| F1–F6 agent | unchanged | the agent does not care about N |

Note that the agent features are at the bottom of that list and the fleet
features are at the top.
