#!/bin/bash
# BenchmarkLimit (Bytes' BytesBenchmarking): a benchmark that never ends its setup is stopped at 5 seconds, named, and fails
# its run, output silenced or not; one that ends in time isn't touched. Needs Bytes' benchmarks built in release.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(dirname "$(dirname "$here")")
program="$root/Bytes/Benchmarks/.build/release/BytesBenchmarks"
[ -x "$program" ] || { echo "skipped: no $program (swift build -c release --product BytesBenchmarks in Bytes/Benchmarks)"; exit 0; }
failed=0

# One stopped: exit 1, the message on standard error, between 4 and 8 seconds.
started=$(date +%s)
message=$(BENCHMARK_LIMIT_CHECK=1 gtimeout 30 "$program" --filter LimitCheck 2>&1 > /dev/null)
code=$?
took=$(($(date +%s) - started))
if [ "$code" = 1 ] && [[ "$message" == *"Benchmark 'LimitCheck' was still running after 5 seconds"* ]] && [ "$took" -ge 4 ] && [ "$took" -le 8 ]; then
    echo "ok: a stuck benchmark is stopped and named after $took s"
else
    echo "FAIL: a stuck benchmark: exit $code after $took s, said: $message"
    failed=1
fi

# One that's named as inherently long has the time it's given, and no more.
started=$(date +%s)
message=$(BENCHMARK_LIMIT_CHECK=7 gtimeout 30 "$program" --filter LimitCheck 2>&1 > /dev/null)
code=$?
took=$(($(date +%s) - started))
if [ "$code" = 1 ] && [[ "$message" == *"Benchmark 'LimitCheck' was still running after 7 seconds"* ]] && [ "$took" -ge 6 ] && [ "$took" -le 10 ]; then
    echo "ok: an inherently long one is stopped after the $took s it has"
else
    echo "FAIL: an inherently long benchmark: exit $code after $took s, said: $message"
    failed=1
fi

# One that ends in time, and the switch that turns the limit off.
if gtimeout 30 "$program" --filter 'Byte sum: 100 bytes' > /dev/null 2>&1; then echo "ok: a quick benchmark runs"; else echo "FAIL: a quick benchmark"; failed=1; fi
BENCHMARK_LIMIT_CHECK=1 BENCHMARK_NO_LIMIT=1 gtimeout 7 "$program" --filter LimitCheck > /dev/null 2>&1
if [ $? = 124 ]; then echo "ok: BENCHMARK_NO_LIMIT turns it off"; else echo "FAIL: BENCHMARK_NO_LIMIT"; failed=1; fi
exit $failed
