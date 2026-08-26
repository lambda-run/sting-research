#!/bin/bash
# run.sh <fleetdir> <n> <procpattern> <cmd-template...>
#   template: occurrences of {DIR} and {PROMPT} are substituted per agent.
# Example: ./run.sh minimal-c/fleet 12 minagent-c ./minimal-c/minagent-c -C {DIR} {PROMPT}
set -u
export PATH=/home/ubuntu/.local/go/bin:$PATH
F="$1"; N="$2"; PAT="$3"; shift 3
P='Implement the Median function in stats.go so that `go test ./...` passes. Read the test file first. Do not modify the tests. Run go test yourself to verify before you finish.'
B=/home/ubuntu/agentfleet/bench
rm -f "$F/mem.log"
for i in $(seq 1 "$N"); do "$B/seed.sh" "$F/a$i"; done
PIDS=()
for i in $(seq 1 "$N"); do
  CMD=(); for w in "$@"; do case "$w" in
    "{DIR}") CMD+=("$F/a$i");;
    "{PROMPT}") CMD+=("$P");;
    *) CMD+=("$w");; esac; done
  ( "${CMD[@]}" > "$F/a$i/out.log" 2>&1; echo $? > "$F/a$i/exit" ) &
  PIDS+=($!)
done
( sleep 2; while true; do
    M=$(pgrep -x "$PAT"); [ -z "$M" ] && break
    NP=$(echo "$M" | wc -l)
    RSS=$(echo "$M" | xargs -r -I{} cat /proc/{}/statm 2>/dev/null | awk '{s+=$2} END{printf "%.1f", s*4/1024}')
    PSS=$(echo "$M" | xargs -r -I{} grep -h '^Pss:' /proc/{}/smaps_rollup 2>/dev/null | awk '{s+=$2} END{printf "%.1f", s/1024}')
    echo "$(date +%s) n=$NP rss=${RSS}M pss=${PSS}M" >> "$F/mem.log"; sleep 1
  done ) & SAMP=$!
T0=$(date +%s)
for p in "${PIDS[@]}"; do wait "$p"; done
T1=$(date +%s)
sleep 2; kill $SAMP 2>/dev/null
PASS=0
for i in $(seq 1 "$N"); do
  if (cd "$F/a$i" && go test ./... >/dev/null 2>&1); then PASS=$((PASS+1)); fi
done
PEAK=$(sort -t= -k3 -rn "$F/mem.log" 2>/dev/null | head -1)
echo "RESULT pass=$PASS/$N wall=$((T1-T0))s peak: ${PEAK:-no-samples}"
