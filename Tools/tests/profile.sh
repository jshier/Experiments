#!/bin/bash
# Tools/profile (Instruments; no prompt once attaching is approved): the busy function leads its thread's samples; a
# recording too short to hold a sample exits 2, never 0 with nothing printed; bad --time-limit values exit 2; the views
# from xctrace show (top functions, call tree, annotated source and disassembly) name the busy function, and --hangs
# finds an AppKit program's two stalls. About 75 s.
set -u
tool="$(cd "$(dirname "$0")/.." && pwd)/profile"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-profile.XXXXXX")"
cleanup() {
    pkill -KILL -f "$work/busy-debuggable" 2>/dev/null
    rm -rf "$work"
}
trap cleanup EXIT
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }

cat > "$work/busy.c" <<'EOF'
#include <stdlib.h>
#include <time.h>
__attribute__((noinline)) static unsigned long spin_here(double seconds) {
    unsigned long x = 1;
    double end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9 + seconds;
    while (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9 < end)
        for (int i = 0; i < 100000; i++) x = x * 6364136223846793005ul + 1;
    return x;
}
int main(int argc, char **argv) { return (int)(spin_here(argc > 1 ? atof(argv[1]) : 0.5) & 1) * 0; }
EOF
# In two steps, as SwiftPM builds: the object keeps the debug info that --source's lines come from (a one-step build
# deletes it).
xcrun clang -O1 -g -c -o "$work/busy.o" "$work/busy.c" && xcrun clang -o "$work/busy" "$work/busy.o" || exit 1

out="$("$tool" --top 1 --keep "$work/busy.trace" -- "$work/busy" 0.5 2> "$work/err")"
rc=$?
[[ $rc == 0 ]] || { echo "the tool's stderr:"; cat "$work/err"; }
check "exit status" "$rc" 0
check "the busy function leads" "$(echo "$out" | head -1 | cut -f4)" spin_here
# A recording too short for the program's own code: either no samples at all (exit 2, "no samples", nothing printed)
# or a few in dyld (shown unsymbolicated, exit 0): never a failed symbolication.
"$tool" --time-limit 1ms -- "$work/busy" 0 > "$work/out" 2> "$work/err"
rc=$?
if [[ $rc == 2 ]]; then
    check "a recording with no samples: says so, prints nothing" \
        "$(grep -c 'no samples' "$work/err")/$(wc -c < "$work/out" | tr -d ' ')" "1/0"
else
    check "a recording with samples only outside the program: exit 0, shown" \
        "$rc/$(grep -c 'own code' "$work/err")/$([[ -s "$work/out" ]] && echo printed)" "0/1/printed"
fi

# The recording read with another program's dSYM: shown unsymbolicated, with a note that names the program and says the
# dSYM may not match, and --keep still gets the recording.
printf 'int main(void) { return 0; }\n' > "$work/other.c"
xcrun clang -O1 -g -o "$work/other" "$work/other.c" || exit 1
out="$("$tool" --top 1 --trace "$work/busy.trace" --dsym "$work/other" --keep "$work/again.trace" 2> "$work/err")"
check "a mismatched dSYM: exit 0, shown" "$?/$([[ -n "$out" ]] && echo shown)" "0/shown"
check "a mismatched dSYM: the note names the program and the mismatch" "$(grep -c "other's own code.*doesn't match" "$work/err")" 1
check "a mismatched dSYM: --keep written" "$([[ -f "$work/again.trace/form.template" ]] && echo kept)" kept

# The views from xctrace show (27.3), on the kept recording: top functions, the pruned call tree, and annotated source
# and disassembly of the busy function; a --source matching nothing exits 1; bad view options exit 2 before recording.
out="$("$tool" --top 3 --top-functions --calltree 5 --source '^spin_here$' --trace "$work/busy.trace" --dsym "$work/busy" 2> "$work/err")"
rc=$?
[[ $rc == 0 ]] || { echo "the tool's stderr:"; cat "$work/err"; }
check "views: exit status" "$rc" 0
check "views: the default table under its header" "$(echo "$out" | sed -n 2p | cut -f4)" spin_here
check "--top-functions: spin_here with its total and self time" \
    "$(echo "$out" | sed -n '/^== top functions/,/^== /p' | perl -F'\t' -lane 'print "yes" if $F[4] eq "spin_here" && $F[1] > 100 && $F[3] > 100')" yes
