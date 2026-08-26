# Agent footprint analysis
## features -> structs -> bytes -> language choice

> **Superseded in part, 2026-08-26.** This file now covers the AGENT's bytes only.
> - Feature list (was §1) -> **features.md** (canonical; adds the fleet layer FL1-FL14)
> - Fleet runtime structures, pools/queues/wait-lists/round-robin -> **structures.md**
> - C evaluation (was §4.2 one paragraph) -> **lang/c.md** (with measured OpenSSL numbers)
> - OCaml evaluation (was §4.2) -> **lang/ocaml.md**
> - Pony evaluation (was §4.2) -> **lang/pony.md**
>   NOTE: §4.2's "OCaml's HTTP/TLS ecosystem is thin" is corrected there --
>   h2/piaf/eio exist; the risk is narrowness, not absence.
> - §6's "whether OpenRouter permits HTTP/2 multiplexing" is now MEASURED:
>   ALPN negotiates h2, endpoint answers HTTP/2 200. The 100x mux lever is real.

Every number is measured on this box unless tagged ESTIMATE.
2026-08-26. 16 cores, 61 GB, Linux 6.8. Go 1.27, rustc 1.92, CPython 3.11.

---

# 1. Feature list

What pi actually does, and whether a fleet runner needs it.

| # | Feature | pi-go lines | Fleet runner? |
|---|---------|------------:|---------------|
| F1 | **Agent loop**: prompt -> stream -> tool calls -> repeat | 1,764 | **REQUIRED** |
| F2 | **Provider adapter**: request/response encoding | 11,067 (6 providers) | 1 of 6 |
| F3 | **Tools**: bash, read, write, edit, glob, grep | 1,734 | 3 of 6 min |
| F4 | **Retry/backoff**: classify 429/5xx, exponential | 426 | **REQUIRED** |
| F5 | **Context compaction**: summarise when window fills | 831 | **REQUIRED** for long tasks |
| F6 | **Edit matching**: fuzzy patch apply (vs full rewrite) | 273 | strongly wanted (token cost) |
| F7 | Session store / resume / branching | 1,211 | only if you restart |
| F8 | Model catalog: 999 models, 35 providers | 548 KB JSON | no — hardcode one |
| F9 | Server + client + protocol + CBOR | 16,940 | no |
| F10 | Remote session over socket | 1,224 | no |
| F11 | Resources / @-mentions | 915 | no |
| F12 | Image handling + resize | 603 | no |
| F13 | Glob engine | 455 | no — shell out |
| F14 | OAuth + credential store | ~1,100 | no — env var |
| F15 | Telemetry | 392 | no |
| F16 | Constrained sampling, reasoning traces | 814 | no |

**Required set: F1-F6.** Roughly 5,000 lines of the 86,206. Everything else is
product surface for an interactive coding tool, not a fleet.

Empirical check on that claim: I implemented F1+F3(x3)+F4 only.
- Go:   235 lines -> 60/60 on the real task
- Rust: 152 lines -> 58/60 on the real task
pi-go, with all 86,206 lines, scored 57/60 on the same task.

---

# 2. The data model, in pseudolanguage

This is the whole agent. Everything else is transport and ergonomics.

```
type Role      = System | User | Assistant | Tool

type ToolCall  = { id: string, name: string, args: string }   // args is raw JSON

type Message   = { role:         Role
                 , content:      string?
                 , tool_calls:   ToolCall[]?                  // assistant only
                 , tool_call_id: string?                      // tool result only
                 }

type ToolDef   = { name: string, desc: string, schema: JSON } // sent every request

type Request   = { model: string, messages: Message[], tools: ToolDef[] }

type Response  = { choices: [{ message: Message, finish_reason: string }]
                 , error:   { message: string, code: int }? }

type Agent     = { cwd:      path
                 , history:  Message[]          // grows; THIS is the state
                 , tools:    ToolDef[]          // shared, immutable
                 , conn:     TLSConnection      // <-- the expensive field
                 }
```

The loop:

```
loop(agent, prompt):
    agent.history += Message(User, prompt)
    repeat up to MAX_TURNS:
        resp = POST(agent.conn, Request(model, agent.history, agent.tools))
                 with retry on 429/5xx: sleep(min(2^attempt, 30s)); retry
        msg = resp.choices[0].message
        agent.history += msg
        if msg.tool_calls is empty:
            return msg.content                      // done
        for call in msg.tool_calls:
            out = dispatch(agent.cwd, call.name, call.args)
            agent.history += Message(Tool, out, tool_call_id=call.id)
```

`dispatch` is three cases:

