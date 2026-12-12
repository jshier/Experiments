# Tests that fail only under load: diagnosis and plan (2026-12-11)

Machine: Apple M3 Ultra (24P+8E), macOS 27.2.1, Swift 6.4.4, Xcode 27.3. Probes and logs:
`~/Scratch/timing-tests.noindex` (deleted at the end).

## Verdict

Both are **(b): a test's timing assumption that load breaks**. No library code blocks a cooperative thread, loses a
wake-up, or deadlocks: every delayed test finished, and finished without the gate it was waiting for, once
it got threads again. In both cases the delay is the cooperative pool: the test's own tasks (and Swift Testing's
time-limit machinery) queue behind other tests' work.

## 1. BytesCompression: `BlockDecoderStopTests`, `BlockDecoderTailTests`, `ParallelStreamSourceTests`, `StreamBlockSourceTests`

**Mechanism.** `.timeLimit` runs the test body and a `Task.sleep(for: limit)` as two children of one task group. Both,
and the test's own tasks (decoders, consumer, upstream), are jobs on Swift's cooperative pool (about 24 threads
here), which is FIFO per priority. A full debug run fills the pool with synchronous test bodies for minutes (their
`Test … started` events at once, then 130–230 s until trivial tests report). A test case that has started and
then suspends waits for that backlog: its next job, and the time-limit group's resumption after the body ends,
come after jobs queued for minutes. The limit's timer keeps running meanwhile, fires at 60 s, and its handler
records "Time limit was exceeded" and cancels the body. The engine then does what it should on cancellation
(`.engine(.cancelled)`), which fails the expectations.

**Evidence.**
- `sample` of the full suite at 67 s (log in scratch): all 23 `com.apple.root.default-qos.cooperative` threads
  ran synchronous test bodies (`LZMADecoderTests.decodesRawLZMA()`, `DecompressorTests.streams()`, …); no thread was
  in BytesCompressionAsync or BytesAsync code, no thread was waiting on a lock, semaphore, or sleep (one
  `__psynch_mutexwait` sample in 578), and no `swift_once` was contended.
- The library's waits are all `Mutex` state plus a continuation (`BytesAsync.wait(in:)`); grep finds no semaphore,
  condition, `usleep`, or synchronous wait in BytesCompressionAsync or BytesAsync. The only blocking waits on the pool
  are the tests' own (`Gate.wait()`'s `usleep` loop, `MemoryStage`'s failing-verify `usleep`), each bounded and not
  behind any other task.
- **Stress reproduction**: a temporary test that, 0.5 s into the run, blocks 48 pool threads for 75 s
  (`usleep` in child tasks, as a full run's synchronous tests occupy them), with the four suites
  (`--filter 'BlockDecoderStopTests|ParallelStreamSourceTests|BlockDecoderTailTests|ZZPoolHogStress'`): **289
  issues, 87 "Time limit was exceeded: 60.000 seconds"**, across 19 tests (every test in flight when the pool filled),
  the rest of the tests passing once it freed. `StreamBlockSourceTests.cancellationStopsIt` the same way. Alone the
  suites pass in 1.8 s; with 48 `yes` processes (CPU load, an idle pool) also 2.0 s: CPU load alone doesn't do it,
  pool occupancy does.

**Fix (test support, no library change).** A `TestScoping` trait in BytesTesting, `.ownThreads(timeLimit:)`, replacing
`.timeLimit` on the async tests of the parallel engines:
- each test case runs under `withTaskExecutorPreference` on a `TaskExecutor` with threads of its own (8 by default,
  made per test case, stopped after it), so its child tasks (decoders, upstream, consumer, stoppers) and resumptions
  never queue behind other tests' pool work;
- its time limit is a child task on the same threads (a `Task.sleep` racing the body in a group), so it counts the
  test's own time and stays a hang detector; past it, an issue is recorded and the body cancelled, as `.timeLimit`
  does;
- unstructured `Task { }`s don't inherit an executor preference: the cancellation tests that use one to cancel only
  the consumer get `Task(executorPreference: OwnThreads.executor)`;
- **amended after the first run and the review**: `Task.sleep` wakes through a job on the global pool, whatever the
  task's executor preference (Swift 6.4 has no scheduling task executor). Under the hog, on the test's own threads: a
  continuation resumed from a private serial queue's `asyncAfter` came back in 6 ms; `Task.sleep(5 ms)` in 73.5 s;
  `DispatchQueue.global().asyncAfter` also 73.5 s (the global queue at the same QoS got no thread while the pool's
  were blocked). With
  the timer on `Task.sleep`, 22 tests still exceeded the limit (the timer and the tests' 2 ms–100 ms pacing sleeps woke
  late). So the trait's timer, and every sleep in the tests it covers, is `OwnThreads.sleep(for:)`: a continuation that
  a serial queue's `asyncAfter` resumes, cancellable (a `Mutex` settles timer against cancellation).

Not raised: no time limit changes value; the 100 ms pause in `cancellingInTheTailReleasesEveryBuffer` and the
50 ms one in `stopWakesAWaitingConsumer` only shape coverage (the expectations hold whichever comes first).

## 2. Disk: `LaneHazardTests.aWaitTakesFilesTheirWriterHoldsPrepared`

**Mechanism.** The test's watchdog task declares a "rescue" (the gate opened by the watchdog, not by the replacement's
progress) when the replacement isn't under way 3 s after the watchdog starts. The planner, the writers, and the
watchdog are pool tasks; in a full Disk run (and under a pool hog) the replacement's writer gets its next turn
seconds late, and the 3 s wall-clock deadline expires though nothing waits on the gate.

