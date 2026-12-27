#!/bin/bash
# Tools/slim-baselines on baselines made here (baseline-fixture.pl): --check lists what would shrink, in order, over more
# files than one jq takes and past one that isn't JSON; slimming changes no number that bench-table prints, and a second
# run nothing; a histogram that would lose counts is left as it is; an option without its value is bad usage.
here="$(cd "$(dirname "$0")" && pwd)"
slim="$here/../slim-baselines"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-slim-baselines.XXXXXX")"
trap 'rm -rf "$work"' EXIT
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }

mkdir "$work/package"
saved="$work/package/.benchmarkBaselines/Benchmarks"
(cd "$work/package" && perl "$here/baseline-fixture.pl" one) <<EOF2
Benchmarks|Spread|mallocCountTotal|1|nanoseconds|0|smaller|$(echo {1..100})
Benchmarks|Spread|wallClock|1|microseconds|0|smaller|10000 20000 30000x5 2500000
Benchmarks|Spread|throughput|1|nanoseconds|0|larger|0 4000 5000x3
Benchmarks|Spread|contextSwitches|1|nanoseconds|0|smaller|0x5
EOF2
for number in {10..109}; do mkdir "$saved/copy$number" && cp "$saved/one/results.json" "$saved/copy$number/"; done
echo '{"results": [' > "$saved/copy20/results.json"

files=("$saved"/*/results.json)
"$slim" --check "${files[@]}" > "$work/out" 2> "$work/err"
check "--check with work to do" "$?" 1
check "  every file but the damaged one" "$(grep -c . "$work/out")" 100
check "  in the order given" "$(cut -f1 "$work/out")" "$(printf '%s\n' "${files[@]}" | grep -v copy20/)"
check "  the damaged one is named" "$(grep -c 'skipped .*copy20/results.json' "$work/err")" 1
check "  and the count" "$(tail -1 "$work/err")" "100 of 101 baselines can be slimmed"
rm "$saved/copy20/results.json"

table() { for percentile in p0 p25 p50 p75 p90 p99 p100; do "$here/../bench-table" "$work/package" --percentile "$percentile" one copy109; done; }
table > "$work/before"
size="$(stat -f %z "$saved/one/results.json")"
"$slim" "$work/package" > "$work/out" 2> "$work/err"
check "slimming" "$?" 0
check "  every file" "$(grep -c . "$work/out")" 100
check "  to less than a third" "$(( $(stat -f %z "$saved/one/results.json") * 3 < size ))" 1
table > "$work/after"
check "  the same numbers at every percentile" "$(cmp "$work/before" "$work/after" && grep -c . "$work/after")" 35
"$slim" --check "$work/package" > "$work/out" 2> "$work/err"
check "--check with nothing to do" "$?" 0
check "  says so" "$(cat "$work/out" "$work/err")" "0 of 100 baselines can be slimmed"

# (The largest value recorded says 10, so the slots above it would be cut, with a count in one.)
(cd "$work/package" && perl "$here/baseline-fixture.pl" damaged) <<< "Benchmarks|Cut|syscalls|1|nanoseconds|0|smaller|5 900000|max=10"
cp "$saved/damaged/results.json" "$work/copy"
"$slim" "$work/package" > "$work/out" 2> "$work/err"
check "a histogram that would lose counts: left alone" "$(cmp "$saved/damaged/results.json" "$work/copy" && ls "$saved/damaged")" "results.json"
check "  and named" "$(grep -c 'skipped .*damaged/results.json (jq failed)' "$work/err")" 1

"$slim" --min-size > /dev/null 2> "$work/err"
check "--min-size without a value" "$?" 2
check "  says so" "$(cat "$work/err")" "error: --min-size needs a value"
