#!/bin/bash
# Tools/bench-table on baselines made here (baseline-fixture.pl), read from their files: no `swift` is run. A bad --percentile
# stops it, rows of two targets with the same benchmark name stay apart, every unit scales (K…P, ns…Ms), and values are
# those package-benchmark has, to four digits, not rounded to whole K or M as it prints them: a change is seen that rounding hides.
here="$(cd "$(dirname "$0")" && pwd)"
table="$here/../bench-table"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-bench-table.XXXXXX")"
trap 'rm -rf "$work"' EXIT
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }

mkdir -p "$work/bin" "$work/package"
printf '#!/bin/bash\ntouch "%s/swift-was-run"\nexit 1\n' "$work" > "$work/bin/swift"
chmod +x "$work/bin/swift"
export PATH="$work/bin:$PATH"
baseline() { (cd "$work/package" && perl "$here/baseline-fixture.pl" "$1"); }

hundred="$(echo {1..100})"
baseline old <<EOF2
FirstBenchmarks|Encode|instructions|1|microseconds|0|smaller|9667000x10
FirstBenchmarks|Encode|wallClock|1|microseconds|0|smaller|496400x10
SecondBenchmarks|Encode|instructions|1|kiloseconds|0|smaller|3000000000000x10
SecondBenchmarks|Encode|wallClock|1|kiloseconds|0|smaller|4000000000000x10
SecondBenchmarks|Only here|instructions|1|megaseconds|0|smaller|2000000000000000x10
SecondBenchmarks|Only here|wallClock|1|megaseconds|0|smaller|3000000000000000x10
EOF2
baseline new <<EOF2
FirstBenchmarks|Encode|instructions|1|microseconds|0|smaller|4833000x10
FirstBenchmarks|Encode|wallClock|1|microseconds|0|smaller|248000x10
SecondBenchmarks|Encode|instructions|1|kiloseconds|0|smaller|3000000000000x10
SecondBenchmarks|Encode|wallClock|1|kiloseconds|0|smaller|4000000000000x10
SecondBenchmarks|Only here|instructions|1|megaseconds|0|smaller|2000000000000000x10
SecondBenchmarks|Only here|wallClock|1|megaseconds|0|smaller|3000000000000000x10
EOF2
baseline cycles-old <<EOF2
Benchmarks|Sum|cycles|1|microseconds|0|smaller|16400x10
EOF2
baseline cycles-new <<EOF2
Benchmarks|Sum|cycles|1|microseconds|0|smaller|15600x10
EOF2
baseline spread <<EOF2
Benchmarks|Spread|mallocCountTotal|1|nanoseconds|0|smaller|$hundred
Benchmarks|Spread|throughput|1|nanoseconds|0|larger|$hundred
Benchmarks|Spread|contextSwitches|1|nanoseconds|0|smaller|0x5
Benchmarks|Spread|instructions|1|nanoseconds|0|smaller|10000 20000 30000
Benchmarks|Scaled|wallClock|1000|microseconds|0|smaller|2500000x4
Benchmarks|Scaled|cpuTotal|1000|microseconds|1000|smaller|5000000x4
Benchmarks|Scaled|throughput|1000|microseconds|0|larger|7000x4
Benchmarks|Scaled|custom:Bandwidth (MB/s):larger:plain|1|microseconds|0|larger|2500x4
Benchmarks|Scaled|custom:Requests:larger:plain|1|microseconds|0|larger|3500x4
Benchmarks|Scaled|custom:Packets:smaller:scaled|1000|microseconds|0|smaller|2500499x4
EOF2
baseline pivot <<EOF2
Benchmarks|Row one: Ours|wallClock|1|nanoseconds|0|smaller|100x3
Benchmarks|Row one: Theirs|wallClock|1|nanoseconds|0|smaller|200x3
Benchmarks|Row one: Ours|throughput|1|nanoseconds|0|larger|50x3
Benchmarks|Row one: Theirs|throughput|1|nanoseconds|0|larger|100x3
Benchmarks|Row two: Ours|wallClock|1|nanoseconds|0|smaller|300x3
EOF2

"$table" "$work/package" --percentile p42 old new > /dev/null 2>&1
check "bad --percentile: status" "$?" 2
"$table" "$work/package" --percentile > /dev/null 2>&1
check "--percentile without a value" "$?" 2

