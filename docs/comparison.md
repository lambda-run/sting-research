# Language comparison — the six (now seven) minimal agents
All implement the identical v2 contract, proven conformant on the wire (the
differ re-parses each captured request and compares tools, system prompt,
message shapes, and content + per-tool_call argument BYTE-LENGTHS — so JSON key
order is free but every string length must match) and 22/22 on behavioral
validation. So every difference below is a pure
language/runtime property, not an implementation artifact. Measured on this box
2026-08-26 unless noted. Full data: ../MEASUREMENTS.md.

## The metrics you asked about, ranked per column (best → worst)

| metric | 1st | 2nd | 3rd | 4th | 5th | 6th | 7th |
|---|---|---|---|---|---|---|---|
| **exe/artifact size** | erl 29KB* | c 42KB* | pony 685KB | ex 1.2MB* | rs 1.8MB | ml 3.3MB* | go 6.8MB |
| **compile time (clean)** | erl ~0† | c 0.31s | ml 0.41s | ex 2.9s | go 7.3s‡ | pony 8.2s | rs 18.4s |
| **memory, solo PSS** | rs 1.8MB | c 2.1MB | ml 8.4MB | pony 10MB | go 12MB | ex 55MB | erl 63MB |
| **memory, fleet PSS/agent** | rs 0.35–0.49MB | c 2.1MB | ml 4.3MB | go 6.7MB | pony 9.0MB | ex/erl ~53MB§ | — |
| **operation speed** | — all tied — network-bound, 2.3% CPU; see note | | | | | | |
| **ease of dev (LOC + friction)** | go | ex | ml | rs | c | pony | erl |
| **ease of testing** | go/rs/ex | ml | pony | c | erl | | |

\* needs a runtime present: erl/ex need BEAM; c needs libssl/crypto/jansson; ml needs libcurl. rs and go are self-contained.
† erl is a source escript — no compile step. ‡ go 7.3s is cold-cache; ~1–2s warm. § one BEAM VM = ~9MB/agent, ~3–4MB marginal; the 53MB is 12 forked VMs.

## Reading each metric straight

**Exe footprint** — misleading unless you count the runtime. erl/ex/ml/c look tiny but
need a runtime installed (BEAM ~40MB, libcurl, OpenSSL). **rs (1.8MB) and go
(6.8MB) are the only truly self-contained binaries** — copy and run. For "smallest
thing that runs anywhere with nothing installed," **Rust wins**; C's 42KB is a
lie once you add its three shared libs.

**Compile time** — C and OCaml are instant; **Rust is the slowest at 18s** (LTO +
opt-level=z, the cost of its tiny fast binary). Go's 7s is cold; warm it's ~1–2s.
This is the one axis where Rust clearly loses.

**Memory** — **Rust dominates**: 1.8MB solo, and 0.35MB *marginal* per agent
in-process (10× better than anything on BEAM). C is a close 2nd. The BEAM pair
(Elixir, Erlang) sit at ~55–63MB solo — and note the finding below: **Erlang is
NOT lighter than Elixir**, both are dominated by the VM.

**Operation speed** — the honest answer: **it doesn't vary.** The workload is
>97% blocked on the network (2.3% CPU measured), so a faster runtime buys
microseconds against 12-second provider waits. The only measurable speed
difference is process startup: native agents (go/rs/c/ml/pony) boot in ~3–5ms,
BEAM (ex/erl) takes ~300ms to boot the VM — which matters only if you fork a
process per agent, and disappears entirely in-process.

**Ease of development** — **Go is easiest**: stdlib does everything (HTTP/2, JSON,
TLS, test), gofmt, fast iteration, and the shortest code (317 lines). Elixir and
OCaml close behind. **Pony and Erlang are hardest** — Pony makes you rewrite the
blocking loop as an actor state machine (~2× the code); Erlang gives you none of
Elixir's mix niceties and you vendor your own JSON. Caveat: Go's ease is also how
it shipped a latent retry bug the type-stricter languages couldn't.

**Ease of testing** — **Go, Rust, Elixir tie**: `go test` / `cargo test` / `mix
test` are all first-class, one command, built in. OCaml (dune) and Pony (ponyc
test) are solid. C works (`make test` behind `#ifdef TEST`) but you build the
harness yourself. Test counts: OCaml 30, Rust 17, Go 16, Pony 11, C 9, Elixir 7.

## The verdict, per priority

    if you care most about...        pick
    ─────────────────────────────────────────
    memory / density                 Rust      (0.35MB/agent, 10x the field)
    a self-contained binary          Rust      (1.8MB, nothing to install)
    shipping fast / simplest code    Go        (317 lines, stdlib everything)
    fastest builds                   C or OCaml (sub-0.5s)
    fleet fault-tolerance/uptime     Elixir    (supervision, hot restart — runtime, not bytes)
    NOT a reason to choose           raw speed (network-bound; all tied)

**Overall: Rust.** It wins the two metrics that actually separate the field
(memory, self-contained binary), ties on testing, and its only real loss is
compile time — a developer-time cost, not a runtime one. Go is the pick if
development speed outranks everything else.

## The Erlang result (you asked why it was Elixir)

Built agent-erl in pure Erlang specifically to check whether Elixir's numbers
were inflated by its extra stdlib apps. **They were not:**

    Elixir solo PSS   64.1 MB  (~10 BEAM apps: +elixir, logger, compiler)
    Erlang solo PSS   62.8 MB  (7 BEAM apps: kernel stdlib crypto asn1
                                public_key inets ssl)
    difference        ~1.3 MB  — Erlang drops 3 apps, saves 1-2 MB, not a
                                category win. The ~60 MB BEAM VM floor
                                (scheduler + allocator carveouts) is identical.

The BEAM VM is the floor; the language on top of it is an ergonomics choice, not
a footprint one. Erlang's only edges: 29KB source escript (vs Elixir's 1.2MB —
but both need BEAM installed, so this is cosmetic) and no Elixir-runtime
dependency. For everything measured here, **Elixir and Erlang are the same
agent**, and Elixir is far pleasanter to write. agent-erl conforms byte-identically.
