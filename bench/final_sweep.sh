#!/bin/bash
cd /home/ubuntu/agentfleet/bench
echo "=== SEVEN-WAY CONFORMANCE (all round-10 rebuilds) ==="
for L in go rs c ml ex pony erl; do
  case $L in go)b=./agent-go/minagent2;;rs)b=./agent-rs/target/release/minagent-rs;;c)b=./agent-c/minagent-c;;ml)b=./agent-ml/minagent-ml;;ex)b=./agent-ex/minagent-ex;;pony)b=./agent-pony/bin/minagent-pony;;erl)b=./agent-erl/minagent-erl;;esac
  ./conformance/check.sh $L $b >/dev/null 2>&1
done
python3 conformance/diff.py conformance/cap-go conformance/cap-rs conformance/cap-c conformance/cap-ml conformance/cap-ex conformance/cap-pony conformance/cap-erl 2>&1 | tail -1
echo "=== 22-CHECK VALIDATE (all 7) ==="
for L in "go ./agent-go/minagent2" "rs ./agent-rs/target/release/minagent-rs" "c ./agent-c/minagent-c" "ml ./agent-ml/minagent-ml" "ex ./agent-ex/minagent-ex" "pony ./agent-pony/bin/minagent-pony" "erl ./agent-erl/minagent-erl"; do
  set -- $L; python3 conformance/validate.py $1 $2 2>&1 | grep VALIDATE
done
echo "=== PURITY ==="; bash conformance/purity.sh | tail -1
echo "=== DONE ==="
