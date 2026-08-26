package task

import (
	"reflect"
	"testing"
)

func TestMedianOdd(t *testing.T) {
	if got := Median([]float64{3, 1, 2}); got != 2 {
		t.Fatalf("got %v want 2", got)
	}
}

func TestMedianEven(t *testing.T) {
	if got := Median([]float64{4, 1, 3, 2}); got != 2.5 {
		t.Fatalf("got %v want 2.5", got)
	}
}

func TestMedianEmpty(t *testing.T) {
	if got := Median(nil); got != 0 {
		t.Fatalf("got %v want 0", got)
	}
}

func TestMedianDoesNotMutate(t *testing.T) {
	in := []float64{5, 1, 4, 2, 3}
	cp := append([]float64(nil), in...)
	Median(in)
	if !reflect.DeepEqual(in, cp) {
		t.Fatalf("Median mutated its input: %v", in)
	}
}
