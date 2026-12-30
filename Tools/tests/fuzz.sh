#!/bin/bash
# Tools/fuzz on Fuzzing's planted targets: it finds the trap, the hang, the byte read past the input's end, and the gigabyte, each behind three
# comparisons, makes their inputs smaller, and says so with its exit status; it finds nothing where nothing is; a seed repeats; a finding replays;
# the planted ones aren't listed; nothing of a run is left. (Slow the first time: it builds Fuzzing with AddressSanitizer.)
here="$(cd "$(dirname "$0")" && pwd)"
fuzz="$here/../fuzz"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-fuzz.XXXXXX")"
trap 'rm -rf "$work"' EXIT
export FUZZ_FOLDER="$work/found"
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }

"$fuzz" --bogus > /dev/null 2>&1
check "an unknown option" "$?" 2
"$fuzz" --sanitize memory zlib > /dev/null 2>&1
check "an unknown sanitizer" "$?" 2
list="$("$fuzz" --list 2> "$work/errors")"
check "--list" "$?" 0
check "planted targets aren't listed" "$(grep -c planted <<< "$list")" 0
check "the codecs are" "$(grep -cE '^(deflate|zip|json|png)$|^zip	' <<< "$list")" 4
"$fuzz" planted-nothing > /dev/null 2>&1
check "an unknown target" "$?" 2

"$fuzz" --runs 20000 --workers 1 planted-none > "$work/none" 2>&1
check "nothing found where nothing is" "$?" 0
"$fuzz" --runs 20000 --workers 1 planted-none 2> /dev/null | cut -f 1,2,4- > "$work/again"
check "a seed repeats" "$(grep '^planted' "$work/none" | cut -f 1,2,4-)" "$(grep '^planted' "$work/again")"

# TARGET KIND: found within a minute, kept, small, and found again by --replay.
planted() {
    local out rc input
    out="$("$fuzz" --time 20 --workers 1 --crashes 3 --hang 2 --reduce 5 "$1" 2> "$work/errors")"
    rc=$?
    check "$1: exit status" "$rc" 1
    input="$(grep -oE '/.*\.input$' <<< "$out" | head -1)"
    check "$1: kind" "$(basename "$input" | sed -E 's/-[0-9a-f]+\.input$//')" "$2"
    [[ -s "$input" && -s "${input%.input}.txt" ]] || { echo "FAIL: $1: no $input"; exit 1; }
    # (A hang takes its two seconds for each try.)
    [[ "$2" == hang || "$(wc -c < "$input")" -le 12 ]] || { echo "FAIL: $1: not made smaller: $(wc -c < "$input") bytes"; exit 1; }
    "$fuzz" --hang 2 --replay "$input" > "$work/replayed" 2>&1
    check "$1: --replay finds it again" "$?" 1
    check "$1: and says what" "$(sed -n 2p "$work/replayed" | cut -f 1,2)" "$(printf '%s\t%s' "$1" "$2")"
}
planted planted-trap trap
planted planted-hang hang
planted planted-overread heap-buffer-overflow
planted planted-memory memory
check "nothing of a run is left" "$(find "$FUZZ_FOLDER" -name 'run-*' | wc -l | tr -d ' ')" 0
echo "ok"
