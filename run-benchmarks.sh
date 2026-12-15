#!/usr/bin/env bash
# Runs the careful blqsort benchmark suite and records the results and the
# environment they came from.
#
# Usage: run-benchmarks.sh [OUT_DIR]
#
#   OUT_DIR  where to write results (default:
#            ./results/<blqsort version>/<host>-<arch>)
#
# The blqsort version measured is the one go.mod requires; env.txt records
# it next to the commit of this repository.
#
# Benchmarks run single-threaded (GOMAXPROCS=1). On Linux they are pinned to
# one core with taskset: a performance core on hybrid Intel CPUs (not core
# 0), or $BLQ_PIN_CPU if set. macOS cannot pin threads to cores; that is
# recorded. Takes roughly half an hour. BLQ_ONLY=crossover,
# BLQ_ONLY=threshold or BLQ_ONLY=perf runs just that part (a few minutes),
# and records its environment in env-<part>.txt instead of env.txt.
#
# On Linux with perf, it also counts branch mispredictions for the comparator
# benchmarks (perf.csv, perf.txt) and comparator calls per element
# (compares.txt). It counts user-space events only, so it works with the
# default kernel.perf_event_paranoid=2, without root. Where perf or the
# counters aren't available, it skips that part and says why in env.txt.
#
# Laptops slow down on battery (about 20% on the Intel machine used for the
# blog post), so the script refuses to run on battery unless
# BLQ_ALLOW_BATTERY=1. env.txt records the power state and, on Linux, the
# CPU frequency settings.
#
# All environment variables this script and the tests read start with BLQ_.
#
# Works with the bash 3.2 that macOS ships.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
host=$(hostname -s)
arch=$(uname -m)
version=$(cd "$here" && go list -m -f '{{.Version}}' github.com/dlm/blqsort)
out=${1:-"$PWD/results/$version/$host-$arch"}
mkdir -p "$out"
out=$(cd "$out" && pwd)

pin=()
pinned="no (macOS cannot pin threads to cores)"
if [ "$(uname -s)" = Linux ]; then
	pinned="no (taskset not found)"
	if command -v taskset >/dev/null 2>&1; then
		cpu=${BLQ_PIN_CPU:-}
		if [ -z "$cpu" ] && [ -r /sys/devices/cpu_core/cpus ]; then
			# Hybrid Intel: performance cores are listed here, e.g. "0-3".
			# Take the last of the first range: core 0 gets more interrupts.
			cpu=$(cut -d, -f1 /sys/devices/cpu_core/cpus | awk -F- '{print $NF}')
		fi
		cpu=${cpu:-0}
		pin=(taskset -c "$cpu")
		pinned="yes, taskset -c $cpu"
	fi
fi

