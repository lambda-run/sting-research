# Memory compare — all bench agents vs agent-zen

Date: 2026-08-27. Box: AMD EPYC-Milan, 16 cores, 62 GB, Linux 6.8.

## Method

`mem_probe.py` runs one agent against `bench/conformance/mock.py` (the full
`tools` scenario: 15 requests, incl. 5×200 KB bash outputs that force F5
compaction and a 40 KB tool-call argument). Run it with no arguments to
probe the full agent roster (what `run_all.sh` used to drive; the roster
now lives in the file itself). While the agent runs it samples
`/proc/<pid>/status` **VmHWM** (the kernel's exact peak-RSS high-water mark;
only grows, so 20 ms sampling cannot undershoot) and `/proc/<pid>/smaps_rollup`
**Pss** every 20 ms. Only the agent's own PID is measured (tool-call children
like `bash yes` are excluded). `ok` means rc=0, stdout ends with
"conformance done", and `marker.txt` was written — i.e. full conformance.

Raw data: `results.jsonl`; per-agent stdout: `cap/<name>/agent-out.log`.

## Results

| impl  | binary | peak RSS | peak PSS | wall | build time | notes |
|-------|-------:|---------:|---------:|-----:|-----------:|-------|
| C     | 0.04 MB | **4.38 MB** | **1.52 MB** | 1.1 s | 0.48 s | dyn-linked, uses system libssl |
| Rust  | 1.75 MB | 3.49 MB | 1.71 MB | 0.7 s | 19.8 s (clean) | opt-level=z, LTO, panic=abort |
| Go    | 9.74 MB | 10.50 MB | 8.82 MB | 1.1 s | 1.08 s | runtime + GC baseline |
| Nim   | 0.16 MB | 7.84 MB | 3.16 MB | 1.1 s | 3.33 s | --mm:arc --opt:size -d:useMalloc |
| OCaml | 2.28 MB | 14.75 MB | 9.15 MB | 1.1 s | n/a | deps gone from opam switch; prebuilt binary used |
| Elixir| 1.16 MB | 48.58 MB | 38.02 MB | 0.7 s | 1.23 s | BEAM VM (escript zip) |
| Erlang| 0.04 MB | 274.83 MB | 260.83 MB | 13.3 s | n/a (source escript) | BEAM preallocates; self-reports RSS=138 MB internally |
| Pony  | 0.69 MB | 20.29 MB | 15.15 MB | 1.7 s | 8.78 s | needs `corral run -- ponyc -D openssl_3.0.x` |
| **Zen** | **0.11 MB** | **10.14 MB** | **7.40 MB** | 1.1 s | **2.30 s** | zen build + cc -O2 link |

Erlang re-run confirmed: 274.8 MB / 266.0 MB PSS (not a sampling fluke).
Zen re-run after a fresh rebuild: 10.09 MB / 7.34 MB PSS — reproducible.

## Reading

- Zen sits with Go/OCaml in the ~10 MB RSS class, ~2.3× C and ~2.9× Rust on RSS,
  but beats Nim on binary size and beats Go/OCaml/Pony/BEAM on RSS.
- Zen's 10 MB RSS on a 0.11 MB binary means ~10 MB is runtime/heap, not code —
  the headroom target if a memory-optimize pass is done.
- BEAM agents (ex, erl) are 5–60× the footprint of Zen; Erlang's escript flags
  (`+hms 46 +hmbs 46` etc.) do not stop the VM from preallocating ~275 MB.

## Build-time caveats

- Go figure is one-package recompile + link with a warm module cache.
- Rust figure is `cargo clean` + full `--release` rebuild.
- OCaml: `yojson`/`curl`/`ppx_yojson_conv` are no longer in the opam `default`
  switch, so it cannot be rebuilt here without `opam install`; the checked-in
  binary (built 2026-08-26) was measured.
- Pony requires corral-fetched deps (`ponylang/ssl 2.0.1`) and the
  `-D openssl_3.0.x` define; plain `ponyc` fails with "select an SSL version".
