# R3 (#4), second pass: decoders sized by the work, not resources held across streams

Plan item #4 (`Writeups/Open-Work-2026-12-20.md`, row 4). The first pass's design is in
`~/Scratch/ci-stream.noindex/R3-DESIGN.md`, and its verdict ("designed, not built") is in `BytesCompression/RESULTS.md`
under "#4 (R3)". This pass measured what a parallel stream really costs per stream, on this machine and through the
real client. The cost turns out not to be the one R3 targets. Most of the per-stream mallocs and CPU belong to
**decoder tasks that never get a unit**, not to structures that a held set could reuse.

Machine: Apple M3 Ultra, 32 cores (24P + 8E), macOS 27.3, Xcode's Swift 6.4. Other agents were building at load 7–11,
so the times are medians of 40–200 streams and the malloc counts are exact. Everything ran in a COW clone
(`~/Scratch/r3-plan.noindex/`), which keeps the probe and the prototype's diff.

## Verdict

| Form | Verdict | Why, in numbers |
|---|---|---|
| **A. Decoders started by the producer, one per queued unit, up to the count** (new) | **Build** | Prototyped and measured below. A 2-unit zstd stream drops from 236 to 54 mallocs and from 662 to 349 µs CPU, with wall time 17% lower. bzip2 8 MiB drops from 207 to 80 mallocs. Large streams are unchanged. No API change, no new lifecycle, and the existing stream suites (48 tests) pass. The bulk suites haven't been run. |
| B. Internal cache of `StreamResources` (a module free list) | Don't build | Once A is in, it can remove at most about 15–20 mallocs and ≤ 10 µs per stream (`make` measures 5–17 µs in all, shape walk included). That is 3–5% of the smallest parallel stream's CPU. In exchange it would keep 50–100 MiB resident (bzip2: 4 MiB slots and 7.8 MB workspaces), carry state from one stream to the next, and put process-wide state in a library. |
| C. R3-lite (`StreamResources` passed to `make`) | Don't build | It saves what B saves and needs a caller that decodes streams one after another, and none exists (below). |
| D. Full set (`withStreamDecoders`) | Don't build | Its gain is the task mallocs, and A removes most of them (the idle ones) without generations, quiesce, or `.busy`. The first pass's objections 2–4 still hold. |
| E. Folding `make`'s structures into fewer allocations | Not now | `make` makes 21–25 mallocs in parallel (11 in order) whatever the decoder count, at about 0.1–0.3 µs each: ~10 saved mallocs is ~1–2 µs. Do it only alongside other work on those types. |

**The smallest change clearly worth it is A.** It is about 40 lines in one file.

## Review amendments and build status (2026-12-21)

The review passed form A with no blockers. Its 5,760-run stress probe found no hangs, leaks, or wrong results
(`~/Scratch/r3-review.noindex`: `measure.tsv`, `BytesCompression/Probes/R3Probe/Stress.swift`). Its amendments are
folded into the sections below:
1. the timing filter and the new 1 MiB time rows;
2. the 10-decoder allocation rows;
3. the `swift_allocBox` gate;
4. tests that fail on today's code;
5. the three tests rebuilt on bzip2's `scanChunk`;
6. bzip2 recorded only from 4 MiB up;
7. `WorkerStarts` as a piece, and `ParallelBlockDecoder` measured;
8. the allocation configuration;
9. cheaper alternatives (below);
10. the counter as a local, and `decoderCount` made `package`.

Cheaper alternatives (amendment 9), rejected:
- **Sizing decoders from the stage's size** gives no unit count. Frames and blocks compress to any size, and bzip2 has
  no index.
- **Mapping the input**, as `shape` does when the stage maps, gives exact counts only for zstd and lz4. It also walks
  frames before decoding starts, and NativeAEA's stage reads rather than maps.

Build checklist (results in `BytesCompression/RESULTS.md`, "2026-12-21: #4 second pass"):
- [x] `WorkerStarts.swift` (`StartedJobs`, `WorkerStarts`), and `ParallelStreamSource`'s producer on `run()`'s task
  starting decoders per unit
