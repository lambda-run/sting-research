package task

import "sort"

// Median returns the median of xs. For an even number of elements it
// returns the average of the two middle values. It returns 0 for an
// empty slice and never modifies its input.
func Median(xs []float64) float64 {
	if len(xs) == 0 {
		return 0
	}

	values := append([]float64(nil), xs...)
	sort.Float64s(values)

	middle := len(values) / 2
	if len(values)%2 == 1 {
		return values[middle]
	}
	return (values[middle-1] + values[middle]) / 2
}
