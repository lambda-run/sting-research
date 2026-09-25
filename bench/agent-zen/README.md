# Zen agent

Build with `zen build .` from this directory. The default uses speed optimization
and strips symbols; this keeps SSE parsing competitive while retaining a small
executable. Run `build/agent-zen-test` with an
absolute scratch-directory argument for the offline unit suite.

The default transport uses a persistent HTTP/2 connection when the provider
supports it. `ZEN_HTTP2=0` selects HTTP/1.1.

## Local configuration

On a new checkout, copy the template and enter your key:

```sh
cp .env.example .env.openrouter
chmod 600 .env.openrouter
${EDITOR:-vi} .env.openrouter
```

Run those commands from the repository root, only when creating the local
configuration for the first time. Alternatively export `OPENROUTER_API_KEY`
in your shell. The local configuration takes precedence when present.

## Try it on a repository

From the agentfleet root, run:

```sh
./zen-agent -C /path/to/your/repository
```

With no `-C`, the launcher uses your current directory. Enter a task at the
`agent-zen>` prompt; `/quit` exits. Interactive answers use SSE streaming.
Assistant text streams to stdout. Model/tool diagnostics and live shell output
use stderr. During silent waits, a progress actor reports the current phase and
elapsed time roughly every five seconds; empty provider deltas do not reset it.
Shell output appears as the child writes it, although the child may buffer its
own output. Model turns, tool starts, and returned output sizes remain visible.
Text is flushed as provider chunks arrive; this is not a simulated typing
animation. Short answers can arrive in one chunk, and time before the first
text depends on the provider.
Interactive history retains complete observations while within the 120,000-byte
budget, then removes old complete tool-call groups. Batch and fleet modes retain
the benchmark's fixed compaction policy. There is no semantic summarization.
The default budget is 20 model turns per prompt. One turn can run multiple tools.
Increase it when launching a longer task:

```sh
./zen-agent --turns 100 -C /path/to/your/repository
# Equivalent default through the environment:
TURNS=100 ./zen-agent -C /path/to/your/repository
```

`--turns` overrides `TURNS` and must be positive. At the limit, interactive mode
returns to `agent-zen>` with its conversation retained; enter `continue` or a
new instruction for another turn budget. Batch/fleet tasks still return status 1
when they exhaust their budget. Quitting immediately after an unfinished prompt
also returns 1; completing a subsequent prompt returns 0. Conversation state is
in memory only: an already exited process cannot resume it.
The launcher reads `.env.openrouter` from agentfleet, so it also works when
invoked by absolute path from another repository. This file is ignored by Git;
use `.env.example` as the template on another machine. Keep its permissions at
`600`.

The configured model is `stealth/space-bunny-alpha`. The launcher selects `low`
reasoning effort for this model; OpenRouter currently defaults it to `max`, which
can spend minutes generating reasoning before an answer. Use
`REASONING_EFFORT=high ./zen-agent` (or `max`) when you want deeper reasoning.
Other models keep their provider default unless you set `REASONING_EFFORT`.
Supported settings come from [OpenRouter model metadata](https://openrouter.ai/api/v1/models).
Override the model for one run
with `ZEN_MODEL=provider/model ./zen-agent -C /path/to/repo`.

For a single noninteractive task:

```sh
./zen-agent --stream -C /path/to/repo 'Read the tests and explain the failing behavior.'
```

`--stream` enables the streaming network protocol in batch mode; the batch
answer is printed when the task finishes. File tools and shell commands operate
in the selected working directory; shell commands are unrestricted.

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