- [x] `decodersStarted` published once after the group; `decoderCount` made `package`
- [x] Tests: the invariant in `drained`, and `ParallelStreamSourceStartTests.swift`. They fail with every decoder
  started and pass now: debug (53), and release with `BULK_TESTS=1` (56)
- [x] NativeAEA (213) and NativeArchives (201) suites pass
- [x] Benchmarks: 1 MiB time rows (bzip2 4 MiB), 3 new allocation rows, all 11 `Allocations:Stream_*` thresholds
  re-taken; baselines `r3a-before`/`r3a-after`, slimmed
- [x] `Tools/codegen-gates BytesCompression` (24 ok); no `swift_allocBox` in the producer, `queue`, `startDecoder`, or
  `run`
- [x] No warnings; SwiftFormat clean
- [x] Quiet-machine interleaved timing of the `Stream source .*` rows (load 4–11 during the runs; instructions and
  mallocs recorded). Done 2026-12-21 on an idle machine (`BytesCompression/RESULTS.md`, "Quiet re-check"): the probe
  interleaved before/after/current at 32 and 10 decoders (zstd 1 MiB 227 → 186 µs, lz4 1 MiB 197 → 181, zstd 8 MiB
  405 → 358; the 8–32 MiB bzip2, zstd, lz4, xz streams within −1.7% to +1.5%), `r3a-after-quiet` for the rows, and
  `unwrap test` on the block decoder's set (913 → 883 M instructions, 279 → 253 M cycles)
- [x] `ParallelBlockDecoder`'s streaming paths adopt it, the same day. Its framed producers start a decoder per block;
  the types in `WorkerStarts.swift` are `@usableFromInline`; `ProduceFromFile` takes the group and the count.
  - On 60 small `.aea` files of PBZ in segments at 32 decoders: 912 → 883 M instructions, which is what 2 decoders
    cost.
  - Tests: `BlockDecoderStartTests.swift`.
  - NativeAEA needed no change.
- [x] The form A review's fixes:
  - push first, then start, with `capacity >= workerLimit`;
  - `@inline(__always)` push, pop, and close;
  - the benchmark setups' parallel precondition;
  - the timing comment.

  The stress probe re-ran 4,032 times with no problems. `StartedJobs.queue` stays internal (inlinable members read
  it). There is no gate row: async loops aren't machine loops.

## Measured findings

### 1. Who decodes parallel streams, and how many in a row

| Client | Uses `ParallelStreamSource` | Streams per archive |
|---|---|---|
| NativeAEA `CompressedFile` (`.xz`, `.bz2`, `.zst`, `.lz4`, `.lz`) | `make`, `CompressedFile.swift:212` | 1 |
| NativeAEA `StreamArchive` (`.tar.xz`, `.cpio.zst`, …) | `make`, `StreamArchive.swift:111` | 1 |
| NativeAEA AEA/AAR segments | `ParallelBlockDecoder` (counts known: already `min(decoders, blocks.count)`) | 1 per payload |
| Native7z, NativeZip, NativeRar, NativeStuffIt | No (their own folder/entry/stream parallelism) | — |
| NativeArchives, `unwrap`, Unwrap | Through NativeAEA's two above; several archives run **at once** through `ExpansionAdmission` (`Commands.swift:79–90, 186–210`) | 1 per archive |

- Many parallel streams occur only when one run gets many compressed files, for example `unwrap test logs/*.zst`.
  They run concurrently, never one after another on one owner. This confirms objections 2 and 3, and rules out C and D.
- **NativeAEA's stage reads its input; it doesn't map it** (`ArchiveFileStage` has no `storedBytes`), and its
  `decodeThreads` is `activeProcessorCount` (32 here). The unit count is therefore unknown (`Int.max` in `shape`) for
  `.zst` and `.lz4` read through the stage, and always unknown for `.bz2`. So `make` starts **32 decoder tasks for
  every such stream**, even one with 2 units. Only `.xz` and `.lz` (indexes) and mapped `.zst`/`.lz4` (walked up to
  the decoders) are sized today.

