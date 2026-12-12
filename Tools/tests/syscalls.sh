#!/bin/bash
# Tools/syscalls (Instruments' System Trace; no sudo, no attach prompt): a program with a known number of calls is
# counted exactly (a call every thread makes, a rarely used call that always fails), per thread and by caller;
# --call filters, --keep keeps the recording and --input reads it back, --summary counts the same, bad options exit 2,
# an interrupted tool leaves no xctrace or program behind. About 40 s (two short recordings).
set -u
tool="$(cd "$(dirname "$0")/.." && pwd)/syscalls"
work="$(mktemp -d "${TMPDIR:-/tmp}/check-syscalls.XXXXXX")"
cleanup() {
    pkill -KILL -f "$work/napper" 2>/dev/null
    rm -rf "$work"
}
trap cleanup EXIT
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; exit 1; fi; }

cat > "$work/counted.c" <<'CEOF'
// Two threads, 3000 writes to /dev/null each; the main thread makes 7 rmdirs of a path that doesn't exist.
#include <fcntl.h>
#include <pthread.h>
#include <unistd.h>
__attribute__((noinline)) void hot_writer(int fd) { for (int i = 0; i < 3000; i++) (void)write(fd, "x", 1); }
static void *run(void *p) { int fd = open("/dev/null", O_WRONLY); hot_writer(fd); close(fd); return p; }
int main(void) {
    pthread_t a, b;
    pthread_create(&a, 0, run, 0);
    pthread_create(&b, 0, run, 0);
    pthread_join(a, 0);
    pthread_join(b, 0);
    for (int i = 0; i < 7; i++) (void)rmdir("/nonexistent-syscalls-check");
    return 0;
}
CEOF
xcrun clang -O1 -g -o "$work/counted" "$work/counted.c" || exit 1
printf '#include <unistd.h>\nint main(void) { sleep(120); return 0; }\n' > "$work/napper.c"
xcrun clang -o "$work/napper" "$work/napper.c" || exit 1

out="$("$tool" --threads --callers 1 --keep "$work/kept" -- "$work/counted" 2> "$work/err")"
rc=$?
[[ $rc == 0 ]] || { echo "the tool's stderr:"; cat "$work/err"; }
check "exit status" "$rc" 0
check "--keep wrote the recording" "$([[ -d "$work/kept/syscalls.trace" ]] && echo yes || echo no)" yes
col() { echo "$out" | sed -n "/^== $1/,/^== /p" | grep -E "^$2"$'\t' | cut -f"$3"; } # SECTION ROWPREFIX COLUMN
check "6000 writes, none dropped" "$(col syscalls write 2)" 6000
check "7 rmdirs" "$(col syscalls rmdir 2)" 7
check "all 7 failed" "$(col syscalls rmdir 6)" 7
check "no write failed" "$(col syscalls write 6)" 0
check "most frequent first" "$(echo "$out" | sed -n 3p | cut -f1)" write
check "a total row" "$(echo "$out" | grep -c '^total'$'\t')" 1
check "two threads wrote 3000 each" "$(echo "$out" | sed -n '/^== threads/,/^== callers/p' | grep -E $'\twrite\t3000\t' | grep -c .)" 2
check "the caller is hot_writer" "$(col callers write 3)" hot_writer
check "in the program's own binary" "$(col callers write 4)" counted

again="$("$tool" --call '^rmdir$' --input "$work/kept/syscalls.trace" 2> /dev/null)"
check "--input and --call: header, one row, the total" "$(echo "$again" | grep -c .)" 3
check "--input's count" "$(echo "$again" | sed -n 2p | cut -f1,2)" "$(printf 'rmdir\t7')"
"$tool" --call '^no_such_call$' --input "$work/kept/syscalls.trace" > /dev/null 2>&1
check "--call matching nothing exits 1" "$?" 1

# --summary (xctrace show's per-syscall summary) counts what the export counts, with min ≤ avg ≤ max.
out="$("$tool" --summary --threads --input "$work/kept/syscalls.trace" 2> "$work/err")"
rc=$?
[[ $rc == 0 ]] || { echo "the tool's stderr:"; cat "$work/err"; }
check "--summary: exit status" "$rc" 0
check "--summary: 6000 writes" "$(col syscalls write 2)" 6000
check "--summary: 7 rmdirs" "$(col syscalls rmdir 2)" 7
check "--summary: min ≤ avg ≤ max" "$(col syscalls write 4-6 | perl -F'\t' -lane 'print $F[0] <= $F[1] && $F[1] <= $F[2] ? "yes" : "no"')" yes
check "--summary: two threads wrote 3000 each" "$(echo "$out" | sed -n '/^== threads/,$p' | grep -E $'\twrite\t3000\t' | grep -c .)" 2
check "--summary: the same total as the export" "$(col syscalls total 2)" \
    "$("$tool" --input "$work/kept/syscalls.trace" 2> /dev/null | grep '^total'$'\t' | cut -f2)"
"$tool" --summary --callers 1 --input "$work/kept/syscalls.trace" > /dev/null 2>&1
check "--summary with --callers: exit 2" "$?" 2
"$tool" --summary --call '^no_such_call$' --input "$work/kept/syscalls.trace" > /dev/null 2>&1
check "--summary, --call matching nothing: exit 1" "$?" 1

for bad in "--callers x" "--call (" "--time-limit 0" "--duration 5s" "--all-processes"; do
    # shellcheck disable=SC2086 # Split on purpose.
    "$tool" $bad -- "$work/counted" > /dev/null 2>&1
    check "$bad exits 2" "$?" 2
done
"$tool" --input "$work/nothing.trace" > /dev/null 2>&1
check "--input of a missing recording exits 2" "$?" 2

"$tool" --timeout 100 -- "$work/napper" > /dev/null 2>&1 &
recorder=$!
for ((i = 0; i < 40; i++)); do
    pgrep -f "^$work/napper" > /dev/null && break
    sleep 0.5
done
kill -TERM "$recorder"
wait "$recorder"
check "interrupted by TERM: exit 143" "$?" 143
sleep 1
pgrep -f "$work/napper" > /dev/null
check "interrupted: the program was stopped" "$?" 1
check "interrupted: no xctrace left for it" "$(pgrep -fl xctrace | grep -c "$work")" 0
