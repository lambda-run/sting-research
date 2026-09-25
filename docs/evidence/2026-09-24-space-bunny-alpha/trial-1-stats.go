package task

import "sort"

// Median returns the median of xs. For an even number of elements it
// returns the average of the two middle values. It returns 0 for an
// empty slice and never modifies its input.
func Median(xs []float64) float64 {
	if len(xs) == 0 {
		return 0
	}

	sorted := append([]float64(nil), xs...)
	sort.Float64s(sorted)

	middle := len(sorted) / 2
	if len(sorted)%2 == 1 {
		return sorted[middle]
	}
	return (sorted[middle-1] + sorted[middle]) / 2
}
