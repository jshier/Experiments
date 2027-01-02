#!/bin/bash
# Tools/binary-size on a small Swift program: what it adds up to, a generic function's copies, what's inlined, a stripped program with its
# dSYM, and an export table that was stripped in place.
set -u
tools="$(cd "$(dirname "$0")/.." && pwd)" work="$(mktemp -d "${TMPDIR:-/tmp}/check-binary-size.XXXXXX")"
trap 'rm -r "${work:?}"' EXIT
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }
cat > "$work/probe.swift" <<'SWIFT'
protocol Step { func next(_ x: Int) -> Int }
struct Double: Step { func next(_ x: Int) -> Int { x &* 2 } }
struct Square: Step { func next(_ x: Int) -> Int { x &* x ^ 7 } }
@inline(__always) func mix(_ x: Int) -> Int { var y = x; for shift in 1 ... 9 { y ^= y &<< shift &+ 3 }; return y }
@inline(never) func walk<S: Step>(_ step: S, _ count: Int) -> Int { var x = count; for i in 0 ..< count { x = mix(step.next(x ^ i)) }; return x }
public func exported(_ x: Int) -> Int { mix(x) }
print(walk(Double(), CommandLine.argc.hashValue), walk(Square(), 9), exported(3))
SWIFT
cd "$work" && mv probe.swift main.swift && xcrun swiftc -O -g main.swift -o probe || exit 1
text="$(size -m probe | perl -ne 'print $1 if /Section __text: (\d+)/')"
"$tools/binary-size" probe --top 0 > out 2> err || { cat err; exit 1; }
check "every view is there" "$(grep -c '^#' out)" 5
check "the sections add up to the file" "$(perl -F'\t' -lane '$in = /^# sections/ if /^#/; next if /^#/ || !$in; if ($F[3] eq "the file") { print $sum == $F[0] ? "yes" : "no: $sum" } else { $sum += $F[0] }' out)" yes
check "the functions add up to the code" "$(perl -F'\t' -lane 'if (/^#/) { $in = /^# modules/; next } $sum += $F[0] if $in; END { print $sum }' out)" "$text"
check "the generic function's two copies" "$("$tools/binary-size" probe --copies '^walk' 2> /dev/null | grep -c 'for probe\.')" 2
check "what's inlined is named" "$("$tools/binary-size" probe --by inlined --top 0 2> /dev/null | grep -c $'\tmix(_:)$')" 1
"$tools/binary-size" probe --copies nothing > /dev/null 2>&1
check "no such function: exit 1" "$?" 1
dsymutil probe -o probe.dSYM 2> /dev/null && strip probe 2> /dev/null && codesign -f -s - probe 2> /dev/null
check "a stripped program, with the dSYM beside it" "$("$tools/binary-size" probe --copies '^walk' 2> /dev/null | grep -c 'for probe\.')" 2
mv probe.dSYM other.dSYM; "$tools/binary-size" probe --by kinds > /dev/null 2>&1
check "stripped and without one: exit 2" "$?" 2
xcrun swiftc -O main.swift -o another && dsymutil another -o another.dSYM 2> /dev/null; "$tools/binary-size" probe --dsym another.dSYM --by kinds > /dev/null 2>&1
check "another build's dSYM is refused" "$?" 2
