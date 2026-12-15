# Results: blqsort v0.1.1

Raw output of `run-benchmarks.sh` at commit
[feb312b](https://github.com/dlm/blqsort-experiments/tree/feb312b4aaadc239fea13e95a01c6a58dac0918c),
measuring blqsort v0.1.1 with Go 1.26.10. These are the runs behind the
numbers in the blqsort docs and in the post
[Branchless Quicksort in Go](https://millman.us/blog/branchless-quicksort-in-go/).

| Directory | Machine |
|---|---|
| `zbornak-x86_64/` | Intel Core Ultra X7 358H, Linux, pinned to a performance core (`taskset -c 3`), on AC power |
| `tanner-arm64/` | Apple M1 Pro, macOS, same Nix flake dev environment, not pinned (macOS can't pin to a core), on AC power, low power mode off |

Each directory has:

| File | Contents |
|---|---|
| `env.txt` | date, CPU, OS, Go version, blqsort version, experiments commit, pinning, power state, and the exact commands |
| `stdlib.txt` | Go's own sort benchmarks (`BenchmarkGoStdlib`): 10 runs of 2000 iterations each, ns/op |
| `bench.txt` | libraries, input shapes, branchless pdqsort: 5 runs of 1s each, ns/op |
| `records.txt` | 1M records sorted by a key: the comparator API, branch-free comparators, and specialized (generated) sorters for 8- to 64-byte records (`BenchmarkAPI`, `BenchmarkBranchlessCmp`, `BenchmarkSpecialized`): 5 runs of 1s each, ns/op |
| `crossover.txt` | fresh vs repeated inputs, 100 to 100K elements (`BenchmarkCrossover`) |
| `threshold.txt` | fresh inputs around blqsort's small-path switch at 1025 elements (`BenchmarkThreshold`) |
| `patterns.txt` | the Bentley-McIlroy pattern tables; each case is the minimum of 7 timings |

`zbornak-x86_64/` also has branch-miss counts, added later with
`BLQ_ONLY=perf` at commit
[f676a3f](https://github.com/dlm/blqsort-experiments/tree/f676a3f82407)
(the benchmark code is unchanged since feb312b, so they measure the same
sorts):

| File | Contents |
|---|---|
| `env-perf.txt` | the environment of that run, like `env.txt` |
| `perf.csv` | one row per `perf stat` run: user-space instructions, branches and branch misses for the four comparator benchmarks, at 5 and 25 sorts, 5 times each |
| `perf.txt` | per element: (count at 25 sorts - count at 5 sorts) / 20 sorts / 1M elements, median of 5 |
| `compares.txt` | comparator calls per element (`TestCountCompares`) |

`crossover.txt` and `threshold.txt` use ns/sort: each benchmark op sorts a
batch of about 1M elements in total, so use the ns/sort column, not ns/op.
Everything below is a median of the runs, single-threaded
(`GOMAXPROCS=1`); for confidence intervals use `benchstat`.

## Libraries, 1M int64

Milliseconds (`BenchmarkLibraryShapes`):

| int64, 1M | | `slices.Sort` | **blqsort** | radix (zermelo) | sorty (1 goroutine) |
|---|---|---|---|---|---|
| random | Intel | 56.9 | 22.0 | 22.8 | 49.1 |
| | M1 Pro | 64.2 | 17.6 | 11.6 | 56.4 |
| 10 distinct values | Intel | 9.87 | 3.61 | 4.70 | 13.8 |
| | M1 Pro | 11.3 | 4.86 | 3.82 | 17.2 |
| sorted | Intel | 0.37 | 0.29 | 0.84 | 3.69 |
| | M1 Pro | 0.63 | 0.32 | 0.71 | 7.15 |
| reversed | Intel | 0.63 | 0.59 | 14.9 | 3.92 |
| | M1 Pro | 0.91 | 0.75 | 12.6 | 7.31 |
| `i % 8` | Intel | 2.01 | 2.14 | 4.56 | 6.85 |
| | M1 Pro | 2.93 | 3.08 | 3.67 | 10.0 |
| `i ^ 0xcccc` | Intel | 20.3 | 21.2 | 14.0 | 13.2 |
| | M1 Pro | 24.3 | 17.2 | 12.4 | 18.0 |

Radix numbers are with a caller-supplied buffer; without one it allocates n
elements per call.

## Random data, speedup over `slices.Sort`

`slices.Sort`'s time divided by blqsort's (`BenchmarkLibraries`; the small
sizes are from `BenchmarkCrossover`, with fresh inputs):

| | Intel | M1 Pro |
|---|---|---|
| int64, 100 / 1,000 / 10,000 elements | 1.40x / 1.86x / 2.16x | 2.80x / 3.28x / 3.50x |
| int64, 100K / 1M / 10M | 2.41x / 2.59x / 2.60x | 3.60x / 3.60x / 3.67x |
| float64, 100K / 1M / 10M | 2.68x / 2.86x / 2.87x | 2.78x / 2.98x / 3.13x |

## Generated sorters

1M random records, a `blqsortgen` sorter vs `slices.SortFunc` with
`cmp.Compare` (`BenchmarkSpecialized`):

| | Intel | M1 Pro |
|---|---|---|
| 8-byte records, int32 key | 3.2x | 4.4x |
| 64-byte records, int64 key plus padding | 2.1x | 1.7x |

From 32-byte records up, a pdqsort specialized the same way was faster
than the generated blqsort.

## Branch mispredictions with a comparator (Intel)

1M random 8-byte records, sorted with a comparator built from `cmp.Compare`
or a branch-free one (`perf.txt`):

| | comparator | mispredictions per element | ms |
|---|---|---|---|
| `slices.SortFunc` | `cmp.Compare` | 9.4 | 92 |
| | branch-free | 9.3 | 92 |
| `blqsort.SortFunc` | `cmp.Compare` | 11.0 | 122 |
| | branch-free | 2.0 | 54 |

Times are from `records.txt`. Both sorts call the comparator about 21 times
per element (`compares.txt`). `cmp.Compare`'s branches cost `slices.SortFunc`
almost nothing, but they add about 9 mispredictions per element, about 0.4
per comparison, to blqsort, which explains why it is slower than
`slices.SortFunc` with `cmp.Compare` and faster with a branch-free comparator.

## Fresh vs repeated small inputs

On 1,000 random ints, `slices.Sort` is 4.5x faster (Intel) or 3.6x faster
(M1) on a repeated input than on fresh ones, while blqsort gains less
(`BenchmarkCrossover`). With a repeated input the two look even up to about
1,000 elements; with fresh inputs blqsort is ahead at every size measured.
Above roughly 10K-30K elements, repeated and fresh inputs give the same
results.