**Evidence.** A probe copy of the test whose watchdog does not open the gate at 3 s, but keeps waiting (up to 150 s)
for the replacement's own progress signal and records how late it came:
- full Disk debug suite with the probe: the original test failed (`replacement → small, writers → 2`, `rescues == 0`),
  and the probe saw late rounds in 6 of 7 cases, **3.1–8.3 s late, every one completing without the gate; 0 hangs**;
- with a pool hog (48 threads blocked for 20 s, 1.5 s in): the original failed in `large, early` with 1 and 2
  writers; the probe's late rounds were **exactly 20.0 s** late (the hog's length), completed without the gate, 0
  hangs.
A lost wake-up or a writer that keeps a waited-for batch would hang without the gate; none did in 2 × 56 + 56 probe
rounds.

**Fix (test only).** No wall-clock deadline: the gate opens on the ordering signals the test already has, and only
the test's time limit (a hang detector) can rescue.
- Large replacements: unchanged signal (the planner past `beginLargeFile`).
- Small replacement: the replacement's write starting (`GatedSource` opens a latch when file 2's `write` begins:
  its writer is past its wait for X), instead of polling the file every 2 ms.
- The watchdog task goes. The extraction runs inside `withTaskCancellationHandler`, whose handler opens the gate as a
  rescue: a regression (the wait lasting until the gate opens) hangs until `.ownThreads(timeLimit: .minutes(2))`
  cancels the test, which then fails with the limit's issue and `rescues == 1`. The planner's wait for
  `hasStarted` also stops on cancellation (it would spin, `Task.sleep` throwing at once).
- The test case runs on its own threads (`.ownThreads`), so the limit counts its own time.

## Proof

- Stress reproduction (pool hog) before: failing (above). After: the same command 10+ times per fixed test, zero
  issues; and for Disk the hog with `LaneHazardTests` 10 times.
- Break each fix once: run the BytesCompression stress with one test back on `.timeLimit` (fails); for Disk, revert
  `offerPrepared()`'s offer (the deadlock the test was written for) and see `aWaitTakesFilesTheirWriterHoldsPrepared`
  fail by its limit with a rescue, not hang the run.
- Full fast suites of BytesCompression then Disk under load (48 `yes` processes), twice; bulk sets
  (`BULK_TESTS=1 swift test -c release --filter BulkTests`); `swift build --build-tests` with no warnings in Bytes,
  BytesCompression, Disk, and every package that depends on BytesTesting.
- No library source changes, so no benchmarks and no plan review; the new executor (concurrency and `unsafe` code in
  test support) gets an adversarial review per AGENTS.md, run in parallel with the proof runs.

## Results

- BytesCompression stress (pool hog 48 × 75 s, the five suites): before, 289 issues (87 time limits); trait with
  `Task.sleep` (broken fix), 22 limits exceeded; after, **10 of 10 runs clean** (62 tests each).
- Disk stress (hog 48 × 20 s, `LaneHazardTests`): before, failed in 2 of 2 runs (`rescues == 0`); after, **10 of 10
  clean**. With `PreparedOffers.take` broken (never takes a batch), the test failed by its limit in `large, 1` and
  `small, 2` ("Time limit was exceeded on the test's own threads: 120 s", `disk(cancelled)`) and the run ended in 128 s.
- Full fast suites under 48 `yes` (load average 87–108), BytesCompression then Disk, twice: 549 and 203 tests, all
  passed each time (BytesCompression 227 s and 199 s; Disk 35 s and 42 s).
- Bulk sets (`BULK_TESTS=1 swift test -c release --filter BulkTests`): Disk 11 tests, BytesCompression 88, passed.
- `swift build --build-tests`, no warnings: Bytes, BytesCompression, Disk, HTTPBytes, Native7z, NativeAEA,
  NativeArchives, NativeMacEncodings, NativeRar, NativeZipArchive (every package depending on BytesTesting). No Disk or
  BytesAsync source changed, so no Nunarchiver build and no benchmarks.

## Review (adversarial, read-only, probes in scratch)

- HIGH, accepted: `Task.sleep` through the pool (the timer could fire 40 s late or against a trivial body; sleeping
  tests waited for the backlog). Confirmed by my probe too (above); fixed with `OwnThreads.sleep(for:)`.
- LOW, documented: the timer shares the threads it watches; a test blocking all of them isn't stopped. Nothing tested
  blocks more than two (the tests' `Gate`, a failing verify's `usleep`); the file's comment says to give a test more
  threads than it blocks.
- LOW, fixed: a test's trait nested in a suite's reused the suite's threads even when it asked for more; now it makes
  its own when it asks for more.
- Nits, taken: `TestThreads` plainly `Sendable` and internal; `OwnThreads.executor` is `(any TaskExecutor)?`.
- Checked sound by the reviewer: jobs neither lost nor doubled, shutdown drains, no thread leak over 300 cases, child
  tasks / `async let` / continuations / `@concurrent` and `nonisolated(nonsending)` calls all on the test's threads,
  issue attribution, nesting with `LifetimeChecks` and `.diskLifetimes`.

## Library observation (not changed)

Disk's file-system lanes run on `DispatchQueue.global(qos:)`; with the cooperative pool's threads blocked, that queue's
blocks waited as long as the pool did (73.5 s above). In the extraction itself the pool's threads compute rather than
block, and the lanes' wait for a thread is the CPU's, so nothing here hangs; it's why a Disk test's wall-clock deadline
is fragile, not a defect to fix in this pass.
