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
sleep 0.5
OPENROUTER_URL="http://127.0.0.1:$PORT" OPENROUTER_API_KEY=conformance-dummy \
  timeout 60 "$@" -C "$W" "conformance probe task" >"$B/out-$L.log" 2>&1
RC=$?
kill $MP 2>/dev/null
echo "$L rc=$RC requests=$(ls "$C" 2>/dev/null | wc -l)"
