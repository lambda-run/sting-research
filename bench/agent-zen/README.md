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
Model turns, tool starts, and returned output sizes are shown as progress.
Text is flushed as provider chunks arrive; this is not a simulated typing
animation. Short answers can arrive in one chunk, and time before the first
text depends on the provider.
Each task has a 20-model-turn limit; reaching it prints a diagnostic and exits
with status 1.
The launcher reads `.env.openrouter` from agentfleet, so it also works when
invoked by absolute path from another repository. This file is ignored by Git;
use `.env.example` as the template on another machine. Keep its permissions at
`600`.

The configured model is `stealth/space-bunny-alpha`. Override it for one run
with `ZEN_MODEL=provider/model ./zen-agent -C /path/to/repo`.

For a single noninteractive task:

```sh
./zen-agent --stream -C /path/to/repo 'Read the tests and explain the failing behavior.'
```

`--stream` enables the streaming network protocol in batch mode; the batch
answer is printed when the task finishes. File tools and shell commands operate
in the selected working directory; shell commands are unrestricted.

## Required toolchain fixes

The bundled patch applies to toolchain commit
`8fcb21cdb93b9736f78c6d464475848734db8e5a`. It fixes TLS stream ownership,
reuses HTTP/2 frame storage and TLS I/O counters, and delivers borrowed byte
chunks to synchronous sinks. Actor receivers still get owned chunks.

Apply the complete patch to a clean toolchain checkout before building:

```sh
git -C /path/to/zenc apply /path/to/agentfleet/bench/agent-zen/toolchain-patches/http2-streaming.patch
cd /path/to/agentfleet/bench/agent-zen
/path/to/zenc/zen build .
```

This includes the earlier ownership-only fix; do not apply both patches.

A newer toolchain may already contain the fix; inspect it before applying.
From the repository root, verify a real local TLS connection survives two model
turns, fragmented SSE frames, and a file-writing tool:

```sh
python3 -m unittest discover -s bench/tools -p test_zen_http2.py
```

This regression needs OpenSSL but no API key. Set `ZEN_TEST_BINARY` to test an
alternate binary, including a sanitizer build. Without the ownership fix, use
`ZEN_HTTP2=0`.

Results and limitations are in the [consolidated report](../../docs/report.html).
