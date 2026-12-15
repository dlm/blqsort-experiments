package experiments

import (
	"math/rand"
	"slices"
	"testing"

	"github.com/dlm/blqsort"
)

// TestCountCompares logs how many times each sort calls the comparator per
// element, on the same data as BenchmarkSpecialized/rec8. run-benchmarks.sh
// records it next to the branch-miss counts, to turn misses per element into
// misses per comparison.
func TestCountCompares(t *testing.T) {
	const n = 1_000_000
	rng := rand.New(rand.NewSource(42))
	d := genRecs(rng, n, 1<<31, mkRec)
	for _, s := range []struct {
		name string
		sort func([]rec, func(a, b rec) int)
	}{
		{"slices.SortFunc", slices.SortFunc[[]rec]},
		{"blqsort.SortFunc", blqsort.SortFunc[rec]},
	} {
		var c int
		x := slices.Clone(d)
		s.sort(x, func(a, b rec) int { c++; return cmpRec(a, b) })
		if !slices.IsSortedFunc(x, cmpRec) {
			t.Fatalf("%s: not sorted", s.name)
		}
		t.Logf("%s: %.2f compares/elem", s.name, float64(c)/n)
	}
}
