#!/bin/bash
# Tools/codegen-gates on a hand-written object (no package build: --object): passing and failing require/forbid rows,
# a pattern that matches nothing (a stale gate fails), --filter, and malformed rows and arguments (exit 2).
here="$(cd "$(dirname "$0")" && pwd)"
gates="$here/../codegen-gates"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-codegen-gates.XXXXXX")"
trap 'rm -rf "$work"' EXIT
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }

# _vector_add: a 128-bit loop; _scalar_call: a scalar loop that calls.
cat > "$work/cases.s" <<'EOF'
    .text
    .p2align 2
    .globl _vector_add
_vector_add:
Lva_head:
    ldr q0, [x0], #16
    ldr q1, [x1], #16
    add.16b v0, v0, v1
    str q0, [x2], #16
    subs x3, x3, #1
    b.ne Lva_head
    ret

    .globl _scalar_call
_scalar_call:
Lsc_head:
    ldr x2, [x0], #8
    bl _external_helper
    subs x3, x3, #1
    b.ne Lsc_head
    ret
EOF
xcrun clang -c -arch arm64 -o "$work/cases.o" "$work/cases.s" || { echo "FAIL: couldn't assemble cases.s"; exit 1; }
mkdir -p "$work/pkg"
tab=$'\t'
cat > "$work/pkg/codegen-gates.tsv" <<EOF
# target${tab}pattern${tab}require${tab}forbid${tab}reason
T${tab}^_vector_add\$${tab}vector128,add.16b,str${tab}bl${tab}vector adds
T${tab}^_scalar_call\$${tab}-${tab}blr${tab}no indirect calls

EOF
out="$("$gates" "$work/pkg" --object "T=$work/cases.o" 2> /dev/null)"
rc=$?
check "passing gates: exit" "$rc" 0
check "passing gates: lines" "$out" "ok${tab}T${tab}^_vector_add\$${tab}vector adds
ok${tab}T${tab}^_scalar_call\$${tab}no indirect calls"

cat >> "$work/pkg/codegen-gates.tsv" <<EOF
T${tab}^_scalar_call\$${tab}add.16b${tab}-${tab}wants a vector loop
T${tab}^_vector_add\$${tab}-${tab}str${tab}forbids its store
T${tab}^_missing\$${tab}ldr${tab}-${tab}stale
EOF
out="$("$gates" "$work/pkg" --object "T=$work/cases.o" 2> "$work/err")"
rc=$?
check "failing gates: exit" "$rc" 1
check "failing gates: statuses" "$(cut -f1 <<< "$out" | tr '\n' ' ')" "ok ok FAIL FAIL FAIL "
grep -q "Tools/loops exit" "$work/err"
check "failing gates: loops' lines on stderr" "$?" 0

out="$("$gates" "$work/pkg" --object "T=$work/cases.o" --filter 'vector adds' 2> /dev/null)"
rc=$?
check "--filter: one row" "$(wc -l <<< "$out" | tr -d ' ')" 1
check "--filter: the passing row's exit" "$rc" 0

"$gates" "$work/pkg" --object "T=$work/cases.o" --filter 'nothing-matches' > /dev/null 2>&1
check "--filter matching nothing" "$?" 2
printf 'T\t^_vector_add$\t-\t-\tno check\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/cases.o" > /dev/null 2>&1
check "a row with no require or forbid" "$?" 2
printf 'T\t^_vector_add$\tstr\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/cases.o" > /dev/null 2>&1
check "a row of three fields" "$?" 2
"$gates" "$work/nowhere" > /dev/null 2>&1
check "no package directory" "$?" 2
"$gates" "$work/pkg" --object "T" > /dev/null 2>&1
check "--object without =" "$?" 2
"$gates" > /dev/null 2>&1
check "no arguments" "$?" 2
"$gates" --help > /dev/null 2>&1
check "--help" "$?" 0

# Forbid only: every loop, outer ones too. _nested's inner loop is clean; its outer loop calls.
cat > "$work/nested.s" <<'EOF2'
    .text
    .p2align 2
    .globl _nested
_nested:
Ln_outer:
    mov x4, #4
Ln_inner:
    ldr x2, [x0], #8
    subs x4, x4, #1
    b.ne Ln_inner
    blr x5
    subs x3, x3, #1
    b.ne Ln_outer
    ret
