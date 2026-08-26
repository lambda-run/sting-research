#!/bin/bash
cd /home/ubuntu/agentfleet/bench
export PATH=/home/ubuntu/.local/go/bin:$PATH
echo "=== FREEZE + VALIDATE (c, pony, erl) ==="
for spec in "c ./agent-c/minagent-c" "pony ./agent-pony/bin/minagent-pony" "erl ./agent-erl/minagent-erl"; do
  set -- $spec; ./conformance/check.sh $1 $2 >/dev/null 2>&1
done
python3 conformance/diff.py conformance/cap-go conformance/cap-c conformance/cap-pony conformance/cap-erl 2>&1 | tail -1
for spec in "c ./agent-c/minagent-c" "pony ./agent-pony/bin/minagent-pony" "erl ./agent-erl/minagent-erl"; do
  set -- $spec; python3 conformance/validate.py $1 $2 2>&1 | grep VALIDATE
done
echo "=== N=1000 FLEET TOTALS (c, pony, erl) ==="
measure_fleet(){ local L=$1 bin=$2 pat=$3 N=$4
  local fd=/tmp/bm-$L; rm -rf $fd; mkdir -p $fd
  for i in $(seq 1 $N); do ./seed.sh $fd/a$i >/dev/null 2>&1; done
  local p=$((36000+RANDOM%3000)); python3 conformance/fleetmock.py $p /tmp/bmcap-$L tools >/dev/null 2>&1 & local mk=$!; sleep 0.6
  ( env OPENROUTER_URL=http://127.0.0.1:$p OPENROUTER_API_KEY=x $bin --fleet $N $fd probe >/dev/null 2>/tmp/bm-$L.err ) & local ap=$!
  local peak=0 t0=$(date +%s)
  while kill -0 $ap 2>/dev/null; do
    local pss=$(pgrep -x "$pat" | xargs -r -I{} grep -h '^Pss:' /proc/{}/smaps_rollup 2>/dev/null | awk '{s+=$2} END{print s+0}')
    [ "${pss:-0}" -gt "$peak" ] && peak=$pss; sleep 0.4
  done
  local t1=$(date +%s); kill $mk 2>/dev/null
  local pass=0; for i in $(seq 1 $N); do [ "$(cat $fd/a$i/exit 2>/dev/null)" = "0" ] && pass=$((pass+1)); done
  printf "%-6s N=%-4s peak PSS=%7.1f MB  %.3f MB/agent  pass=%s/%s  wall=%ss\n" $L $N "$(echo "scale=1;$peak/1024"|bc)" "$(echo "scale=3;$peak/1024/$N"|bc)" $pass $N $((t1-t0)); rm -rf $fd
}
measure_fleet c    ./agent-c/minagent-c        minagent-c    1000
measure_fleet pony ./agent-pony/bin/minagent-pony minagent-pony 1000
measure_fleet erl  ./agent-erl/minagent-erl    beam.smp      1000
echo "=== DONE ==="
