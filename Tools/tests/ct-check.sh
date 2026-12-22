#!/bin/bash
# Tools/ct-check: a program whose counts are the same for every variant (with noise on top) reads `same` and exits 0; one
# whose count depends on the variant beyond the noise reads `differs` and exits 1; counts print per operation; a run that
# fails or prints no counts, and bad usage, exit 2.
set -u
tool="$(cd "$(dirname "$0")/.." && pwd)/ct-check"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-ct-check.XXXXXX")"
trap 'rm -rf "$work"' EXIT
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }

# A stand-in program: 1,000 instructions per operation over 10 operations, plus noise from 0 to 49 instructions per run
# (as a kernel's interrupts add), plus 300 per operation for variant "slow"; cycles vary freely.
cat > "$work/program" <<'EOF'
#!/bin/bash
extra=0
[[ "$1" == slow ]] && extra=3000
echo "count	instructions	$((10000 + RANDOM % 50 + extra))"
echo "count	cycles	$((RANDOM))"
echo "other output"
EOF
chmod +x "$work/program"
cat > "$work/silent" <<'EOF'
#!/bin/bash
echo "no counts here"
EOF
chmod +x "$work/silent"

out="$("$tool" --repeats 3 --per 10 --variant a --variant b -- "$work/program" {})"
check "the same counts: exit 0" "$?" 0
check "verdict same" "$(echo "$out" | perl -ne 'print $1 if /^spread\tinstructions\t[\d.]+\t[\d.]+\t(\w+)$/')" same
check "per operation" "$(echo "$out" | perl -ne 'print "ok" if /^variant\ta\tinstructions\t100[0-4]\.\d\tcycles\t/')" ok
check "only instructions compared by default" "$(echo "$out" | grep -c '^spread')" 1

out="$("$tool" --repeats 3 --per 10 --variant a --variant slow -- "$work/program" {})"
check "a count depending on the variant: exit 1" "$?" 1
check "verdict differs" "$(echo "$out" | perl -ne 'print $1 if /^spread\tinstructions\t[\d.]+\t[\d.]+\t(\w+)$/')" differs

"$tool" --repeats 2 --per 10 --tolerance 400 --variant a --variant slow -- "$work/program" {} > /dev/null
check "a tolerance above the difference: exit 0" "$?" 0

out="$("$tool" --repeats 2 --compare cycles --compare instructions --variant a --variant b -- "$work/program" {})"
check "--compare twice: two spreads" "$(echo "$out" | grep -c '^spread')" 2

# One run of "a" interrupted far more than the rest must not hide the 300-per-operation difference of "slow" (the noise
# was the widest spread, then: the spike's 2,000 made the limit 6,000).
cat > "$work/spiky" <<'EOF'
#!/bin/bash
extra=0
[[ "$1" == slow ]] && extra=3000
spike=0
if [[ "$1" == a && ! -e "$2/spiked" ]]; then touch "$2/spiked"; spike=20000; fi
echo "count	instructions	$((10000 + extra + spike))"
EOF
chmod +x "$work/spiky"
"$tool" --repeats 3 --per 10 --variant a --variant slow -- "$work/spiky" {} "$work" > /dev/null
check "a spike in one run: the difference still found, exit 1" "$?" 1