"$table" "$work/package" old new > "$work/out" 2> "$work/err"
check "status" "$?" 0
check "nothing is built" "$(test -e "$work/swift-was-run" && echo built)" ""
# pick BENCHMARK METRIC: that row, |-separated.
pick() { perl -F'\t' -ane 'BEGIN { $b = shift @ARGV; $m = shift @ARGV } chomp $F[-1]; print join("|", @F) if $F[0] eq $b && $F[1] eq $m' "$1" "$2" "$work/out"; }
check "first target's row" "$(pick 'FirstBenchmarks: Encode' Instructions)" "FirstBenchmarks: Encode|Instructions|9667000|4833000|-50.0%"
check "a time, not rounded to its unit" "$(pick 'FirstBenchmarks: Encode' 'Time (wall clock)')" "FirstBenchmarks: Encode|Time (wall clock)|496.4|248|-50.0%"
check "second target's row (T)" "$(pick 'SecondBenchmarks: Encode' Instructions)" "SecondBenchmarks: Encode|Instructions|3000000000000|3000000000000|+0.0%"
check "times in μs (ks)" "$(pick 'SecondBenchmarks: Encode' 'Time (wall clock)')" "SecondBenchmarks: Encode|Time (wall clock)|4000000000|4000000000|+0.0%"
check "a name in one target keeps its name (P)" "$(pick 'Only here' Instructions)" "Only here|Instructions|2000000000000000|2000000000000000|+0.0%"
check "times in μs (Ms)" "$(pick 'Only here' 'Time (wall clock)')" "Only here|Time (wall clock)|3000000000000|3000000000000|+0.0%"
check "rows" "$(grep -c . "$work/out")" 7

"$table" "$work/package" cycles-old cycles-new > "$work/out"
check "a change that rounding hides" "$(pick Sum Cycles)" "Sum|Cycles|16400|15600|-4.9%"

# value PERCENTILE BENCHMARK METRIC
value() { "$table" "$work/package" --percentile "$1" spread > "$work/out" && pick "$2" "$3" | cut -d'|' -f3; }
check "p0" "$(value p0 Spread 'Malloc (total)')" 1
check "p25" "$(value p25 Spread 'Malloc (total)')" 25
check "p50" "$(value p50 Spread 'Malloc (total)')" 50
check "p99" "$(value p99 Spread 'Malloc (total)')" 99
check "p100" "$(value p100 Spread 'Malloc (total)')" 100
check "where larger is better, p0 is the largest" "$(value p0 Spread 'Throughput (# / s) (#)')" 100
check "  and p90 the tenth" "$(value p90 Spread 'Throughput (# / s) (#)')" 10
check "only zeros" "$(value p50 Spread 'Context switches')" 0
check "a wide slot's highest value, four digits of it" "$(value p50 Spread Instructions)" 20020
check "  but no more than the largest" "$(value p100 Spread Instructions)" 30000
check "scaled: ns for each of 1000" "$(value p50 Scaled 'Time (wall clock)')" 2.5
check "scaled, in units of the benchmark's choice" "$(value p50 Scaled 'Time (total CPU)')" 5
check "a throughput counts its scaling factor" "$(value p50 Scaled 'Throughput (# / s)')" 7000000
check "a custom metric keeps its name" "$(value p50 Scaled 'Bandwidth (MB/s)')" 2500
check "  and isn't rounded to whole K" "$(value p50 Scaled Requests)" 3500
check "a scaled custom metric" "$(value p50 Scaled Packets)" 2500

"$table" "$work/package" --pivot Ours pivot > "$work/out"
check "--pivot: status" "$?" 0
check "--pivot: the table" "$(tr '\t' '|' < "$work/out")" "row|metric|Ours|Theirs|best other|Ours ÷ best other
Row one|Throughput (# / s) (#)|50|100|Theirs|2.00
Row one|Time (wall clock)|0.1|0.2|Theirs|0.50
Row two|Time (wall clock)|0.3|-|-|-"

"$table" "$work/package" old missing > /dev/null 2>&1
check "missing baseline" "$?" 2
echo '{"results": [' > "$work/package/.benchmarkBaselines/FirstBenchmarks/old/results.json"
"$table" "$work/package" old > /dev/null 2> "$work/err"
check "a damaged file" "$?" 2
check "  is named" "$(grep -c "FirstBenchmarks/old/results.json" "$work/err")" 1