check "--calltree: spin_here indented under main" \
    "$(echo "$out" | sed -n '/^== calltree/,/^== /p' | perl -F'\t' -lane 'print "yes" if $F[3] =~ /^( {2})+spin_here$/' | head -1)" yes
check "--source: the loop's line" "$(echo "$out" | sed -n '/^== source spin_here/,$p' | grep -c 'x \* 6364136223846793005ul')" 1
check "--source: carries a share" "$(echo "$out" | sed -n '/^== source spin_here/,$p' | grep '6364136223846793005ul' | grep -cE '[0-9.]+%')" 1
out="$("$tool" --top 1 --source spin_here --source-mode disassembly --trace "$work/busy.trace" --dsym "$work/busy" 2> /dev/null)"
check "--source-mode disassembly: weighted instructions" \
    "$(echo "$out" | sed -n '/^== source/,$p' | grep -cE '^ +[0-9]+ +[0-9.]+ m?s +[0-9.]+% +\+0x' | perl -ne 'print $_ > 0 ? "yes" : "no"')" yes
"$tool" --source '^no_such_function$' --trace "$work/busy.trace" --dsym "$work/busy" > /dev/null 2>&1
check "--source matching nothing: exit 1" "$?" 1
out="$("$tool" --top 1 --hangs --trace "$work/busy.trace" --dsym "$work/busy" 2> "$work/err")"
check "--hangs on a command-line program: exit 0, an empty table" "$?/$(echo "$out" | sed -n '/^== hangs/,$p' | grep -c .)" "0/1"
check "  and says why" "$(grep -c 'no hangs' "$work/err")" 1
for bad in "--source-mode disassembly" "--source (" "--calltree 101" "--calltree x" "--hang-threshold 100" \
    "--hangs --hang-threshold 0" "--source-mode bogus --source x"; do
    # shellcheck disable=SC2086 # Split on purpose.
    "$tool" $bad -- "$work/busy" 0 > /dev/null 2>&1
    check "bad usage $bad: exit 2" "$?" 2
done
"$tool" --hangs --hang-threshold 100 --trace "$work/busy.trace" --dsym "$work/busy" > /dev/null 2>&1
check "--hang-threshold with --trace: exit 2" "$?" 2

# A hang: an AppKit program (no window, no Dock icon) whose main thread is busy for 0.6 s and 0.3 s; with the threshold
# at 100 ms both are reported, and triage names the busy function. (A command-line program's main thread has no run
# loop for Hangs to watch.)
cat > "$work/stall.m" <<'MEOF'
#import <AppKit/AppKit.h>
#include <time.h>
__attribute__((noinline)) static unsigned long stall_main(double seconds) {
    unsigned long x = 1;
    double end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9 + seconds;
    while (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9 < end)
        for (int i = 0; i < 100000; i++) x = x * 6364136223846793005ul + 1;
    return x;
}
static volatile unsigned long sink;
int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ sink = stall_main(0.6); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ sink = stall_main(0.3); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ exit(0); });
        [NSApp run];
    }
    return 0;
}
MEOF
xcrun clang -O1 -g -fobjc-arc -c -o "$work/stall.o" "$work/stall.m" &&
    xcrun clang -framework AppKit -o "$work/stall" "$work/stall.o" || exit 1
out="$("$tool" --top 2 --hangs --hang-threshold 100 -- "$work/stall" 2> "$work/err")"
rc=$?
[[ $rc == 0 ]] || { echo "the tool's stderr:"; cat "$work/err"; }
check "--hangs: exit status" "$rc" 0
check "--hangs: the 0.6 s stall" \
    "$(echo "$out" | sed -n '/^== hangs/,/^== triage/p' | perl -F'\t' -lane 'print "yes" if $F[1] >= 550 && $F[1] < 1000' | head -1)" yes
check "--hangs: the 0.3 s one, under the default threshold" \
    "$(echo "$out" | sed -n '/^== hangs/,/^== triage/p' | perl -F'\t' -lane 'print "yes" if $F[1] >= 250 && $F[1] < 450' | head -1)" yes
check "--hangs: triage names the busy function" \
    "$(echo "$out" | sed -n '/^== triage/,$p' | grep -c stall_main | perl -ne 'print $_ > 0 ? "yes" : "no"')" yes