# The floor: noise 0 (every run of a variant equal) and variant b 25 instructions higher in the whole run, as kernel
# billing leaves it (Bytes' tag compare, 2026-12-21): within the default floor of 300 a run; `--floor 0` says differs.
cat > "$work/billed" <<'EOF4'
#!/bin/bash
extra=0
[[ "$1" == b ]] && extra=25
[[ "$1" == c ]] && extra=400
echo "count	instructions	$((1000000 + extra))"
EOF4
chmod +x "$work/billed"
"$tool" --repeats 3 --per 1000 --variant a --variant b -- "$work/billed" {} > /dev/null 2> "$work/err"
check "a whole-run difference within the floor: exit 0" "$?" 0
check "the floor named as the limit's term" "$(grep -c '^instructions: limit 0\.3 an operation, from floor 300 / per 1000$' "$work/err")" 1
"$tool" --repeats 3 --per 1000 --floor 0 --variant a --variant b -- "$work/billed" {} > /dev/null 2>&1
check "--floor 0: the same difference differs, exit 1" "$?" 1
"$tool" --repeats 3 --per 1000 --variant a --variant c -- "$work/billed" {} > /dev/null 2>&1
check "a whole-run difference above the floor (400): exit 1" "$?" 1
"$tool" --floor x --variant a --variant b -- "$work/billed" {} > /dev/null 2>&1
check "a bad --floor: exit 2" "$?" 2

# The runs go round the variants: billing that steps up halfway through the check (a count file shared by the runs)
# reaches both variants' minimums alike. Run variant by variant, b got every late run and read 1 an operation higher.
cat > "$work/drift" <<'EOF5'
#!/bin/bash
runs=$(($(cat "$2/runs" 2>/dev/null || echo 0) + 1))
echo "$runs" > "$2/runs"
step=0
[[ $runs -gt 4 ]] && step=10000
echo "count	instructions	$((1000000 + step))"
EOF5
chmod +x "$work/drift"
"$tool" --repeats 4 --per 10000 --floor 0 --variant a --variant b -- "$work/drift" {} "$work" > /dev/null 2>&1
check "a step in billing partway: both variants see it, exit 0" "$?" 0
rm -f "$work/runs"

"$tool" --compare instruction --variant a --variant b -- "$work/program" {} > /dev/null 2>&1
check "a compared name no run printed: exit 2" "$?" 2

"$tool" --variant a --variant b -- "$work/silent" {} > /dev/null 2>&1
check "no count lines: exit 2" "$?" 2
"$tool" --variant a --variant b -- /usr/bin/false {} > /dev/null 2>&1
check "a failing run: exit 2" "$?" 2
"$tool" --variant a -- "$work/program" {} > /dev/null 2>&1
check "one variant: exit 2" "$?" 2
"$tool" --variant a --variant b > /dev/null 2>&1
check "no PROGRAM: exit 2" "$?" 2
"$tool" --repeats x --variant a --variant b -- "$work/program" {} > /dev/null 2>&1
check "a bad --repeats: exit 2" "$?" 2