# power_state prints the power source and CPU power settings, one line.
power_state() {
	if [ "$(uname -s)" = Darwin ]; then
		local src lpm
		src=$(pmset -g batt | head -1 | sed -n "s/.*'\(.*\)'.*/\1/p")
		lpm=$(pmset -g | awk '/lowpowermode/ {print $2}')
		echo "${src:-unknown}, low power mode ${lpm:-unknown}"
		return
	fi
	local src=unknown f c=${cpu:-0}
	for f in /sys/class/power_supply/*; do
		[ "$(cat "$f/type" 2>/dev/null)" = Mains ] || continue
		if [ "$(cat "$f/online" 2>/dev/null)" = 1 ]; then src="AC Power"; else src="Battery Power"; fi
		break
	done
	f=/sys/devices/system/cpu/cpu$c/cpufreq
	echo "$src, governor $(cat $f/scaling_governor 2>/dev/null || echo unknown)," \
		"epp $(cat $f/energy_performance_preference 2>/dev/null || echo unknown)," \
		"platform profile $(cat /sys/firmware/acpi/platform_profile 2>/dev/null || echo unknown)"
}

power=$(power_state)
case "$power" in
"Battery Power"*)
	if [ "${BLQ_ALLOW_BATTERY:-}" != 1 ]; then
		echo "on battery ($power): plug in, or set BLQ_ALLOW_BATTERY=1" >&2
		exit 1
	fi
	;;
esac

cpu_name() {
	if [ "$(uname -s)" = Darwin ]; then
		sysctl -n machdep.cpu.brand_string
	else
		grep -m1 'model name' /proc/cpuinfo | sed 's/.*: //'
	fi
}

env=env${BLQ_ONLY:+-$BLQ_ONLY}.txt

run() { # run OUTFILE ARGS...: run the test binary, tee output to OUTFILE
	local f=$1
	shift
	echo "+ GOMAXPROCS=1 ${pin[*]+${pin[*]}} exp.test $*" | tee -a "$out/$env"
	GOMAXPROCS=1 ${pin[@]+"${pin[@]}"} "$out/exp.test" "$@" | tee "$out/$f"
}

# The comparator benchmarks whose branch mispredictions perf_counts counts:
# name, then the -test.bench pattern. All sort 1M 8-byte records.
perf_benches=(
	std-cmpCompare '^BenchmarkSpecialized$/^rec8$/^std-SortFunc$'
	std-branchfree '^BenchmarkAPI$/^rec8$/^std-SortFunc-BL$'
	blq-cmpCompare '^BenchmarkSpecialized$/^rec8$/^blq-SortFunc$'
	blq-branchfree '^BenchmarkAPI$/^rec8$/^blq-SortFunc-BL$'
)

# perf_counts counts user-space instructions, branches and branch misses for
# perf_benches with perf stat, then comparator calls per element. Each
# benchmark runs at 5 and 25 sorts, 5 times; the difference between the two
# is 20 sorts with the setup (generating the data) cancelled out. Writes
# perf.csv (one row per perf run) and perf.txt (per-element medians), or
# says in the env file why it skipped.
perf_counts() {
	local why="" pre="" suf=":u" ev
	if [ "$(uname -s)" != Linux ]; then
		why="not Linux"
	elif ! command -v perf >/dev/null 2>&1; then
		why="perf not found"
	elif [ "$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo 3)" -gt 2 ]; then
		why="kernel.perf_event_paranoid > 2"
	fi
	if [ -z "$why" ] && [ -d /sys/devices/cpu_core ]; then
		# Hybrid Intel: count on the performance cores (the pinned core).
		pre="cpu_core/" suf="/u"
	fi
	ev="${pre}instructions$suf,${pre}branches$suf,${pre}branch-misses$suf"
	if [ -z "$why" ] && ! perf stat -e "$ev" true >/dev/null 2>&1; then
		why="perf can't count $ev"
	fi
	if [ -n "$why" ]; then
		echo "branch-miss counts skipped: $why" | tee -a "$out/$env"
		return
	fi

	echo "+ GOMAXPROCS=1 perf stat -x, -e $ev ${pin[*]+${pin[*]}} exp.test -test.run '^\$' -test.bench <pattern> -test.benchtime={5,25}x, 5 times each" | tee -a "$out/$env"
	local raw i rep sorts name
	raw=$(mktemp -d)
	echo "benchmark,sorts,rep,instructions,branches,branch_misses,ns_per_op" >"$out/perf.csv"
	for rep in 1 2 3 4 5; do
		i=0
		while [ $i -lt ${#perf_benches[@]} ]; do
			name=${perf_benches[$i]}
			for sorts in 5 25; do
				GOMAXPROCS=1 perf stat -x, -o "$raw/stat" -e "$ev" ${pin[@]+"${pin[@]}"} "$out/exp.test" \
					-test.run '^$' -test.bench "${perf_benches[$((i + 1))]}" -test.benchtime=${sorts}x -test.count=1 \
					>"$raw/bench"
				# perf stat -x, lines: count,unit,event,...; keep the counts in ev order.
				echo "$name,$sorts,$rep,$(awk -F, '$1 ~ /^[0-9]+$/ {printf "%s%s", sep, $1; sep = ","}' "$raw/stat"),$(awk '/^Benchmark/ {print $3}' "$raw/bench")" >>"$out/perf.csv"
			done
			i=$((i + 2))
		done
	done
	rm -rf "$raw"

	# per_elem NAME COLUMN: the median over reps of the per-element count.
	per_elem() {
		awk -F, -v b="$1" -v c="$2" '$1 == b {v[$3, $2] = $c; r[$3] = 1}
			END {for (k in r) printf "%.2f\n", (v[k, 25] - v[k, 5]) / 20 / 1e6}' "$out/perf.csv" |
			sort -g | sed -n 3p
	}
	{
		echo "per element: (count at 25 sorts - count at 5 sorts) / 20 sorts / 1M elements, median of 5"
		printf '%-16s %12s %9s %14s\n' benchmark instructions branches branch-misses
		i=0
		while [ $i -lt ${#perf_benches[@]} ]; do
			name=${perf_benches[$i]}
			printf '%-16s %12s %9s %14s\n' "$name" "$(per_elem "$name" 4)" "$(per_elem "$name" 5)" "$(per_elem "$name" 6)"
			i=$((i + 2))
		done
	} | tee "$out/perf.txt"

	run compares.txt -test.run '^TestCountCompares$' -test.v
}

{
	echo "date:    $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	echo "host:    $host"
	echo "os:      $(uname -srm)"
	echo "cpu:     $(cpu_name)"
	echo "go:      $(go version)"
	echo "blqsort: $(cd "$here" && go list -m -f '{{.Version}}{{with .Replace}} (replaced by {{.Path}}){{end}}' github.com/dlm/blqsort)"
	echo "experiments: $(git -C "$here" describe --always --dirty --abbrev=12)"
	echo "pinned:  $pinned"
	echo "power:   $power"
	echo
	echo "commands:"
} >"$out/$env"
cat "$out/$env"

cd "$here"
echo "== correctness tests"
go test -count=1 .
go test -c -o "$out/exp.test" .

case "${BLQ_ONLY:-}" in
crossover | threshold)
	name=$(echo "$BLQ_ONLY" | awk '{print toupper(substr($0, 1, 1)) substr($0, 2)}')
	echo "== $BLQ_ONLY only"
	run "$BLQ_ONLY.txt" -test.run '^$' -test.bench "^Benchmark$name\$" -test.benchtime=1s -test.count=5
	rm -f "$out/exp.test"
	echo "done: $out"
	exit 0
	;;
perf)
	echo "== branch-miss counts only"
	perf_counts
	rm -f "$out/exp.test"
	echo "done: $out"
	exit 0
	;;
"") ;;
*)
	echo "BLQ_ONLY must be crossover, threshold or perf" >&2
	exit 2
	;;
esac

echo "== stdlib benchmark equivalents (1K-64K elements: many iterations)"
run stdlib.txt -test.run '^$' -test.bench '^BenchmarkGoStdlib$' -test.benchtime=2000x -test.count=10

echo "== libraries, input shapes, branchless pdqsort"
run bench.txt -test.run '^$' -test.bench '^(BenchmarkLibraries|BenchmarkLibraryShapes|BenchmarkContenders)$' \
	-test.benchtime=1s -test.count=5

echo "== records: comparator API, branch-free comparators, specialized sorters (1M records)"
run records.txt -test.run '^$' -test.bench '^(BenchmarkAPI|BenchmarkBranchlessCmp|BenchmarkSpecialized)$' \
	-test.benchtime=1s -test.count=5

echo "== branch-miss counts for the comparator benchmarks (Linux with perf)"
perf_counts

echo "== crossover: fresh vs repeated inputs, 100 to 100K elements"
run crossover.txt -test.run '^$' -test.bench '^BenchmarkCrossover$' -test.benchtime=1s -test.count=5

echo "== threshold: fresh inputs around blqsort's small-path switch"
run threshold.txt -test.run '^$' -test.bench '^BenchmarkThreshold$' -test.benchtime=1s -test.count=5

echo "== pattern tables"
export BLQ_PATTERNS=1 # enables the long-running pattern tables
run patterns.txt -test.run '^(TestPatternTimes|TestPatternContenders)$' -test.v

rm -f "$out/exp.test"
echo "done: $out"
