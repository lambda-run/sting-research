#!/bin/bash
# seed.sh <dir> — create a fresh Median() task fixture
set -e
D="$1"; mkdir -p "$D"; rm -f "$D"/stats.go "$D"/exit* "$D"/out*.log
cat > "$D/go.mod" <<'M'
module task

go 1.21
M
cat > "$D/stats.go" <<'S'
package task

// Median returns the median of xs. For an even number of elements it
// returns the average of the two middle values. It returns 0 for an
// empty slice and never modifies its input.
func Median(xs []float64) float64 {
	panic("not implemented")
}
S
cp /home/ubuntu/agentfleet/bench/task/stats_test.go "$D/stats_test.go"