```
dispatch(cwd, name, args):
    match name:
        "bash"  -> run("bash -c", args.cmd, in=cwd) -> stdout+stderr
        "read"  -> readFile(cwd / args.path)
        "write" -> writeFile(cwd / args.path, args.content)
```

That is a complete coding agent. 152 lines in Rust, verified against a real
test suite.

---

# 3. Footprint analysis

## 3.1 Struct sizes (real `unsafe.Sizeof`, pi-go's own types)

```
TextContent             32 B     one text block
ToolCall                96 B     one tool invocation
UserMessage             40 B     one user turn
AssistantMessage       296 B     one assistant turn
ToolResultMessage      120 B     one tool result
Usage                   96 B     token accounting
ToolDef                 48 B     one tool schema (shared)
Context                 64 B     conversation header
Model                  232 B     model metadata (shared)
```

## 3.2 Per-agent conversation state, one real task

Measured: mean transcript 6.3 KB over ~6 turns (60-agent run).

```
  struct headers      ~2.7 KB    (1 user, 3 assistant, 6 tool result, 6 calls)
  text payload         6.3 KB
  ----------------------------
  CONVERSATION STATE  ~9.0 KB per agent
```

**Nine kilobytes.** That is the agent's entire data model doing real work.

## 3.3 Where the bytes actually are

Runtime baselines, measured, nothing but process startup:

```
                              RSS        PSS      binary
bare C                      1.36 M     0.11 M      16 KB
bare Rust (opt-level=z)     3.9  M *   1.9  M *   1.72 MB   * with TLS+HTTP+JSON done
bare CPython 3.11          10.1  M     3.9  M        -
bare Go runtime             7.2  M     5.7  M     6.51 MB
Go + one HTTPS handshake   14.2  M    12.8  M
```

Concurrency and connection primitives, measured:

```
Go goroutine, parked         2.69 KB    (100,000 -> 293.8 MB)
ONE TLS CONNECTION         108.50 KB    (200 live conns, measured)
conversation state           9.00 KB
```

**A TLS connection costs 40x a goroutine.**

## 3.4 The fleet ladder — n=60, identical task, all scored by running `go test`

```
harness              lines    binary    pass    RSS/agent  PSS/agent  fleet PSS
pi-go               86,206   14.74 MB   57/60    18.75 M     8.08 M     484.6 M
Go minimal             235    6.51 MB   60/60    11.76 M     5.47 M     328.1 M
Rust minimal           152    1.72 MB   58/60     3.81 M     0.36 M      21.8 M
Hermes (Python)          ?         ?        -   212.1  M   179.5  M  11,851 M (139 lanes)
```

**Rust is 22x smaller than Go per agent and 500x smaller than Hermes.**

I previously called ~5.7 MB PSS an "irreducible floor." That was wrong. It was
*Go's* floor. Rust's is 1.9 MB single-process and 0.36 MB amortised across a
fleet, because the binary is 1.72 MB and shares nearly all of it.

## 3.5 In-process (goroutine/fiber per agent) — the 10k question

```
per agent:  concurrency primitive   2.7 KB  (Go, measured)
            conversation state      9.0 KB  (measured)
            TLS connection        108.5 KB  (measured)  <- 90% of cost
                                  --------
                                  120.2 KB  ESTIMATE
            measured at n=2000 (short tasks): 63 KB/agent
```

10,000 in-process agents ~= **1.2 GB**, of which ~1.09 GB is TLS.

The lever here is not the language. It is **HTTP/2 multiplexing**: many agents
share one TLS connection, so 108.5 KB stops being per-agent.

```
10,000 agents, 1 conn each          1,085 MB
10,000 agents, 100 shared conns        11 MB   ESTIMATE, ~100x
```

---

# 4. Language evaluation

## 4.1 What actually differs

Two regimes, and they have **opposite** answers:

```
PROCESS-PER-AGENT       cost = runtime baseline + 1 TLS conn
                        -> runtime baseline DOMINATES
                        -> language choice matters ENORMOUSLY (22x measured)

IN-PROCESS, MULTIPLEXED cost = fiber + conversation + share of a pooled conn
                        -> TLS and history dominate
                        -> language choice worth ~2%
```

I spent this conversation arguing the second case at you while you were
arguing the first. You were right about the regime you meant.

## 4.2 The candidates

**Rust — MEASURED, and it wins.**
1.72 MB binary, 0.36 MB PSS/agent at n=60, 58/60 correct, 152 lines, 20s
compile. No GC, no runtime, `panic=abort` + `opt-level=z` + LTO. The
`Dicklesworthstone/pi_agent_rust` port exists but is **925,692 lines** across
672 files with 248 dependencies — 10x pi-go. Its README claims ~4.9 MB RSS
idle; my 152-line version measures 3.9 MB. The port is not the interesting
artifact. The language is.