# --gates: a list of operations, each a ct-check of its own. The stand-in takes the operation first: "leaky" adds 300 per
# operation for variant "slow", "even" doesn't; "broken" fails.
cat > "$work/ops" <<'EOF2'
#!/bin/bash
op="$1" variant="$2" per="$3"
[[ "$op" == broken ]] && exit 3
extra=0
[[ "$op" == leaky && "$variant" == slow ]] && extra=$((300 * per))
echo "count	instructions	$((1000 * per + RANDOM % 50 + extra))"
EOF2
chmod +x "$work/ops"
tab=$'\t'
printf '# operation\tvariants\tper\ttolerance\neven\ta,slow\t10\nleaky\ta,slow\t10\t-\n\nloose\ta,b\t10\t400\n' > "$work/gates"
out="$("$tool" --gates "$work/gates" --repeats 3 -- "$work/ops" '{op}' {} '{per}' 2> "$work/err")"
check "gates: a row that differs: exit 1" "$?" 1
check "gates: statuses in file order" "$(cut -f1,2 <<< "$out" | tr '\n' ' ')" "ok${tab}even FAIL${tab}leaky ok${tab}loose "
check "gates: per-operation minimum and verdict" "$(echo "$out" | perl -ne 'print "ok" if /^ok\teven\t100[0-4]\.\d\t[\d.]+\t[\d.]+\tsame$/')" ok
grep -q '== leaky' "$work/err"
check "gates: the failing row's output on stderr" "$?" 0
"$tool" --gates "$work/gates" --filter '^(even|loose)$' --repeats 2 -- "$work/ops" '{op}' {} '{per}' > /dev/null 2>&1
check "gates: --filter leaves the passing rows: exit 0" "$?" 0
printf 'billed\ta,b\t1000\n' > "$work/gates-floor"
"$tool" --gates "$work/gates-floor" --repeats 2 -- "$work/billed" {} > /dev/null 2>&1
check "gates: the default floor applies: exit 0" "$?" 0
"$tool" --gates "$work/gates-floor" --repeats 2 --floor 0 -- "$work/billed" {} > /dev/null 2>&1
check "gates: --floor passes to each row: exit 1" "$?" 1
printf 'leaky\ta,slow\t10\t400\n' > "$work/gates-tolerant"
"$tool" --gates "$work/gates-tolerant" --repeats 2 -- "$work/ops" '{op}' {} '{per}' > /dev/null 2>&1
check "gates: a row's tolerance above the difference: exit 0" "$?" 0
printf 'even\ta,b\t10\nbroken\ta,b\t10\nleaky\ta,slow\t10\n' > "$work/gates-broken"
out="$("$tool" --gates "$work/gates-broken" --repeats 2 -- "$work/ops" '{op}' {} '{per}' 2> /dev/null)"
check "gates: a row that can't run: exit 2" "$?" 2
check "gates: the other rows still run" "$(cut -f1 <<< "$out" | tr '\n' ' ')" "ok FAIL FAIL "
check "gates: the broken row says error" "$(grep -c $'^FAIL\tbroken\t.*\terror$' <<< "$out")" 1
printf 'even\ta\t10\n' > "$work/gates-bad"
"$tool" --gates "$work/gates-bad" -- "$work/ops" '{op}' {} '{per}' > /dev/null 2>&1
check "gates: one variant: exit 2" "$?" 2
printf 'even\ta,b\t0\n' > "$work/gates-bad"
"$tool" --gates "$work/gates-bad" -- "$work/ops" '{op}' {} '{per}' > /dev/null 2>&1
check "gates: per of 0: exit 2" "$?" 2
printf 'even\ta,b\n' > "$work/gates-bad"
"$tool" --gates "$work/gates-bad" -- "$work/ops" '{op}' {} '{per}' > /dev/null 2>&1
check "gates: two fields: exit 2" "$?" 2
printf 'even\ta,b\t10\tx\n' > "$work/gates-bad"
"$tool" --gates "$work/gates-bad" -- "$work/ops" '{op}' {} '{per}' > /dev/null 2>&1
check "gates: a tolerance that isn't a number: exit 2" "$?" 2
"$tool" --gates "$work/gates" --filter nothing -- "$work/ops" '{op}' {} '{per}' > /dev/null 2>&1
check "gates: --filter matching nothing: exit 2" "$?" 2
"$tool" --gates "$work/gates" --variant a -- "$work/ops" '{op}' {} '{per}' > /dev/null 2>&1
check "gates: --variant beside --gates: exit 2" "$?" 2
"$tool" --gates "$work/nowhere" -- "$work/ops" '{op}' {} '{per}' > /dev/null 2>&1
check "gates: no list: exit 2" "$?" 2
"$tool" --filter even --variant a --variant b -- "$work/program" {} > /dev/null 2>&1
check "--filter without --gates: exit 2" "$?" 2

# CT_CHECK_PAD: every variant's arguments padded to one total length (the stack's layout follows it). The stand-in counts
# its arguments' and the padding's characters.
cat > "$work/lengths" <<'EOF3'
#!/bin/bash
total=${#CT_CHECK_PAD}
for argument in "$@"; do total=$((total + ${#argument})); done
echo "count	instructions	$total"
EOF3
chmod +x "$work/lengths"
"$tool" --repeats 1 --variant a --variant long-name --variant mid -- "$work/lengths" --secret {} x{}y > /dev/null 2>&1
check "arguments of different lengths padded to one" "$?" 0
