# Build flags — how each agent is compiled
Every agent is built for a small, fast release binary. Flags that materially
moved the footprint numbers (MEASUREMENTS.md) are noted.

## Go (agent-go)
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o minagent2
    # 10.16MB default -> 6.84MB with -s -w -trimpath. CGO off = static binary.
Runtime tuning (in main(), all env-overridable so explicit vars win):
    GOMAXPROCS(1); SetGCPercent(-1); SetMemoryLimit(4MiB + fleetN*512KiB soft)
    # cut solo PSS 12->8.2M and fleet/agent 6.4->3.1M. Rejected: upx (breaks
    # page-sharing across the fleet).

## Rust (agent-rs)  — Cargo.toml [profile.release]
    opt-level = "z"      # optimise for size
    lto = true           # link-time optimisation
    codegen-units = 1    # better opt, slower compile (this is the 18s cost)
    panic = "abort"      # no unwind tables (caveat: limits fleet catch_unwind)
    strip = true         # strip symbols
    # 1.83MB binary, 0.185MB/agent at N=1000.

## C (agent-c) — Makefile
    gcc -O2 -std=gnu17 -pthread -Wall -Wextra -Wconversion -Wshadow \
        $(pkg-config --cflags --libs openssl jansson)
    # + link-time strip. 46KB binary (dynamic: needs libssl/crypto/jansson).
    # clang-format enforced via `make format`.

## OCaml (agent-ml) — dune
    (preprocess (pps ppx_yojson_conv))          # typed JSON, round 11
    (link_flags (-ccopt -s))                    # strip at link: -1MB
    (libraries agent yojson curl threads.posix unix)
    # Rejected: flambda -O3 (needs a compiler rebuild), static libcurl (un-shares
    # pages, inflates PSS). 2.39MB binary.

## Elixir (agent-ex) — mix.exs escript emu_args
    +S 1:1 +SDcpu 1:1 +SDio 1 +sbwt none +sbwtdcpu none +sbwtdio none +P 4096 +Q 1024
    # +S 1:1 (one scheduler) is the big memory lever (56->37.6M solo) — but it
    # SERIALISES CPU at N=1000 (132s vs Rust 14s). +P/+Q cap the process/port
    # tables. Built with `mix escript.build` (strip_beams on by default).

## Erlang (agent-erl) — escript %%! line
    +S 1:1 +P 16384 +Q 16384 +A 1 +sbwt none +sbwtdcpu none +sbwtdio none +hms 46 +hmbs 46
    # +S 1:1 flattens the 16-scheduler memory blowup (245M->44M under churn).
    # +P 16384: raised from 1024 after the golf cap crashed --fleet 1000; costs
    # only +0.2M at the floor, covers ~5000 agents. Source escript (no compile).

## Pony (agent-pony)
    corral fetch && corral run -- ponyc -Dopenssl_3.0.x minagent-pony -o bin
    # ponyc 0.69.1, LLVM 22.1.6 native build. -Dopenssl_3.0.x selects the
    # OpenSSL 3 ABI in ponylang/ssl. 685KB binary (needs libssl). pony-lint
    # enforced on both packages.

## Nim (agent-nim) — see agent-nim/, added to test the "compiles-to-C floor"
    (builder-chosen; expected: nim c -d:release -d:danger --opt:size --mm:orc
     --passC:-flto --passL:-flto, approaching C's footprint via the C backend)
