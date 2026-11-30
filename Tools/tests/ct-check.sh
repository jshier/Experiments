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
