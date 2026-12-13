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