EOF2
xcrun clang -c -arch arm64 -o "$work/nested.o" "$work/nested.s" || { echo "FAIL: couldn't assemble nested.s"; exit 1; }
printf 'T\t^_nested$\t-\tblr\touter loop calls\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/nested.o" > /dev/null 2>&1
check "forbid only: a call in the outer loop fails" "$?" 1
printf 'T\t^_nested$\t-\tbl\tno direct calls\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/nested.o" > /dev/null 2>&1
check "forbid only: bl doesn't match blr" "$?" 0
printf 'T\t^_nested$\tldr\tblr\tinnermost rule\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/nested.o" > /dev/null 2>&1
check "with a require: the innermost loop's rule" "$?" 0

# The sixth field, forbid-operand: _spilling's inner loop reloads from the stack; _outer_reload's inner loop doesn't, its
# outer loop does.
cat > "$work/spill.s" <<'EOF3'
    .text
    .p2align 2
    .globl _spilling
_spilling:
Ls_head:
    ldr q0, [sp, #0x40]
    ldr q1, [x0], #16
    eor.16b v0, v0, v1
    subs x3, x3, #1
    b.ne Ls_head
    ret

    .globl _outer_reload
_outer_reload:
Lo_outer:
    ldr x4, [sp, #0x10]
Lo_inner:
    ldr x2, [x0], #8
    subs x4, x4, #1
    b.ne Lo_inner
    subs x3, x3, #1
    b.ne Lo_outer
    ret
EOF3
xcrun clang -c -arch arm64 -o "$work/spill.o" "$work/spill.s" || { echo "FAIL: couldn't assemble spill.s"; exit 1; }
printf 'T\t^_spilling$\teor\t-\tno spills\t\\[sp\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/spill.o" > /dev/null 2> "$work/err"
check "forbid-operand with a require: a reload fails" "$?" 1
grep -q 'forbid-operand' "$work/err"
check "forbid-operand with a require: loops' line on stderr" "$?" 0
printf 'T\t^_spilling$\teor\t-\tno spills\t-\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/spill.o" > /dev/null 2>&1
check "a sixth field of -: none" "$?" 0
printf 'T\t^_outer_reload$\tldr\t-\tinnermost rule\t\\[sp\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/spill.o" > /dev/null 2>&1
check "forbid-operand with a require: the innermost loop's rule" "$?" 0
printf 'T\t^_outer_reload$\t-\t-\tevery loop\t\\[sp\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/spill.o" > /dev/null 2> "$work/err"
check "forbid-operand only: the outer loop's reload fails" "$?" 1
grep -q '_outer_reload loop1: 1 with operands matching' "$work/err"
check "forbid-operand only: the loop named on stderr" "$?" 0
printf 'T\t^_outer_reload$\t-\t-\tevery loop\t\\[x9\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/spill.o" > /dev/null 2>&1
check "forbid-operand only: nothing matching passes" "$?" 0
printf 'T\t^_outer_reload$\t-\tbl\tevery loop\t\\[sp\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/spill.o" > /dev/null 2>&1
check "forbid and forbid-operand: the operand still fails" "$?" 1
printf 'T\t^_nowhere$\t-\t-\tstale\t\\[sp\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/spill.o" > /dev/null 2>&1
check "forbid-operand only: a pattern matching nothing fails" "$?" 1
printf 'T\t^_spilling$\t-\t-\tbad\t[sp\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/spill.o" > /dev/null 2>&1
check "forbid-operand: not a regex" "$?" 2
printf 'T\t^_spilling$\t-\t-\tseven\t-\textra\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/spill.o" > /dev/null 2>&1
check "a row of seven fields" "$?" 2
printf 'T\t^_spilling$\t-\t-\tnothing\t-\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/spill.o" > /dev/null 2>&1
check "six fields, no check" "$?" 2

# The function kinds, `none` (Tools/calls --callee) and `nobranch` (Tools/calls --branches): _checked calls a bounds
# check and branches on a borrow (`b.lo`); _flat calls nothing and has one `cbz`; _straight has no branch or call.
cat > "$work/functions.s" <<'EOF4'
    .text
    .p2align 2
    .globl _checked
_checked:
    subs x2, x0, x1
    b.lo Lc_low
    bl _check_index
Lc_low:
    ret

    .globl _flat
_flat:
    cbz x0, Lf_zero
    add x0, x0, x1
Lf_zero:
    ret

    .globl _straight
_straight:
    add x0, x0, x1
    ret
EOF4
xcrun clang -c -arch arm64 -o "$work/functions.o" "$work/functions.s" || { echo "FAIL: couldn't assemble functions.s"; exit 1; }
printf 'T\t^_checked$\tnone\t_check_index|swift_once\tno bounds checks\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/functions.o" > /dev/null 2> "$work/err"
check "none: a matching call fails" "$?" 1
grep -q '_check_index' "$work/err"
check "none: the call on stderr" "$?" 0
printf 'T\t^_(flat|straight)$\tnone\t_check_index\tno bounds checks\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/functions.o" > /dev/null 2>&1
check "none: functions without the call pass" "$?" 0
printf 'T\t^_checked$\tnone\tswift_allocObject\tno allocations\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/functions.o" > /dev/null 2>&1
check "none: other calls pass" "$?" 0
printf 'T\t^_nowhere$\tnone\t_check_index\tstale\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/functions.o" > /dev/null 2>&1
check "none: a pattern matching no function fails" "$?" 1
printf 'T\t^_checked$\tnobranch\tb\\.(lo|hs)\tno borrow tests\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/functions.o" > /dev/null 2> "$work/err"
check "nobranch: a forbidden branch fails" "$?" 1
grep -q 'b\.lo' "$work/err"
check "nobranch: the branch on stderr" "$?" 0
printf 'T\t^_flat$\tnobranch\tb\\.(lo|hs)\tno borrow tests\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/functions.o" > /dev/null 2>&1
check "nobranch: other branches pass" "$?" 0
printf 'T\t^_flat$\tnobranch\tcb\tanchored\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/functions.o" > /dev/null 2>&1
check "nobranch: the regex is anchored (cb doesn't match cbz)" "$?" 0
printf 'T\t^_flat$\tnobranch\tcbn?z\tno zero tests\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/functions.o" > /dev/null 2>&1
check "nobranch: cbz forbidden fails" "$?" 1
printf 'T\t^_straight$\tnobranch\tb\\..*\tno branches\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/functions.o" > /dev/null 2>&1
check "nobranch: a function without branches passes" "$?" 0
printf 'T\t^_nowhere$\tnobranch\tb\\.lo\tstale\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/functions.o" > /dev/null 2>&1
check "nobranch: a pattern matching no function fails" "$?" 1
# `shared`: a generic function with copies for two types, and one that's only called through `any` of a protocol.
cat > "$work/generic.swift" <<'SWIFT'
public protocol Step { func next(_ x: Int) -> Int }
struct Up: Step { func next(_ x: Int) -> Int { x &* 3 ^ 5 } }
struct Down: Step { func next(_ x: Int) -> Int { x &* x ^ 7 } }
@inline(never) func copied<S: Step>(_ step: S, _ n: Int) -> Int { var x = n; for i in 0 ..< n { x = step.next(x ^ i) }; return x }
protocol Walker { func walk<S: Step>(_ step: S, _ n: Int) -> Int }
struct Forward: Walker { @inline(never) func walk<S: Step>(_ step: S, _ n: Int) -> Int { var x = n; for i in 0 ..< n { x = step.next(x &+ i) }; return x } }
struct Backward: Walker { func walk<S: Step>(_ step: S, _ n: Int) -> Int { step.next(n) } }
@inline(never) func walker(_ forward: Bool) -> any Walker { if forward { Forward() } else { Backward() } }
public func run(_ n: Int) -> Int { copied(Up(), n) ^ copied(Down(), n) ^ walker(n > 3).walk(Up(), n) ^ walker(n > 4).walk(Down(), n) }
SWIFT
xcrun swiftc -O -parse-as-library -module-name Generic -c "$work/generic.swift" -o "$work/generic.o" || exit 1
printf 'T\t^(specialized )?copied<\tshared\t.*\tone copy\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/generic.o" > /dev/null 2> "$work/err"
check "shared: copies for types fail" "$?" 1
check "shared: the types on stderr" "$(grep -cE 'for Generic\.(Up|Down)$' "$work/err")" 2
printf 'T\t^(specialized )?copied<\tshared\tSideways\tnone for this type\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/generic.o" > /dev/null 2>&1
check "shared: copies for other types pass" "$?" 0
printf 'T\tForward\.walk<\tshared\t.*\tone copy\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/generic.o" > /dev/null 2>&1
check "shared: a function called through any passes" "$?" 0
printf 'T\tSideways\.walk<\tshared\t.*\tstale\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/generic.o" > /dev/null 2>&1
check "shared: a pattern matching no function fails" "$?" 1
# --program: a `shared` row in a finished program too, by its symbols or its dSYM's.
{ cat "$work/generic.swift"; echo 'print(run(CommandLine.arguments.count))'; } > "$work/main.swift"
(cd "$work" && xcrun swiftc -O -g -module-name Generic main.swift -o program && dsymutil program -o program.dSYM 2> /dev/null && strip -o stripped program 2> /dev/null) || exit 1
printf 'T\tForward\.walk<\tshared\t.*\tone copy\nT\t^nothing$\tnone\tx\tnot about programs\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --programs-only --program "$work/program" > "$work/out" 2>&1
check "--programs-only: passes, only the shared row, nothing built" "$? $(grep -c . "$work/out") $(grep -c 'in program: one copy' "$work/out")" "0 1 1"
printf 'T\t^(specialized )?copied<\tshared\t.*\tone copy\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --programs-only --program "$work/program.dSYM/Contents/Resources/DWARF/program" > /dev/null 2>&1
check "--program: copies fail, by the dSYM" "$?" 1
printf 'T\tSideways\.walk<\tshared\t.*\tnot in it\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --programs-only --program "$work/program" > /dev/null 2>&1
check "--program: one without the function passes" "$?" 0
"$gates" "$work/pkg" --programs-only --program "$work/stripped" > /dev/null 2>&1
check "--program: a stripped one can't be judged" "$?" 1
"$gates" "$work/pkg" --programs-only > /dev/null 2>&1
check "--programs-only without a program" "$?" 2
# --dependencies: a package without gates, one it uses that has them, and one that that one uses.
mkdir -p "$work/app" "$work/middle" "$work/leaf"
printf 'let package = Package(name: "app", dependencies: [.package(path: "../middle")])\n' > "$work/app/Package.swift"
printf 'let package = Package(name: "middle", dependencies: [\n    // .package(path: "../gone"),\n    .package(name: "leaf", path: "../leaf"),\n])\n' > "$work/middle/Package.swift"
printf 'let package = Package(name: "leaf", dependencies: [.package(url: "https://example.com/x", from: "1.0.0")])\n' > "$work/leaf/Package.swift"
printf 'M\tForward\.walk<\tshared\t.*\tof the middle\n' > "$work/middle/codegen-gates.tsv"
printf 'L\t^(specialized )?copied<\tshared\tSideways\tof the leaf\n' > "$work/leaf/codegen-gates.tsv"
"$gates" "$work/app" --dependencies --programs-only --program "$work/program" > "$work/out" 2>&1
check "--dependencies: all of them, in order" "$? $(cut -f1,2 "$work/out" | tr '\t\n' '  ')" "0 ok M ok L "
printf 'L\t^(specialized )?copied<\tshared\t.*\tof the leaf\n' > "$work/leaf/codegen-gates.tsv"
"$gates" "$work/app" --dependencies --programs-only --program "$work/program" > "$work/out" 2> /dev/null
check "--dependencies: one failure fails" "$? $(cut -f1,2 "$work/out" | tr '\t\n' '  ')" "1 ok M FAIL L "
rm "$work/leaf/Package.swift" "$work/leaf/codegen-gates.tsv" && rmdir "$work/leaf"
"$gates" "$work/app" --dependencies --programs-only --program "$work/program" > /dev/null 2>&1
check "--dependencies: a missing package isn't passed over" "$?" 2
printf 'T\t^_flat$\tnobranch\t-\tno regex\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/functions.o" > /dev/null 2>&1
check "nobranch without a regex: malformed" "$?" 2
printf 'T\t^_flat$\tnone\t(\tbad\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/functions.o" > /dev/null 2>&1
check "none with a bad regex: malformed" "$?" 2
printf 'T\t^_flat$\tnone\tx\tbad\t\\[sp\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/functions.o" > /dev/null 2>&1
check "none with a forbid-operand: malformed" "$?" 2
printf 'T\t^_checked$\tnone\t_check_index\tcall\nT\t^_flat$\tnobranch\tcbz\tbranch\nT\t^_vector_add$\tvector128\tbl\tloop\n' > "$work/pkg/codegen-gates.tsv"
out="$("$gates" "$work/pkg" --object "T=$work/functions.o" 2> /dev/null)"
check "mixed kinds: statuses in file order" "$(cut -f1 <<< "$out" | tr '\n' ' ')" "FAIL FAIL FAIL "

# An empty field counts as `-`, in its place: with an empty require, the forbid isn't read as one.
printf 'T\t^_vector_add$\t\tstr\tforbids its store\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/cases.o" > /dev/null 2>&1
check "an empty require: the forbid is a forbid" "$?" 1
printf 'T\t^_vector_add$\tstr\t\t\t\\[sp\n' > "$work/pkg/codegen-gates.tsv"
out="$("$gates" "$work/pkg" --object "T=$work/cases.o" 2> /dev/null)"
check "an empty forbid and reason, with a forbid-operand" "$?/$out" "0/ok${tab}T${tab}^_vector_add\$${tab}-"
printf 'T\t^_vector_add$\t\t\tno check\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/cases.o" > /dev/null 2>&1
check "an empty require and forbid: no check" "$?" 2
printf 'T\t\tstr\t-\tno pattern\n' > "$work/pkg/codegen-gates.tsv"
"$gates" "$work/pkg" --object "T=$work/cases.o" > /dev/null 2>&1
check "an empty pattern" "$?" 2

# More rows than workers, of two targets by turns, every third failing: the lines and the notes in the file's order. A
# stand-in `swift` "builds" the targets: each once, one after the other.
mkdir -p "$work/bin" "$work/two"
touch "$work/two/Package.swift"
{
    echo '#!/bin/bash'
    echo 'target="${@: -1}"'
    echo "echo \"start \$target\" >> '$work/builds'"
    echo "mkdir -p '$work/two/.build/release/'\"\$target.build\""
    echo "cp '$work/cases.o' '$work/two/.build/release/'\"\$target.build/cases.o\""
    echo "echo \"end \$target\" >> '$work/builds'"
} > "$work/bin/swift"
chmod +x "$work/bin/swift"
wanted='' notes=''
for row in {1..30}; do
    target=One
    [[ $((row % 2)) == 0 ]] || target=Two
    if [[ $((row % 3)) == 0 ]]; then
        printf '%s\t^_vector_add$\tstr\tldr\trow %s\n' "$target" "$row"
        wanted+="FAIL${tab}row $row"$'\n' notes+="== row $row "$'\n'
    else
        printf '%s\t^_vector_add$\tstr\tbl\trow %s\n' "$target" "$row"
        wanted+="ok${tab}row $row"$'\n'
    fi
done > "$work/two/codegen-gates.tsv"
out="$(PATH="$work/bin:$PATH" "$gates" "$work/two" 2> "$work/err")"
check "side by side: exit" "$?" 1
check "side by side: the lines in the file's order" "$(cut -f1,4 <<< "$out")" "${wanted%$'\n'}"
check "side by side: the notes in the file's order" "$(grep -o '^== row [0-9]* ' "$work/err")" "${notes%$'\n'}"
check "side by side: the count" "$(tail -1 "$work/err")" "10 gate(s) failed"
check "each target built once, one after the other" "$(tr '\n' ' ' < "$work/builds")" "start Two end Two start One end One "

# A TERM ends the rows under way too, and leaves no scratch directory. (A `loops` that waits stands in.)
mkdir -p "$work/tools/lib" "$work/tmp"
cp "$gates" "$work/tools/codegen-gates"
cp "$here/../lib/common.sh" "$here/../lib/stoppable.sh" "$work/tools/lib/"
printf '#!/bin/bash\necho $$ >> "%s/loops-running"\nexec sleep 300\n' "$work" > "$work/tools/loops"
chmod +x "$work/tools/loops"
: > "$work/loops-running"
TMPDIR="$work/tmp" "$work/tools/codegen-gates" "$work/two" --object "One=$work/cases.o" --object "Two=$work/cases.o" > /dev/null 2>&1 &
running=$!
for _ in {1..200}; do
    [[ ! -s "$work/loops-running" ]] || break
    sleep 0.05
done
kill -TERM "$running"
wait "$running" 2> /dev/null
check "TERM: status" "$?" 143
left=0
while read -r pid; do
    if kill -0 "$pid" 2> /dev/null; then
        left=$((left + 1))
        kill "$pid"
    fi
done < "$work/loops-running"
check "TERM: no row still runs" "$left" 0
check "TERM: no scratch directory" "$(ls "$work/tmp")" ""
