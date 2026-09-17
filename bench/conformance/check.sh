#!/bin/bash
# check.sh <lang> <cmd...>  — run one agent against the mock, capture requests
set -u
L="$1"; shift
B=/home/ubuntu/agentfleet/bench/conformance
exec 9>"$B/.lock"; flock 9   # one check at a time: shared work-/cap- dirs raced once
W="$B/work-$L"; C="$B/cap-$L"
rm -rf "$W" "$C"; bash /home/ubuntu/agentfleet/bench/seed.sh "$W"
PORT=$((20000 + RANDOM % 20000))
python3 "$B/mock.py" "$PORT" "$C" tools & MP=$!
trap 'kill "$MP" 2>/dev/null; wait "$MP" 2>/dev/null' EXIT
sleep 0.5
OPENROUTER_URL="http://127.0.0.1:$PORT" OPENROUTER_API_KEY=conformance-dummy \
  timeout 60 "$@" -C "$W" "conformance probe task" >"$B/out-$L.log" 2>&1
RC=$?
kill $MP 2>/dev/null
COUNT=$(find "$C" -maxdepth 1 -name 'req-*.json' 2>/dev/null | wc -l)
echo "$L rc=$RC requests=$COUNT"
if [ "$RC" -ne 0 ]; then exit "$RC"; fi
[ "$COUNT" -eq 15 ]
