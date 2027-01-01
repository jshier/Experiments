#!/bin/bash
# Tools/compare-runs: one line per command in the order given, eight fields, the rounds counted; the order rotates (a
# command logs its turn); a failing command exits 1 with its output on stderr; bad usage exits 2.
set -u
tool="$(cd "$(dirname "$0")/.." && pwd)/compare-runs"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-compare-runs.XXXXXX")"
trap 'rm -rf "$work"' EXIT
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }

out="$("$tool" --rounds 3 "first=echo a >> $work/order" "second=echo b >> $work/order; /bin/sleep 0.05" 2> /dev/null)"
check "exit status" "$?" 0
check "two lines, in the order given" "$(echo "$out" | cut -f1 | tr '\n' ' ')" "first second "
check "eight fields, three rounds" "$(echo "$out" | perl -ne '@f = split /\t/; print scalar(@f), "/$f[1] "')" "8/3 8/3 "
check "times, counts, memory in their units" "$(echo "$out" | perl -ne 'print "ok\n" if /^\w+\t3\t[\d.]+ s\t[\d.]+ s\t[\d.]+ s\t[\d.]+ [MG]\t[\d.]+ [MG]\t[\d.]+ MiB$/' | wc -l | tr -d ' ')" 2
check "the sleeping command's wall time" "$(echo "$out" | perl -ne 'print((split /\t/)[2] >= 0.05 ? "ok" : "short") if /^second/')" ok
check "the order rotates each round" "$(tr -d '\n' < "$work/order")" "abbaab"

"$tool" "bad=echo oops; exit 3" > /dev/null 2> "$work/err"
check "a failing command exits 1" "$?" 1
check "with its output" "$(grep -c oops "$work/err")" 1
"$tool" nonsense > /dev/null 2>&1
check "an argument without NAME= is bad usage" "$?" 2
"$tool" --rounds 0 "a=true" > /dev/null 2>&1
check "zero rounds is bad usage" "$?" 2
"$tool" > /dev/null 2>&1
check "no commands is bad usage" "$?" 2

# A folder made anew for every run, which is gone afterwards; never one that was there.
"$tool" --rounds 2 --settle 0 --fresh "$work/tree" "a=ls $work/tree >> $work/seen; mkdir -p $work/tree/a/b/c/d; touch $work/tree/a/b/c/d/f; chmod 500 $work/tree/a/b/c/d; touch $work/tree/locked; chflags uchg $work/tree/locked" \
    "b=ls $work/tree >> $work/seen; touch $work/tree/x" > /dev/null 2>&1
check "--fresh runs" "$?" 0
check "every run found the folder empty" "$(wc -c < "$work/seen" | tr -d ' ')" 0
check "and it's gone at the end" "$([[ -e "$work/tree" ]] && echo there || echo gone)" gone
mkdir "$work/mine"; touch "$work/mine/keep"
"$tool" --fresh "$work/mine" "a=true" > /dev/null 2>&1
check "a folder that was there is refused" "$?" 2
check "and left alone" "$(ls "$work/mine")" keep