### 2. Per-stream cost (probe: `make` → `withDecoding` → drain, stage reading from memory as the benchmarks' does)

Median over 40 streams decoded back to back, 1 MiB pool blocks, 8 extra, consumer 2. Mallocs are exact per stream:
an interposer counts every `malloc`/`calloc`/`realloc`/`posix_memalign`/`malloc_type_*`, and the count is the
difference between 120 streams and 20.

| Stream | Units | Mode | Decoders | First block µs | Total µs | CPU µs | Mallocs |
|---|--:|---|--:|--:|--:|--:|--:|
| zstd 1 MiB (2 frames) | 2 | in order | — | 286 | 293 | 298 | 22 |
| | | parallel | 32 | 214 | 230 | 662 | 236 |
| | | parallel | 2 | 178 | 191 | 357 | 57 |
| lz4 1 MiB | 2–4 | in order | — | 211 | 218 | 225 | 20 |
| | | parallel | 32 | 195 | 211 | 543 | 205 |
| | | parallel | 2 | 180 | 193 | 277 | 52 |
| bzip2 1 MiB (smallUnits) | 2 | in order | — | 2,843 | 2,849 | 2,854 | 20 |
| | | parallel | 32 | 3,047 | 3,055 | 3,454 | 201 |
| | | parallel | 2 | 3,144 | 3,155 | 3,182 | 51 |
| zstd 8 MiB | 16 | parallel | 32 | 262 | 411 | 3,615 | 259 |
| | | parallel | 16 | 214 | 375 | 3,195 | 164 |
| bzip2 8 MiB | ~10 | parallel | 32 | 4,144 | 4,512 | 26,569 | 207 |
| | | parallel | 10 | 4,168 | 4,574 | 26,336 | 97 |
| xz 1 MiB (count known) | 2 | parallel | 32 → 2 | 3,551 | 3,557 | 6,881 | 52 |
| xz 8 MiB (count known) | 16 | parallel | 32 → 16 | 3,896 | 4,161 | 56,601 | 139 |

- **Each decoder task that gets no unit costs about 6 mallocs and 8–10 µs of CPU** (zstd 1 MiB: (236 − 57) / 30
  mallocs, (662 − 357) / 30 µs). An idle decoder never makes its codec (`ZstdDecoder()` comes after its first
  `nextJob`), so all of that is the task: its object and context, the slab for its frame once it parks, the thread
  wakeup, and its parked waiter. A discarding group of 32 tasks that park on a queue and are closed takes 46 µs of wall
  on the owner's task, against 11–14 µs for 2.
- So per-stream cost exceeds the first pass's 20–40 µs on this machine: about **300 µs of CPU and 180 mallocs** for a
  2-unit stream, roughly doubling the CPU of decoding it in order. The cause is idle tasks, not setup that could be
  reused.
- **Cold caches and page faults: none in steady state.** Minor faults per stream are 0–2, because malloc recycles
  the freed slot, pool, and workspace regions. With a 20 ms gap between streams, in-order and parallel slow down alike
  (in order 507 → 1,290 µs on a tiny xz stream), from the cores' idle states, not from anything held or not held.
- **`make` itself is 5–17 µs** for a parallel source (1–2 µs in order), shape walk included, and 21–25 mallocs
  whatever the decoder count (11 in order). Its parts, made apart 2,000 times: `LZMA2Decoder()` 0.6 µs,
  `ZstdDecoder()` 0.2 µs, `BZip2BlockDecoder()` 0.06 µs, the block pool 0.25 µs, an `AsyncQueue` 0.3 µs. This is
  the ceiling on what B, C, or E could save.
- **First block:** parallel matches or beats in order everywhere. Setup is under 1% of first-block latency, except on
  1 MiB zstd/lz4 streams (4–8%).
