#!/bin/bash
# Tools/machine: its figures are the system's (compared with sysctl and sw_vers here), in the table, the one line, and the
# JSON; every row has three fields and a value; nothing that identifies the Mac or its user is printed; bad usage exits 2.
set -u
tool="$(cd "$(dirname "$0")/.." && pwd)/machine"
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }

table="$("$tool")"
check "exit status" "$?" 0
value() { printf '%s\n' "$table" | AREA="$1" ITEM="$2" perl -F'\t' -lane 'print $F[2] if $F[0] eq $ENV{AREA} && $F[1] eq $ENV{ITEM}'; }
check "every row: three fields, none empty" "$(printf '%s\n' "$table" | perl -ne 'print unless /^[^\t]+\t[^\t]+\t[^\t\n]+$/')" ""
check "the chip" "$(value machine chip)" "$(sysctl -n machdep.cpu.brand_string)"
check "the model" "$(value machine model)" "$(sysctl -n hw.model)"
check "the memory" "$(value memory installed)" "$(( $(sysctl -n hw.memsize) >> 30 )) GB"
check "macOS and its build" "$(value software macOS)" "$(sw_vers -productVersion) ($(sw_vers -buildVersion))"
check "the first level's cores" "$(value cores 'level 0' | cut -d' ' -f1)" "$(sysctl -n hw.perflevel0.physicalcpu)"
check "the levels add up to the cores" "$(value cores all | perl -ne '$sum += $1 while /(\d+)/g; END { print $sum }')" "$(sysctl -n hw.physicalcpu)"
if [[ "$(sysctl -n hw.optional.arm.FEAT_PMULL 2>/dev/null)" == 1 ]]; then
    check "a feature the CPU has" "$(value features has | perl -ne 'print "ok" if /\bPMULL\b/')" ok
fi

# (Other programs open and close some meanwhile.)
check "the kernel's UDP records" "$(value state 'UDP records' | perl -ne 'print "ok" if /^\d+ for \d+ sockets(: UDP is slow; if they are still there in a minute, restart before measuring it)?$/')" ok

line="$("$tool" --line)"
heading="$(value machine chip) ($(value cores all | tr -d ' '), $(value memory installed)), macOS $(value software macOS), Swift "
check "one line" "$(printf '%s\n' "$line" | wc -l | tr -d ' ')" 1
check "with the chip, cores, memory, and macOS" "${line:0:${#heading}}" "$heading"
check "the JSON says the same" "$("$tool" --json | jq -r '.machine.chip + "|" + .memory.installed')" "$(value machine chip)|$(value memory installed)"

serial="$(ioreg -rd1 -c IOPlatformExpertDevice | perl -ne 'print $1 if /"IOPlatformSerialNumber" = "(.*?)"/')"
uuid="$(ioreg -rd1 -c IOPlatformExpertDevice | perl -ne 'print $1 if /"IOPlatformUUID" = "(.*?)"/')"
# (The chip's name set aside: a host name can be a word of it.)
table="${table//"$(value machine chip)"/}"
for private in "$serial" "$uuid" "$(scutil --get LocalHostName 2>/dev/null)" "$(id -un)"; do
    [[ -n "$private" ]] || continue
    # Not the text itself in a failure's message.
    [[ "$table" != *"$private"* ]] || { echo "FAIL: it prints a serial number, UUID, host name, or account"; exit 1; }
done
echo "ok: nothing identifying"

"$tool" --bogus > /dev/null 2>&1
check "bad usage" "$?" 2
