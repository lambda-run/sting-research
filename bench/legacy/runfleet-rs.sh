#!/bin/bash
M=/home/ubuntu/agentfleet/bench/minimal-rs; R=/home/ubuntu/agentfleet/bench/runs/rs/fleet
export PATH=/home/ubuntu/.local/go/bin:$PATH
P='Implement the Median function in stats.go so that `go test ./...` passes. Read the test file first. Do not modify the tests. Run go test yourself to verify before you finish.'
PIDS=(); rm -f $R/mem.log
for i in $(seq 1 60); do ( $M/target/release/minagent-rs -C $R/a$i "$P" > $R/a$i/out.log 2>&1; echo $? > $R/a$i/exit ) & PIDS+=($!); done
( while true; do N=$(pgrep -x minagent-rs | wc -l); [ "$N" -eq 0 ] && break
    RSS=$(pgrep -x minagent-rs | xargs -r -I{} cat /proc/{}/statm 2>/dev/null | awk '{s+=$2} END{printf "%.1f", s*4/1024}')
    PSS=$(pgrep -x minagent-rs | xargs -r -I{} grep -h '^Pss:' /proc/{}/smaps_rollup 2>/dev/null | awk '{s+=$2} END{printf "%.1f", s/1024}')
    echo "$(date +%s) n=$N rss=${RSS}M pss=${PSS}M" >> $R/mem.log; sleep 1; done ) & SAMP=$!
for p in "${PIDS[@]}"; do wait $p; done; sleep 2; kill $SAMP 2>/dev/null; echo RSDONE