- **Per-unit costs dwarf per-stream ones on large streams.** Over 1–32 MiB, zstd costs 461 µs of CPU per MiB with
  32 decoders against 287 in order (334 with 8). That is a separate question from R3 (noted under Risks).

### 3. Through the real client (`/Applications/Unwrap.app/Contents/Helpers/unwrap test`, 3 rounds, `time -l`)

| Set | `--decoders` | Real s | User + sys s | Instructions |
|---|--:|--:|--:|--:|
| 100 × 1 MiB `.zst` (2 frames each) | 32 (default) | 0.05 | 0.05 + 0.04 | 840–860 M |
| | 8 | 0.04 | 0.04 + 0.01 | 729–738 M |
| | 2 | 0.04 | 0.04 + 0.01 | 703–707 M |
| 30 × 8 MiB `.zst` (16 frames each) | 32 | 0.03–0.09 | 0.08–0.09 + 0.04 | 1,246–1,335 M |
| | 16 | 0.03 | 0.08 + 0.03 | 1,213–1,215 M |

At the default, the idle decoders cost the real client about 17% of its instructions and three to four times its
system time on a folder of small `.zst` files.

### 4. Form A, prototyped (`~/Scratch/r3-plan.noindex/r3-prototype.diff`)

The same probe, 32 decoders asked for, before (§2's runs) → after:

| Stream | Mallocs | CPU µs | Total µs | First block µs |
|---|---|---|---|---|
| zstd 1 MiB | 236 → **54** | 662 → **349** | 230 → **189** | 214 → 174 |
| zstd 2 MiB | — → 70 | 1,091 → **712** | 271 → 227 | 223 → 186 |
| zstd 8 MiB | 259 → **163** | 3,615 → **2,995** | 411 → 355 | 262 → 189 |
| zstd 32 MiB | — → 291 | 14,936 → 14,339 | 980 → 987 | 399 → 383 |
| lz4 1 MiB | 205 → **63** | 543 → **318** | 211 → 183 | 195 → 169 |
| lz4 2 MiB | — → 85 | 1,037 → **685** | 328 → 306 | 223 → 191 |
| lz4 8 MiB (32 runs: stored blocks make one-block runs) | 215 → 213 | 3,603 → 3,544 | 948 → 914 | 247 → 227 |
| bzip2 1 MiB | 201 → **44** | 3,454 → **2,816** | 3,055 → 2,800 | 3,047 → 2,791 |
| bzip2 2 MiB | 202 → **50** | 6,481 → **5,591** | 3,816 → 3,467 | 3,781 → 3,439 |
| bzip2 8 MiB | 207 → **80** | 26,569 → 27,881 (noise) | 4,512 → 4,731 | 4,144 → 4,290 |
| bzip2 32 MiB | — → 206 | 125,056 → 126,859 | 7,646 → 7,633 | 4,241 → 4,300 |
| xz 1 / 8 / 32 MiB (already sized) | 52 → 51, 139 → 137, — → 250 | unchanged | unchanged | unchanged |

- Streams with more units than decoders start every decoder, as today, and their times match within the run's
  noise. bzip2's first block moved +1–3%, inside its row-to-row spread (±5% under this load); the final timing on an
  idle machine must confirm it.
- The whole `ParallelStreamSourceTests` suite with `HostileSizeTests` (48 tests in the debug build, the LZ4 file's tests among them: cancellation at every block, the trickled consumer with the
  fewest buffers, `copiersWaitForThePoolInOrder` at 2, 3, 8 and 40 decoders, damaged streams, LZ4) passes on the
  prototype in debug.

## Form A: the plan

### What changes (as built; review amendments 7 and 10 included)

- **New `BytesCompressionAsync/WorkerStarts.swift`** (amendment 7): "start a worker per queued job, up to N" as a
  small piece. `StartedJobs<Job>` wraps the `AsyncQueue`, with `pop()` and `close()` but **no push**.
  `WorkerStarts` (`~Copyable`, the producer's local) has `push(_:to:_:)`, which pushes the job and then starts worker
  `started` through a non-escaping closure, one per job up to `workerLimit` (the review's fix; the first draft started
  before pushing). A bare `jobs.push` therefore can't compile.
- **`ParallelStreamSource.run()`**: the group's body runs the **producer**, and the **emitter** becomes the child.
  Today it is the other way round, so the task count is unchanged. The body returns `starts.started`. Once the group
  has ended, `run()` publishes it once to `package let decodersStarted = Atomic<Int>(0)` (amendment 10): there is no
  `var` on the `@unchecked Sendable` class.

  ```swift
  let started = await withDiscardingTaskGroup(returning: Int.self) { group in
      group.addTask { await self.emit() }
      var starts = WorkerStarts()
      await produce(&group, &starts)
      return starts.started
  }
  decodersStarted.store(started, ordering: .relaxed)
  ```
- **`queue(_:_:_:)`** replaces all 13 `jobs.push(…)` calls in `produce`, `produceFrames`, `produceLZ4Units`, and
  `produceBZip2Matches`, which now take `inout DiscardingTaskGroup` and `inout WorkerStarts`. `startDecoder(_:_:)` holds
  the switch over `plan` that `run()` had. Each decoder task's body stays its plan's function, which keeps the frames
  within the first slab (R10a's note).
- **`decoderCount`** becomes `package` (amendment 10), because only tests read it. Its doc becomes "Decoder tasks at
  most: one starts for each unit the producer queues, up to this many".
- The file's header comment ("The tasks …") says that the producer runs on `run()`'s task and starts the decoders, and
  that the emitter is a child.
- **Not changed:** slots (`count + extraSlots` in one `RawStorage`; untouched pages cost nothing), read storage, the
  jobs queue's capacity, `make`/`parallel`/`shape`, and the budget. Mapped `.zst`/`.lz4` keep their exact counts from
  `shape`, which also size the slots.
- **Follow-up, separate and measured:** with A in place, the mapped frame-count walks in `shape` (`.zstd`'s
  `counted`, `.lz4`'s `limit`) only size slots, so they may be removable. That needs its own before/after on
  `mappedFramesCountTheDecoders`. `ParallelBlockDecoder`'s streaming paths (`.pbz` from a file it can't describe up
  front, `.upstream` PBZ in AEA segments, `.slices`; `ParallelBlockDecoder.swift:811`) are amendment 7's second
  question. The result is in `BytesCompression/RESULTS.md`, "2026-12-21: #4 second pass".

### Why it can't deadlock or hang (for the review)

- **A queued job always has a decoder.** The producer pushes, then starts a decoder, so `decodersStarted ≥ min(count,
  jobs pushed)` holds whenever `push` returns. The push can't wait for a decoder that isn't there yet: while fewer than
  `count` run, every job pushed started one, so the queue holds fewer than `count` jobs, and its capacity is at least
  that (`WorkerStarts.swift`). Today's argument (a decoder takes a slot, then a job; `count + 2` slots; the unit
  the emitter waits for always has a slot) holds with `k ≤ count` decoders, and with more slack: slots stay `count + 2`
  while only `k` decoders hold one.
- **The producer can wait on a full jobs queue** (capacity `2 × count + 2`) only after pushing at least `count` jobs.
  By then every decoder has started. This is the same as today.
- **Stop, failure, cancellation:** these paths still close `jobs`, `slots`, the pool, and the consumer's queue. A
  producer blocked in `queue`'s push gets `false` and returns, ending the body; the group then waits for the emitter
  and the started decoders, as it waited for the producer before. Cancelling `run()`'s task reaches the children as
  before. The producer still checks `finished`, and now also runs where `Task.isCancelled` is the owner's (it was a
  child's, which is the same flag).
- **No unit queued** (a producer failure on its first read): no decoder starts, and the emitter reports the failure,
  as the in-order path does. A test covers this (below).
- **Synchronous reads in the producer** (`stage.read`) now run on `run()`'s task rather than a child's. `run()` is
  already a child task under `withDecoding`, and clients that call `run()` directly give it its own task (their
  contract today: it doesn't return until the stream ends).

### Tests (`Tests/BytesCompressionTests/ParallelStreamSourceTests.swift`, `ParallelStreamSourceLZ4Tests.swift`)

All `async` tests take `@Test(.ownThreads(timeLimit: .minutes(1)))` as the hang detector, with no sleeps or
wall-clock waits. Amendments 4 and 5 replace the first draft of this list, which couldn't fail on today's code and
described three tests that couldn't be built.
- **The invariant, checked on every drained source** (`drained` → `checkDecodersStarted`): after a stream whose
  producer finished, `decodersStarted == min(decoderCount, unitsProduced)`; otherwise `≤ decoderCount`. The old code
  (the counter landed first, `== decoderCount`) fails this on every stream whose count is unknown up front: zstd and
  lz4 read, and bzip2.
- `mappedFramesCountTheDecoders` (zstd) and `lz4MappedRunsCountTheDecoders` also assert `min(decoders, 4)`, read or
  mapped.
- New `ParallelStreamSourceStartTests.swift` (an extension of `ParallelStreamSourceTests`):
  - `decodersStartPerUnit` (2, 3, 8, 32 decoders): zstd read (4 frames), bzip2 (450 KB of text at
    level 1: 4 blocks), xz (4 blocks); exact counts and bytes;
  - `decodersStartBetweenReads` (bzip2 `scanChunk` 64 and 4,096, 32 decoders): one producer read per chunk, so
    decoders start between reads and input trickles at 64; 4 started;
  - `producerFailsBeforeAnyUnit`: `failingOffset` 57 with 64-byte chunks. Each chunk is read from 7 bytes before the
    last one ended, so the second read is at 57. `shape`'s header read at 0 succeeds, and the producer's second read
    fails before any match completes a job. 0 started, the read failure delivered, every buffer
    and slot back;
  - `cancelledWhileStartingDecoders`: a stage holds the producer in its 40th 4 KiB read on a `Gate` (a blocking wait;
    `.ownThreads`' executor is inherited) after yielding to an `AsyncStream` the test awaits. The test cancels and
    opens the gate. Expect `.cancelled`, every buffer and slot back, and between 1 and 11 decoders started;
  - `shortAfterLongAndCancelled`: xz 1.2 MB at 8 decoders (8 started), then bzip2 cancelled at its first block
    (≤ 8), then 2 zstd frames (2).
- **Bulk** (`ParallelStreamSourceBulkTests`, `ParallelStreamSourceLZ4BulkTests`, `BULK_TESTS=1 swift test -c
  release`): unchanged, run once at the end.
- Clients' suites: NativeAEA's `CompressedFile`/`StreamArchive` tests and NativeArchives' compressed-file tests run
  once. They need no change.

### Benchmarks and thresholds (`Benchmarks/CompressionBenchmarks/StreamSourceBenchmarks.swift`)

- New rows, `StreamSourceFixtures.allocations` (5 iterations, ±16; amendment 8), with `allCores` decoders as NativeAEA
  asks. The comment says the count now follows the units (2–5), so the rows are portable to any Mac of 5 cores or more:
  - `Allocations:Stream_zstd_parallel_1MiB` (2 frames);
  - `Allocations:Stream_lz4_parallel_1MiB`;
  - `Allocations:Stream_bzip2_parallel_4MiB` (≈ 1.3 MB compressed, past `make`'s 1 MiB floor, 5 blocks).
  Their thresholds come from the first run after the change.
- New time rows `Stream source {xz,zstd,lz4} 1 MiB` and `bzip2 4 MiB`, parallel and in order (amendment 1). They take
  0.2–5 ms, so `timing(megabytes:)` allows up to 100 samples at 4 MiB and below.
- **The existing eight `Allocations:Stream_*_parallel_{8,32}MiB` rows run at 10 decoders, not 32** (amendment 2).
  That, not the counting tool, is why they read 117 where the probe read 259. The review measured at 10 decoders,
  before → after: zstd 120 → 108, bzip2 97 → 79 (past ±16: re-take it), xz 104 → 103, lz4 99 → 100. Re-take all eight
  from the after-run, so they hold this machine's counts. **As built** (package-benchmark, `r3a-before` →
  `r3a-after`): zstd 8 MiB 120 → 118, bzip2 8 MiB 97 → 81, xz 108 → 107, lz4 101 → 100. The 32 MiB rows each fell by
  about 1. The new rows: zstd 1 MiB 236 → 56, lz4 1 MiB 202 → 52, bzip2 4 MiB 205 → 63. All eleven thresholds were
  re-taken.
- Timings use the filter `'Stream source .*'` (amendment 1; the names are like `Stream source zstd 8 MiB: parallel`).
  Baselines are `r3a-before` (in a copy of the tree before the change) and `r3a-after`, taken with the
  `'Allocations:Stream_.*'` rows and slimmed. The machine is loaded, so instructions and mallocs are recorded; wall
  times are listed for a quiet re-check.
- bzip2 under 4 MiB doesn't apply to clients, because `make` scans only files of 1 MiB or more (amendment 6). Record
  bzip2 from 4 MiB up, from one interleaved run. The probe's −9% wall at 2 MiB didn't reproduce in the review.
- Optional client row: NativeAEA's compressed-file benchmark at 1–2 MiB `.zst`, if it has one. Otherwise record the
  `unwrap test` table in §3 again after the change, using `Tools/compare-runs` with 3 rounds.

### Codegen and allocation checks

- `swift_allocObject` can't be the gate (amendment 3): the `addTask` closures' contexts are one allocation per
  started decoder (5 sites in `startDecoder`, one per plan, as the old `run()` had them). The gate is
  `Tools/calls --target BytesCompression BytesCompressionAsync 'ParallelStreamSource.*(queue|produce|startDecoder).*'
  --callee swift_allocBox`, which must find none: `inout DiscardingTaskGroup`, `inout WorkerStarts`, and the
  non-escaping start closure must not box anything. It isn't a `codegen-gates.tsv` row, because those rows are loop
  gates. `Tools/codegen-gates BytesCompression` must still pass. **As built:** no `swift_allocBox`, with `run` included;
  5 `swift_allocObject` sites in `queue`/`startDecoder`; codegen gates 24 ok.
- Slabs (not run; the new rows' counts, 52–63 with 2–5 decoders, leave no room for extra slabs): per started decoder, count the mallocs in the new 1 MiB rows (`Tools/allocations --history`). They should
  stay about 5–6, as in today's `(236 − 57) / 30`. The emitter as a child must not need more slabs than it needs on
  `run()`'s task (the first pass's row B: about 5). If it does, split the emitter's body by plan as R10a split the
  decoders'.
- `Tools/runtime-count --break swift_task_create` on the probe over 20 streams should show `2 + units` tasks per
  stream (`run`, emitter, decoders) rather than `2 + decoders`. Tell the user to look for the attach prompt. (Not run:
  the `decodersStarted` invariant checks the same thing in every drained test without an attach.)

### Risks

- **Ramp-up on large streams:** decoders start as the producer queues units, not all before the first. The producer
  pushes faster than a decoder starts (it is a header walk), and §4's 32 MiB rows show no loss. Watch bzip2, whose
  producer scans 4 MiB chunks before its first match, for first-block latency.
- **The emitter's frame as a child task** could cost slabs (see Codegen checks).
- **Producer on the owner's task:** a client that calls `run()` and expects to do other work on that task meanwhile
  would already be wrong today (`run()` returns when the stream ends). No client does.
- **Not addressed:** per-unit CPU at high decoder counts (zstd +60% CPU per MiB at 32 decoders against in order, +16%
  at 8). That isn't per-stream cost, and measured on 2026-12-21 it isn't extra copying either: instructions are flat
  from 8 to 32 decoders while instructions per cycle fall from 3.65 to 2.87 and system time rises. Through the
  real client zstd still gains up to 32 decoders when nothing is written; what limits the count is a stage that takes
  the output in order (LZ4's content checksum, one file's writes): `Decoder-Widths-Plan-2026-12-21.md`.

## Why not B (the internal resource cache), point by point

- **Gain after A:** at most the 21–25 `make` mallocs minus the source object, the shape walk's arrays, and the `any`
  box (about 15–20 left), plus one codec workspace per started decoder. That is ≤ 10 µs: under 3% of a 1 MiB zstd
  stream's 349 µs of CPU after A, and under 0.3% of an 8 MiB stream's.
- **Retained memory:** a cached bzip2 set keeps up to `count + 2` slots of 4 MiB, of which the touched ones stay
  resident (10 used: 40 MiB), the 12 MiB pool, and 7.8 MB per started decoder's workspace. That is 50–100 MiB
  resident in Unwrap after one `.bz2`. Draining it on memory pressure needs a Dispatch memory-pressure source: more
  machinery than the gain.
- **Correctness surface:** codecs come back mid-stream after a cancellation, and a reset must cover every `Results`
  field, `AsyncQueue` reopening, and the pool's `buffersInUse == 0`. A pool buffer still held by a consumer's
  `DecodedBlock` after `run()` returns would need the cache entry to wait for it. This is the lifecycle the first pass
  objected to, made smaller but not removed.
- **Process-wide state:** AGENTS forbids it in tests. A library cache isn't forbidden, but it would make tests' malloc
  and resource counts depend on what ran before them in the process. `Allocations:` rows would then measure the
  cache's warmth, and concurrent tests would share it.

## Answers to the first pass's objections

1. **"20–40 µs, under 1%"**: right about setup that could be reused (5–17 µs for `make`, ≤ 1 µs per codec), wrong
   about the total. Idle decoders cost about 300 µs of CPU and 180 mallocs on a 2-unit stream here (32 decoders),
   because NativeAEA's stage reads its input and bzip2 has no count. A removes that cost without reuse.
2. **"No client decodes serially"**: confirmed (§1). A helps the concurrent case, which is the one that exists: fewer
   idle tasks competing across simultaneous expansions.
3. **"A set would serialize concurrent expansions"**: A shares nothing between streams.
4. **"The lifecycle is where hangs come from"**: A adds none. There is still one group per stream with the same
   closes; only which task starts the decoders, and when, changes.

## Files

- To change: `BytesCompression/Sources/BytesCompressionAsync/ParallelStreamSource.swift` (`run()`, `queue(_:_:)`, the
  four `produce*` signatures, `decodersStarted`, the header comment, `decoderCount`'s doc).
- Tests: `BytesCompression/Tests/BytesCompressionTests/ParallelStreamSourceTests.swift`, `ParallelStreamSourceLZ4Tests.swift`.
- Benchmarks: `BytesCompression/Benchmarks/CompressionBenchmarks/StreamSourceBenchmarks.swift`, `Thresholds/` (3 new,
  8 re-taken).
- Record: `BytesCompression/RESULTS.md` (a dated section and a note under "#4 (R3)"), and row 4 of
  `Writeups/Open-Work-2026-12-20.md`.
- Probe and prototype, for the builder: `~/Scratch/r3-plan.noindex/` (`BytesCompression/Probes/R3Probe/main.swift`,
  `r3-prototype.diff`, `mcount/mcount.c`, `results-*.tsv`, `gen.sh`). Only those files are kept; the cloned packages
  and fixtures were deleted after the build. The review's probe and data are in `~/Scratch/r3-review.noindex/`:
  `BytesCompression/Probes/R3Probe/{main,Stress}.swift`, `measure.tsv`, and the `R3Probe-before`/`-after` binaries.
