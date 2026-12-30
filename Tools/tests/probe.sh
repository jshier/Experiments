#!/bin/bash
# Tools/probe: `summary` reads a saved result set's figures (the committed M3 Ultra set of 2026-12-16), prints "-" for
# the figures of a set without the core tables, and refuses a missing directory; `core units` and `core mispredict`
# measure this Mac in a few seconds and print the rows `summary` reads, as does `sys`, which leaves no files behind.
set -u
tools="$(cd "$(dirname "$0")/.." && pwd)"
tool="$tools/probe"
set_dir="$tools/probes/results/M3-Ultra-2026-12-16"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-probe.XXXXXX")"
trap 'rm -rf "$work"' EXIT
export EXPERIMENTS_TOOLS_CACHE="$work/cache"
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }
figure() { awk -F'\t' -v f="$2" -v u="$3" '$1 == f && $2 == u { print $3 }' "$1"; }

"$tool" summary "$set_dir" > "$work/summary.tsv"
check "summary exits 0" "$?" 0
s="$work/summary.tsv"
check "dispatch" "$(figure "$s" 'instructions started (dispatch)' 'per cycle')" 9.0
check "integer adds" "$(figure "$s" 'integer adds' 'per cycle')" 8.0
check "window" "$(figure "$s" 'instructions in flight (window)' instructions)" 670
check "integer rename" "$(figure "$s" 'integer rename registers (adds in flight)' instructions)" 342
check "mispredict" "$(figure "$s" 'branch mispredict' cycles)" 17.5
check "L1 cycles" "$(figure "$s" 'L1 load' cycles)" 4.0
check "L1 extent" "$(figure "$s" 'L1 load' 'working sets')" "to 128 KB"
check "L2 cycles" "$(figure "$s" 'L2 load' cycles)" 14.7-34.8
check "memory ns" "$(figure "$s" 'memory load' ns)" 119-131
check "clock" "$(figure "$s" clock GHz)" 4.05
check "the saved summary.tsv is current" "$(diff -q "$s" "$set_dir/summary.tsv" > /dev/null && echo same)" same

# A set from before the core probe: its figures are "-", the rest still read.
mkdir "$work/old"
for f in machine insn insn-clock mem-latency mem-bandwidth mem-threads; do cp "$set_dir/$f.tsv" "$work/old/"; done
"$tool" summary "$work/old" > "$work/old.tsv"
check "an old set: dispatch is -" "$(figure "$work/old.tsv" 'instructions started (dispatch)' 'per cycle')" -
check "an old set: L1 still read" "$(figure "$work/old.tsv" 'L1 load' cycles)" 4.0
check "two sets, two columns" "$("$tool" summary "$set_dir" "$work/old" | head -1 | awk -F'\t' '{ print NF }')" 4

"$tool" summary "$work/none" > "$work/out" 2> /dev/null
check "a missing directory exits 2" "$?/$(wc -c < "$work/out" | tr -d ' ')" "2/0"
"$tool" summary > /dev/null 2>&1
check "no directory exits 2" "$?" 2

# Live: the units and the mispredict penalty, quick. Every units row is a number of instructions per cycle; the
# penalty is well above the 2 cycles of a predicted branch.
"$tool" core units --quick > "$work/units.tsv" 2> /dev/null
check "core units exits 0" "$?" 0
check "core units header" "$(head -1 "$work/units.tsv" | cut -f1,2)" "$(printf 'row\tper_cycle')"
check "every units row a number" "$(sed 1d "$work/units.tsv" | cut -f2 | grep -cvE '^[0-9]+\.[0-9]+$')" 0
check "a mix row" "$(grep -c '^mix ' "$work/units.tsv")" 7
"$tool" core mispredict --quick > "$work/mis.tsv" 2> /dev/null
check "core mispredict exits 0" "$?" 0
# Every call a number, for a set that `summary` and `compare` read; and nothing left in the temporary directory.
mkdir "$work/tmp" "$work/live"
cp "$set_dir/machine.tsv" "$work/live/"
TMPDIR="$work/tmp" "$tool" sys calls --quick > "$work/live/sys-calls.tsv" 2> /dev/null
check "sys calls exits 0" "$?" 0
check "every call a number" "$(sed 1d "$work/live/sys-calls.tsv" | cut -f2 | grep -cvE '^[0-9.]+$')" 0
check "some 45 calls" "$(($(wc -l < "$work/live/sys-calls.tsv") > 40))" 1
check "nothing left" "$(find "$work/tmp" -name 'probe-sys*' | wc -l | tr -d ' ')" 0
"$tool" sys loopback --quick > "$work/live/sys-loopback.tsv" 2> /dev/null
check "sys loopback exits 0" "$?" 0
check "four kinds, all with trips" "$(sed 1d "$work/live/sys-loopback.tsv" | cut -f2 | grep -cE '^[0-9]+$')" 4
"$tool" summary "$work/live" > "$work/live.tsv"
check "summary has every figure of the system" "$(sed -n '/^macOS/,$p' "$work/live.tsv" | awk -F'\t' '$3 == "-"' | wc -l | tr -d ' ')" 0
check "compare matches the calls" "$("$tool" compare --probe '^sys-calls$' --metric '^ns$' "$work/live" "$work/live" | sed 1d | awk -F'\t' '$NF == "1.00"' | wc -l | tr -d ' ')" "$(($(wc -l < "$work/live/sys-calls.tsv") - 1))"
check "the penalty is over 5 cycles" "$(awk -F'\t' '$1 == "random (half zero)" { print ($3 > 5) ? "yes" : $3 }' "$work/mis.tsv")" yes
