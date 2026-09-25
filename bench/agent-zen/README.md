# Zen agent

Build with `zen build .` from this directory, then run
`build/agent-zen-test /absolute/path/to/scratch` for native unit tests.

For normal use, launch from the repository root:

```sh
./bin/agent --agent zen -C /path/to/repository
```

`./zen-agent` is a compatibility shortcut for this shared interface. Setup,
streaming controls, session resume, model selection, and JSON/RPC modes are in
the [interactive guide](../../docs/guides/interactive.md). The shared host supplies
semantic compaction and session storage; its overhead is separate from native
benchmark measurements.

To use the direct native implementation without the host, set provider variables
in your environment and run:

```sh
bench/agent-zen/build/agent-zen -C /path/to/repository
bench/agent-zen/build/agent-zen --stream -C /path/to/repository 'Explain the tests'
```

Without a prompt the native program opens its own streaming REPL. Native batch
mode prints the completed answer and writes `agent.log` and `exit`. Its transport
uses persistent HTTP/2 when available; `ZEN_HTTP2=0` selects HTTP/1.1. Native
interactive context trimming removes old complete groups without summarization.
The task limit is 20 model turns. Shell commands are unrestricted.

## Required toolchain

Use [zen-holotype commit `2bab4016d`](https://github.com/lantos1618/zen-holotype/commit/2bab4016ddebd18d8dce3ce5b1ac3b4afef104ef)
or newer. HTTP/2 ownership and allocation fixes, streaming process sinks,
periodic workers, and flushed stderr output are now upstream.

From an existing clean toolchain checkout:

```sh
git -C /path/to/zenc fetch origin
git -C /path/to/zenc checkout 2bab4016ddebd18d8dce3ce5b1ac3b4afef104ef
make -C /path/to/zenc build
cd /path/to/agentfleet/bench/agent-zen
/path/to/zenc/zen build .
```

The older files in `toolchain-patches/` are only for reproducing earlier
measurements. They are not needed with this upstream revision.

From the repository root, verify a real local TLS connection survives two model
turns, fragmented SSE frames, and a file-writing tool:

```sh
python3 -m unittest discover -s bench/tools -p test_zen_http2.py
```

This regression needs OpenSSL but no API key. Set `ZEN_TEST_BINARY` to test an
alternate binary, including a sanitizer build. Current interactive mode requires the upstream APIs above, even when
`ZEN_HTTP2=0` selects HTTP/1.1.

Results and limitations are in the [consolidated report](../../docs/report.html).
