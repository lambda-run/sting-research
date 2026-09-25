# Build and test the agents

Run each command from the corresponding directory under `bench/`. Install the
language toolchain and native dependencies first. Build files in each agent
folder are the authoritative configuration; measured performance belongs in the
[consolidated report](../report.html).

| Agent directory | Build and test |
|---|---|
| `agent-c` | `make test && make release` |
| `agent-go` | `go test ./... && go build -trimpath -ldflags="-s -w" -o minagent2 .` |
| `agent-rs` | `cargo test --locked && cargo build --release --locked` |
| `agent-nim` | `nim c -r --threads:on -d:ssl --hints:off tests.nim && bash build.sh` |
| `agent-ml` | `dune runtest --force && dune build --profile release main.exe && cp _build/default/main.exe minagent-ml` |
| `agent-ex` | `mix test && mix compile --warnings-as-errors && mix escript.build` |
| `agent-erl` | `./minagent-erl --selftest` |
| `agent-pony` | `corral fetch`, then `corral run -- ponyc -Dopenssl_3.0.x test -o bin && ./bin/test`, then `corral run -- ponyc -Dopenssl_3.0.x minagent-pony -o bin` |
| `agent-zig` | `zig build test && zig build` |
| `agent-zen` | `zen build .`, then `build/agent-zen-test /absolute/path/to/scratch` |

C's release target enables size optimization, LTO, section removal, and symbol
stripping; it links OpenSSL, Jansson, and nghttp2. Zen uses speed optimization
and symbol stripping; its HTTP/2 transport needs the
[bundled toolchain fixes](../../bench/agent-zen/README.md).

The all-agent runner in `bench/tools/reassess.py` assumes the benchmark host's
installed toolchains and paths. Use the native commands above on another host.
For common behavioral checks and local streaming tests, see the
[benchmark guide](../../bench/README.md).
