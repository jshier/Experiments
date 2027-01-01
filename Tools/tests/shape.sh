#!/bin/bash
# Tools/shape: a busy program's cores, a sleeping one's, the summary's shares, the program's status and output.
set -u
tool="$(cd "$(dirname "$0")/.." && pwd)/shape"
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }

out="$("$tool" --period 20 -- perl -e 'my $end = time + 1; 1 while time <= $end' 2> /dev/null)"
check "exit status" "$?" 0
check "the header" "$(echo "$out" | head -1)" $'ms\tuser\tsystem\tMiB\twritten'
check "a busy loop keeps about one core" "$(echo "$out" | perl -F'\t' -lane 'print $F[1] >= 0.5 && $F[1] < 1.1 ? "ok" : "no: $F[1]" if $F[0] eq "user" && @F == 2')" ok
check "never more than a quarter of the cores" "$(echo "$out" | perl -F'\t' -lane 'print $F[1] if $F[0] eq "under a quarter"')" "100%"
check "lines every period" "$(echo "$out" | perl -F'\t' -lane '$n++ if @F == 5 && $F[0] =~ /^\d/; END { print $n > 20 ? "ok" : $n }')" ok

out="$("$tool" --summary -- /bin/sleep 0.5 2> /dev/null)"
check "asleep: nobody works" "$(echo "$out" | perl -F'\t' -lane 'print $F[1] if $F[0] eq "one core or less"')" "100%"
check "a summary only" "$(echo "$out" | wc -l | tr -d ' ')" 8

err="$("$tool" -- /bin/bash -c 'echo oops >&2; exit 3' 2>&1 > /dev/null)"
check "the program's own status" "$?" 3
check "its output when it fails" "$(echo "$err" | grep -c oops)" 1
check "its output on request" "$("$tool" --keep-output -- /bin/echo hello 2>&1 > /dev/null | grep -c hello)" 1
"$tool" -- /nonexistent/program > /dev/null 2>&1
check "a program that isn't there" "$?" 127
"$tool" > /dev/null 2>&1
check "no program is bad usage" "$?" 2
"$tool" --period 1 -- true > /dev/null 2>&1
check "a period too short is bad usage" "$?" 2