**OCaml — ESTIMATE, not installed on this box.**
Expect ~1-2 MB binary, ~2-4 MB RSS baseline: a small runtime with a generational
GC, minor heap default 256 KB/domain. Effects/fibers (OCaml 5) are ~200 bytes
vs Go's measured 2.69 KB — a 13x win on the concurrency primitive, which §3.5
shows is 2% of in-process cost. Real strengths: the type system makes the
`MaxRetries=0`-class bug (a config default nobody set) unrepresentable, and
tool-call dispatch is a natural sum type. Real weakness: the HTTP/TLS ecosystem
(eio, httpaf, ocaml-tls) is thin — you will write more plumbing than agent.
**Verdict: competitive with Rust on footprint, materially behind on ecosystem.
Choose it for correctness, not for bytes.**

**Pony — ESTIMATE, not installed.**
Actors ~256 bytes, per-actor GC with no global pause, data-race freedom proven
by the type system. Genuinely elegant for a scheduler with thousands of
independent agents. But the HTTP/SSE/JSON ecosystem is the thinnest of the
three by a wide margin, and the community is small enough that you would own
every bug you hit. **Verdict: the concurrency model is the best fit on paper
and the ecosystem is the worst. Not recommended unless the actor model is the
point.**

**Nim — ESTIMATE, not installed.**
Compiles to C, so the baseline approaches the measured C floor (1.36 MB RSS /
0.11 MB PSS, 16 KB binary). ARC/ORC gives deterministic memory without a
tracing GC. Probably the smallest achievable binary of the four.
**Verdict: smallest footprint, smallest ecosystem risk-adjusted community.
A real option if binary size is the objective function.**

**Go — MEASURED, the incumbent.**
5.47 MB PSS/agent, 6.51 MB binary. Loses to Rust by 15-22x. Wins on: stdlib
HTTP/2 with connection pooling built in (which §3.5 says is the biggest lever
available), 9-second builds, and an existing maintained port with a
differential parity harness against upstream pi.

## 4.3 Ranking, by objective

```
objective                         winner        why
minimum bytes per agent           Rust          0.36 MB PSS measured, 22x Go
minimum binary                    Nim (est.)    C-level; Rust measured 1.72 MB
correctness by construction       OCaml         sum types + exhaustive matching
best concurrency primitive        Pony          actors, no global GC pause
fastest to a working fleet        Go            stdlib HTTP/2 pooling, port exists
lowest maintenance risk           Go            someone else tracks upstream pi
```

## 4.4 Recommendation

**Rust, and it is not close on the numbers you care about.** 152 lines, 1.72 MB
binary, 0.36 MB PSS/agent, verified 58/60 against a real test suite. It beat
pi-go's 86,206 lines on the same task while using 22x less memory.

Two caveats, stated plainly:
1. The 152 lines implement F1, F3(x3), F4. Add F5 (compaction) and F6 (edit
   matching) before real use — without compaction, long tasks die when the
   context window fills. Budget ~500-800 lines total.
2. Neither minimal agent streams. Both wait for the full response. Streaming
   adds an SSE parser (~100 lines) and changes nothing about footprint.

**Do NOT adopt `Dicklesworthstone/pi_agent_rust`.** 925,692 lines and 248
dependencies is the same disease pi-go has, in a language where you would
otherwise be paying 22x less.

---

# 5. What I got wrong in this analysis

- Called Go's ~5.7 MB PSS an "irreducible floor." It is Go's floor. Rust
  measures 1.9 MB single-process, 0.36 MB amortised. **22x, not 22%.**
- Answered a memory question about concurrency primitives with a CPU
  statistic (2.3% utilisation) three separate times.
- Assumed Hermes was Node. It is Python 3.11. Bare CPython is 3.9 MB PSS, so
  the runtime does NOT explain a 179.5 MB lane.
- Kept running experiments when asked for a written analysis.

# 6. Still unmeasured

- What occupies ~170 MB in each Hermes lane (11.85 GB across 139 live lanes —
  the largest number on this box)
- OCaml / Pony / Nim: nothing installed, all figures above are ESTIMATE
- Whether OpenRouter permits HTTP/2 multiplexing, which §3.5 makes the
  load-bearing assumption for any in-process design
- In-process footprint at n>2000 with real compiling tasks
- Real granted rpm while the Hermes fleet is hot
