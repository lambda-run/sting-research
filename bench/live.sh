#!/bin/bash
# live.sh <agent> [dir] — run one agent LIVE against b.ai (glm-5.3-flash).
#
# The offline conformance mock proves the wire format; this proves the full
# path against a real model: TLS, retry/backoff, tool calls, and whether the
# task actually gets done. Costs real tokens; provide LIVE_KEY explicitly.
#
# Env overrides honored: LIVE_URL, LIVE_KEY, LIVE_MODEL,
# LIVE_REASONING_EFFORT, LIVE_HTTP2.
set -u
B=$(cd "$(dirname "$0")" && pwd)
AG="${1:?usage: live.sh <agent-zen|agent-c|agent-go> [dir]}"
D="${2:-$B/live/$AG}"
export PATH=/home/ubuntu/.local/go/bin:$PATH
# Do not fall back to an ambient OpenRouter key: this helper targets the
# provider selected by LIVE_URL, so credentials must be explicit too.
export OPENROUTER_URL="${LIVE_URL:-https://api.b.ai/v1/chat/completions}"
export OPENROUTER_API_KEY="${LIVE_KEY:?set LIVE_KEY for the selected live provider}"
export MODEL="${LIVE_MODEL:-glm-5.3-flash}"
export REASONING_EFFORT="${LIVE_REASONING_EFFORT:-}"
export ZEN_HTTP2="${LIVE_HTTP2:-1}"

"$B/seed.sh" "$D"
P='Implement the Median function in stats.go so that `go test ./...` passes. Read the test file first. Do not modify the tests. Run go test yourself to verify before you finish.'

case "$AG" in
  agent-zen)
    (cd "$B/agent-zen" && "$HOME/zenc/zen" build .) || exit 1
    CMD=("$B/agent-zen/build/agent-zen" -C "$D" --stream "$P");;
  agent-c)
    make -C "$B/agent-c" || exit 1
    # --stream: b.ai's reasoning models can sit silent for minutes before the
    # first byte of a non-streaming reply, which outlasts the 180s socket
    # timeout; SSE chunks keep arriving and reset the idle window.
    CMD=("$B/agent-c/build/minagent-c" -C "$D" -m "$MODEL" --stream "$P");;
  agent-go)
    (cd "$B/agent-go" && go build -o build/minagent-go .) || exit 1
    CMD=("$B/agent-go/build/minagent-go" -C "$D" -m "$MODEL" "$P");;
  *) echo "live.sh: unknown agent '$AG' — add its CLI shape to the case in $0" >&2; exit 2;;
esac

T0=$(date +%s)
"${CMD[@]}" > "$D/out.log" 2>&1
echo $? > "$D/exit"
RC=$(cat "$D/exit")
WALL=$(( $(date +%s) - T0 ))
if [ "$RC" = 0 ] && (cd "$D" && go test ./... > /dev/null 2>&1); then
  echo "LIVE PASS $AG wall=${WALL}s"
else
  echo "LIVE FAIL $AG rc=$RC wall=${WALL}s — see $D/out.log"
  tail -5 "$D/out.log"
  exit 1
fi
