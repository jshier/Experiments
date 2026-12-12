# Mallocs and syscalls round (plan, 2026-12-11)

The user's goal: "remove as many of the malloc and syscalls from the benchmarks noted. As always the goal is 0, or the
fewest possible when allocating memory for buffers is actually necessary. Examine the realloc algorithms used to see
if there's a better way, and pull from the latest research to see if there are better algorithms."

Machine: Apple M3 Ultra (24P+8E), macOS 27.2.1, Xcode 27.3, Swift 6.4.4. Baseline: every package's `sweep-after`
(2026-12-11 sweep). Rows with nonzero mallocs or syscalls: `~/Scratch/malloc-round.noindex/rows.tsv` (385).

Evidence (phase 1, read-only attribution by package, exact per-iteration stacks and System Trace callers):
`~/Scratch/malloc-round.noindex/{disk,zip-7z,rar,aea-macenc,compression-bytes}/FINDINGS.md`; research:
`Writeups/Growth-Research-2026-12-11.md`.

## What the attribution found

1. **Disk's file-system lanes (2026-12-05) are most of every extraction's mallocs and most of its excess syscalls.**
   Each lane job is 3 heap allocations (the caller's closure context, `run`'s closure inside `withUnsafeContinuation`,
   and a reabstraction box when the closure is stored in generic `WaiterQueue<Work>`), 4 through `FileOutput.onLane`'s
   double wrap, +2 per lane start (`DispatchQueue.global().async` context + `_Block_copy`), and ~4 `workq_kernreturn`
   (thread request, lane thread return, `swift_task_enqueueGlobalImpl` resuming the writer, park). Jobs come per
   prepared batch (16 files or 512 KiB), per streamed piece (1 MiB), per 16-chunk fork batch, per compressed small
   file. Share of mallocs: Disk small-file rows ~87%; AEA synthetic 81–87%; RAR 7-volume ~58%; 7z/AEA growth from
   1,000 to 4,000 files is entirely these batches. With writers ≤ lanes, a lane drains one job and ends, so every job
   restarts a lane (the Workers rows' 1–4-writer excess). M1 Max records (84–146) predate the lanes; the first M3 Ultra
   record already reads 699.
2. **Disk's own per-file syscalls are at Darwin's floor** (`openat` with mode, `pwrite`, `fsetattrlist`, `close`; +1
   quarantined; +1 `linkat`), except: attachments (xattrs/ACLs) reopen each file in a deferred pass (+4 per file),
   directories cost `openat`+`fsetattrlist`+`close` where `setattrlistat` by name is 1 (−2 per directory), JobQueue's
   mutex ~0.36 ulock per file at 24 writers. Darwin has no batched submission (`lio_listio` doesn't help small files).
3. **Per-writer and per-extraction fixed costs**: 24 writer tasks ~7 mallocs each even when one has work (a one-file
   extraction is 233, CompressedFile 285 with 144 for writers), ~17–21 per writer with scratch, ~60 per-extraction
   structures, `ExtractionProgress` 65 objects.
4. **Strings per entry where nothing needs them**: ZIP's central directory (1 per name over 15 bytes: 2,280 of 2,290),
   AEA's listing (30,422 of 30,751, body `{ _ in }`), AppleDouble/xattr paths (ZIP SDK ditto ~980, AEA SDK ~1,300),
   7z link paths and captures (~300), RAR volume names (~135 per open, done twice per volume).
5. **Arrays per item**: RAR's stream grouping (one `[Int]` per stream: 6,714 per verify/extract), `StreamTable.drop`'s
   `freed` per chunk (425), BytesAsync `WaiterQueue.removeAll(where:)` building a queue per match (252 RAR, 47 7z).
6. **Idle workers**: verify starts 22–32 workers where 2–21 have work, each paying task + state; stream sources start
   up to 32 decoders for inputs with fewer units (zstd 8 MiB: 297 → 156 syscalls when clamped, probed); an uncompressed
   3.3 MB tar starts 32 decoder tasks (~208 mallocs).
7. **Lock convoys, not hand-offs, on the parallel stream source**: zstd 32 MiB parallel's 839 syscalls are 82% ulock on
   `ParallelStreamSource.results`' Mutex (~420 acquisitions per run, ~70% contended; an advisory atomic count alone:
   822 → 705, probed). Parallel inflate: 61% ulock on `InflateScheduler.delivery` (lock to publish, lock again to
   claim). Parallel deflate: 45% `swtch_pri` from `sched_yield` in `ChunkScheduler.work`. **Spinning makes it worse**
   (probe: unfair lock vs spin-then-park, and the adaptive-spin flag's 180× syscalls): keep `Mutex`, take it less.
8. **No-op `madvise`**: RAR's writers `reuse` 6 MiB before every file (6,714) and every chunk (424) though nothing was
   given back.
9. **Benchmark artefacts**: rows that build per-iteration fixtures inside the measured closure (Bytes async append,
   limiter, NativeAEA key loading and `SegmentDecoder` class, ZIP Parse's URL getter, 7z's UUID path, ZIP/7z
   single-iteration decoder rows measuring first use); MQTT's 32-core rows' 35 are the harness's `concurrentPerform`;
   the Bytes `for-in` row is compiler bug 22's canary.
10. **NativeRar's 7-volume corpus is 6,714 files in 2.66 GB** (640 MB packed), not "1,103 files in 437 MB"
    (`NativeRar/RESULTS.md` lines 72 and 120, `NativeRarBenchmarks.swift` lines 12 and 96); VTK's dictionary is 32 MiB.

Research (`Growth-Research-2026-12-11.md`), the facts this plan relies on:
- Swift `Array` growth is malloc + copy + free, never `realloc`: exact `reserveCapacity(count + n)` in a loop is
  quadratic (64 MiB from 4 KiB steps: 4,103 mallocs, 10 s, vs ×2 growth 16 mallocs, 12 ms). The 2026-11-27 LESSONS
  entry about realloc growing large blocks in place is wrong for Arrays. Only `NativeAEA/JSON.swift:67` does it.
- `withUnsafeTemporaryAllocation` is on the stack only up to 1,024 bytes (the stack-safety hook is a stub);
  `InlineArray` locals stay on the stack at any size measured.
- macOS 27's allocator is xzone malloc (mimalloc-derived): ×2 growth is right (the 1.5 reuse argument doesn't apply);
  a reused freed block is free of syscalls and faults; a fresh mapping (> 2 MiB) is 2 syscalls + a fault per 16 KiB
  page; `realloc` moves > 2 MiB blocks with a VM copy slower than memcpy at 64 MiB.
- Task-group child 4 mallocs (6 for decoder children whose frames need more slabs), `async let` 0, checked
  continuation 1, unsafe continuation 0.

So the growth answer is: keep ×2 where growth is needed, but **most of what allocates here shouldn't grow at all**:
values instead of closures, reused per-worker objects, arenas and spans for names, reservations from counts already
known, and fixed-size inline storage.

## Rules for the round

- Public API changes are fine whenever they remove allocations or syscalls (the user, 2026-12-11: none of these
  packages is public): reshape freely, no deprecated aliases, update every client (NativeArchives, Nunarchiver, the
  CLIs, tests, benchmarks) in the same change. The review requirement below is about correctness, not permission.

- Package ownership: one implementing agent per package (or group), each in the real tree for its own packages; a
  shared dependency it doesn't own stays read-only (propose, prototype in the consumer). Bytes changes land through the
  Bytes agent only.
- Every change is measured by exact counts (package-benchmark's `--allocation-stacks` per row, `Tools/syscalls`), and
  checked for time: CPU-bound rows by instructions; any change to concurrency, batching, or lanes by an interleaved
  timing comparison (`Tools/compare-runs` or alternated benchmark runs) once its package is done. The 2026-12-05
  lanes were a timing win: P1/P2 must keep it.
- New concurrency or unsafe code, new or reshaped public API: adversarial review (separate read-only agent given the
  code and the reason, not conclusions); confirm findings with probes.
- Tests: fast set and bulk set per package; a test for each new primitive (break it once to see it fail);
  `.diskLifetimes` where Disk is touched; `.ownThreads(timeLimit:)` for time-limited async tests.
- Thresholds: after each package lands, re-take its malloc thresholds; rows that reach 0 get zero gates (`mallocCountTotal`
  0, and `syscalls` 0 where the row is CPU-only), others tight absolute tolerances from measured spread.
- Hot loops don't change for this round unless the change is the allocation itself; `Tools/calls --callee
  swift_allocObject` / `_Block_copy` / `swift_task_create` gates the new code.

## Phase A: shared layers (parallel: Bytes, Disk, BytesCompression)

### A1. Bytes (BytesAsync, buffers, benchmarks)
- **WaiterQueue**: lazy storage (first wait allocates; measure that the first-wait malloc under the lock is acceptable,
  else allocate before taking the lock) and `removeAll(where:into:)` / a non-allocating drain into a caller-owned
  queue or inline buffer. Users: Disk lanes, Native7z `FolderTable.publish`, NativeRar, BytesCompression queues.
- **`forEachClaimed`**: per-worker state created on first claim; an optional worker count from the work (`min(workers,
  items)` at least). Users: Zip and 7z verify, RAR.
- **Tail-allocated `RawStorage`** (object and bytes in one allocation) if it keeps `RawStorage`'s API and its users'
  codegen: −1 per `RawStorage` everywhere (writers' 8 MiB buffers, decoders, pools). Check `Tools/loops` on a decoder
  that reads through it.
- `AsyncQueue` batched pop (take every available element per acquisition) only if a client benefits; real clients pass
  1 MiB blocks: measure before adding.
- Benchmarks: append rows' array and limiter construction out of the measured closure (→ 0); keep the `for-in` row
  as the compiler bug's canary (threshold 1, documented).
- LESSONS: correct the 2026-11-27 realloc entry; record the `withUnsafeTemporaryAllocation` 1,024-byte limit.

### A2. Disk
- **P1, allocation-free lane jobs**: lane work as values (a per-writer reusable job object or an enum of job kinds,
  held in the writer's scratch, carrying an `UnsafeContinuation`), queued as references or `Unmanaged`, not closures
  (no reabstraction box); no `onLane` double wrap; lanes as persistent workers that park (or one start block made once
  per `FileSystemLanes`), so a job doesn't restart a lane. Gate: `Tools/calls` shows no `swift_allocObject`,
  `_Block_copy`, or `swift_task_create` on the per-job path. Review required.
- **P2, fewer hand-offs**: measure `fileLimit` 16 → 64 and `byteLimit` 512 KiB → 2–4 MiB (RAR's 396 KB files: 2 per
  batch now), larger fork batches for large compressed files, and running a job inline when writers ≤ lane width
  (single writer inline: 8,063 syscalls vs Disk's own floor 8,024). Pick by counts and an interleaved timing run of
  the Workers and Xcode-like rows against `sweep-after`; record memory per writer.
- **P3, writers on demand**: start writer k only when a push finds no idle writer (one-file and large rows 233 →
  ~75; every small archive in every client). Review.
- **P4, attachments by the writer**: `file(...)` takes xattr/ACL blobs (spans) and the writer applies them with
  `fsetxattr` on the open descriptor before `fsetattrlist`; deferral stays for by-path and locked hard-link targets.
  Clients (AEA, Zip, MacEncodings, 7z, RAR) move to it in phase B. −4 syscalls per attached file. `ExtendedAttributeBlob`
  gets `append(name: RawSpan, value: RawSpan)` with a reservation (its 3 reallocations per blob go). Public API: review.
- **Directories by name**: `setattrlistat` (as links already do) instead of `openat`+`fsetattrlist`+`close` where the
  directory's identity is already pinned (check the containment and staging rules in ARCHITECTURE.md first; if a
  descriptor is needed for safety, keep it and say why).
- **P5, JobQueue**: an atomic count checked before locking, and/or batch pops. Review.
- **P6–P9**: both `PreparedFiles` in one allocation; `ExtractionProgress` slots in one block; lazy `LargeFileTable`,
  `AsyncIndexPool`, `WorkTimings`; reservations from `ExpectedWork` and known counts (DirectoryTable, ClaimTable,
  deferred, hardLinks, links, `full`); `getumask` once; `CString.with` and the planner's quarantine path stay on the
  stack for paths over 1,024 bytes (`InlineArray` or a per-writer buffer) or their comments say they don't.
- Disk's Non-ASCII threshold goes back down with the rows.

### A3. BytesCompression (and BytesCompressionAsync)
- **R1** clamp decoders to the units a stream can have (zstd from the smallest first frame; bzip2 by level; framed
  `ParallelBlockDecoder` paths by input/block size); NativeAEA's uncompressed tar gets 1 decoder.
- **R2** `ParallelStreamSource.results`: an advisory atomic count so idle copiers skip the lock; publish, advance,
  pop, and block lookup in one critical section; `wrote` merged with the next lookup. Review.
- **R7** `ChunkScheduler.work`: replace the `sched_yield` spin (measure first: the lock probe says spinning hurts;
  the alternative is parking sooner on the existing per-worker semaphore). **R8** parallel inflate: publish and first
  claim in one critical section. Review (the 2026-12-05 parking protocol).
- **R4** one storage for all decoders' read buffers; **R6** analysis fixes (`StreamSources.swift:91` by capacity,
  `XZBlocks.swift:93`, `ZstdFrames.swift:93`); zstd header walk in the mapping when the stage maps (~540 preads per 8
  MiB → 0); **R10** smaller decoder task frames if it measures.
- **APIs the formats need**: `ChunkedDecompressor` chunk size per instance (Zip's overlapped large entries); a size
  hint so 7z writers start the LZMA window at the archive's largest folder (capped by the dictionary); DEFLATE's two
  workspaces and Huffman table in one allocation; `ChunkedDecompressor`'s two buffers in one.
- **R3** (a decoder set held across streams with persistent workers: ~130 → ~0–5 per stream) is the only way to 0
  for the stream-source rows; it's new API and concurrency. Do it after R1/R2/R4 land and are measured, with its own
  plan section and review, if the remaining counts justify it.

## Phase B: formats (parallel, after phase A lands)

- **NativeRar**: P1 stream groups without an array per stream (stream heads built once at open); P2 drop no-op
  `madvise`s; P3 `StreamTable.drop` returns freed inline; P4 measure 8 MiB chunks (same pool memory; check solid
  archives of small files); P5 volume names derived once in one byte buffer, compared as spans, reserved; P8 reserves,
  merged `volumes`/`volumePaths`; adopt WaiterQueue/forEachClaimed changes; fix the corpus description (6,714 files,
  2.66 GB; VTK 32 MiB dictionary). P6 (verify without an output buffer) changes the decoder shape: out of this round.
- **NativeZipArchive**: names as (offset, length) into the mapped central directory with an owned String only where a
  conversion is needed (CP437 high bytes, Unicode path extra field, backslashes), `path` computed (public `ZipEntry`
  reshaped; NativeArchives and Nunarchiver follow); AppleDouble merging by `Substring` keys, one scratch buffer, reserved
  collections, one scratch for symlink targets; verify workers by the work (with A1); overlapped entries' piece size
  (with A3) timed; per-writer state in fewer allocations; reserve `record.tags`, `filter`, `sorted`; attachments
  through P4; benchmark hygiene (warm single-iteration decoders; Parse's URL outside the loop).
- **Native7z**: verify by the work and a flat folder→entry index; links keep the entry index, `captures` in one arena,
  `publish` without rebuilding the waiter queue; `FolderTable`: link targets copied outside the lock and only for
  overlapping links, atomic `users`/`buffers` (review); LZMA window size hint; header bit vectors in place and the
  outer pass's arrays reused; reserves; benchmark UUID path outside the loop.
- **NativeAEA**: `forEachEntry` hands a borrowed `~Escapable` entry view with span paths and a computed `path`
  (public API; NativeArchives keeps its own String); walker buffers reused (`removeAll(keepingCapacity:)`), xattrs via
  P4's span appends; `CompressedFile` writers ≤ 4 if timing agrees (or rely on P3); StreamArchive decoders by input
  (A3 R1); Open and verify from one read buffer with ranges, tables in one allocation, signature over spans; the
  benchmark loads its key in setup and its `SegmentDecoder` becomes a `~Copyable` struct; `JSON.swift:67`'s exact
  reserve in a loop becomes ×2 growth.
- **NativeMacEncodings**: Verify rows → 0 (caller-provided staging or a synchronous helper's temporary buffer,
  `InlineArray` header, fork CRC while streaming, sizes without the COW copy); `PiecePool` only for text formats; name
  spans.
- **NativeArchives / Nunarchiver**: follow the API reshapes; `mise run build` and `mise run test`.
- **MQTT**: accept the harness's 35 (document as harness cost) unless a harness-only persistent pool is a few lines.
- **HTTPBytes** (from research, not in the rows): static field tables built once instead of per coder; `HTTPDate` 2 → 1.

## Phase C: close

- Interleaved timing comparison of every changed package against `sweep-after` on the quiet machine (one agent, no
  other builds), times within one run only.
- Thresholds re-taken; zero gates where rows are 0; RESULTS sections with `Tools/bench-table` tables (sweep-after →
  round); LESSONS dated section; AGENTS rules that generalize (e.g. work handed between threads carries no closure
  per item; per-item Strings only when shown; `withUnsafeTemporaryAllocation` ≤ 1 KiB; reserve from known counts, ×2
  otherwise, never exact growth in a loop).
- `swiftformat .`, `swift build --build-tests` per package, Nunarchiver `mise run build`; fast and bulk suites.

## Decisions after review (2026-12-11)

An adversarial review (three sub-reviews; probes in `~/Scratch/malloc-round.noindex/review/`) found six blocking
problems; these decisions override the sections above where they differ.

**How phase A runs (blocking 3).** Disk depends on Bytes and BytesCompression by path, and BytesCompression on Bytes,
so three agents can't edit them in one tree. Each phase-A agent works in its own COW sandbox
(`~/Scratch/malloc-round.noindex/impl-{bytes,compression,disk}/`, holding the packages it builds plus a `pristine/`
copy of what it will change), measures before and after inside the sandbox, and hands back a list of changed files.
The lead lands them in the real tree in dependency order (Bytes, then BytesCompression, then Disk), checking each
real-tree file still matches `pristine/` first, then builds and tests the dependents in the real tree. Disk's P1 step 1
needs nothing from Bytes (the reabstraction box is removed by wrapping the closure in a `struct`: 0 allocations,
probed). P6's tail-allocated `RawStorage` is adopted by Disk only after A1 lands.

**Disk P1 in steps (blocking 1, 2).**
- Step 1, low risk: `struct Job` wrapper for queued work (no reabstraction box) and no `onLane` double wrap
  (`Writer.swift:122-126`). Measure.
- Step 2, reviewed: job nodes from a free list inside `FileSystemLanes` (under its existing Mutex), so any submitter
  works: writers before `ownScratch()` (`Writer.swift:656`), the planner (`Planner.swift:1459` → `waitForJob` →
  `lanes.run`), `unpack` (`Writer.swift:515-539`). In DEBUG the node carries `SyscallFaults.current` and
  `DescriptorAudit.scope` and re-binds them (`Lanes.swift:56-66`; Disk's tests rely on them 27 times). Rule: the lane
  reads everything and clears the node before resuming the continuation; it touches nothing after. Tests: a fault
  injected inside a lane job, cancellation mid-job, `close()` with lanes idle, back-to-back node reuse.
- **P1 changes mallocs, not syscalls.** Persistent parked lanes trade Dispatch's 4 syscalls per job for 2 + 2 Mach
  semaphore traps (probed) and hold threads and a fixed QoS: not adopted unless measured better. Lane starts cost ~4
  mallocs with a reused `DispatchWorkItem` (`dispatch_async_f` is unavailable in Swift).

**P2 (should change).** Syscall targets come only from fewer jobs (larger batches) or running inline. Batch memory is
`need(1 MiB) + byteLimit` per arena, two per writer (512 KiB: ~3 MiB per writer, 72 MiB at 24; 4 MiB: ~10 MiB, 240
MiB): record memory per writer and cap it, or scale the batch by the arena in use. Progress granularity and `.keepLast`
waits change with batch size: note them. Inline-when-writers ≤ width is judged by timing a client with CPU-heavy
decoders (AEA compressed Xcode-like, ZIP deflate) with writers ≤ width, because that's where the 2026-12-05 lanes won;
Disk's own rows can't show the regression.

**P3** becomes: clamp `writers` from counts already known (`ExpectedWork` or the entry count) in `Extraction.run` or
the drivers. Writers on demand inside the group isn't attempted in this round.

**P4 respecified (blocking 4).** Attachments given at `file(...)` / `beginLargeFile` time (a new parameter), copied
into the job's storage up to a cap (64 KiB; above it, or for large files and attachments that come late, e.g. BinHex's
fork after its data, they stay deferred as today); a file with a `com.apple.ResourceFork` attachment isn't compressed
by the writer (the kernel would decompress it); order xattrs, ACL, then one `fsetattrlist` (as the deferred pass);
`skippingQuarantine` kept. `ExtendedAttributeBlob` gets span appends with a reservation. Done after P1/P2, reviewed.

**P5** is only an atomic count that lets `tryPop` skip the lock. Batch pops are dropped: holding popped jobs while
waiting breaks `PreparedFiles.swift:15-18`'s rule.

**P6** puts both `PreparedFiles` in one allocation only when `offers == nil` (with offers, a waiter can take a batch
while the writer starts the next: independent lifetimes).

**Directories by name**: `setattrlistat` with `FSOPT_NOFOLLOW_ANY`, plus `FSOPT_RESOLVE_BENEATH` when
`destination.openBeneath` is set (matching today's `openat`); keep the descriptor for the root, `restoresMode`, a
pending quarantine, and attachments; the flags retry (`Destination.swift:880`) gets a by-name path; `.paths` mode only
(`.descriptors` already makes one call).

**Disk also gets** `AppleDouble.target` in a byte form (for ZIP's byte keys).

**BytesAsync (A1)**: lazy `WaiterQueue` storage remembers its reserved capacity (else `grow` doubles from 1); lazy
storage doesn't help lanes or `JobQueue`. `removeAll(where:into:)` drains into one inline slot plus an overflow sized by
counting first. `forEachClaimed` already uses `min(workers, count)`: add stopping `addTask` once claims are exhausted
and lazy per-worker state; callers size workers by bytes or units. Tail-allocated `RawStorage`: a struct over a
`ManagedBuffer` owner (a subclass inherits an unavailable `Sendable`), page-aligned only above `residentFloor`; check
hot-loop codegen. AsyncQueue batched pop: dropped.

**BytesCompression (A3)**. R1 clamps only from exact counts (xz index, slices, described pbz, zstd frames counted in
the mapping), and codecs are made after a decoder's first job (their workspaces allocate in `init`): lower bounds cost
throughput. **R2 (blocking 5)**: no carrying `wrote` into the next lookup; a deferred write is applied inside the same
critical section before deciding to wait, and every write is pushed before any await; the advisory count is
incremented inside `advance`'s critical section and decremented only after a successful pop (relaxed is enough); new
test: pool sized to decoders + 1, trickled consumer, units straddling blocks. `blockBuffer` pops all waiters in one
critical section (`ParallelStreamSource.swift:647-648`). R7's spin on an atomic `delivered` needs: no per-round
`deliverReady`, an acquire/release pair or confirmation under the lock before `handOff`, re-checking `failed`. R8 kept
to the first claim; `CRC32.combine` out of the lock. R4 stays lazy for mapped stages, with a per-decoder fallback when
`job.count > readCapacity`. Evidence gaps: re-record zstd 8 MiB (the trace file is empty) and the 822 → 705 probe with
`--keep` before relying on them.

**ZIP names (blocking 6).** A computed `path` would move the String into extraction and verification
(`ZipDecoder.swift:120-121, 163`, `ZipArchive+Extraction.swift:500, 564`): 3–4 Strings per long name instead of 1. So:
the entry holds the `MappedFile` (Sendable, unmaps only in `deinit`; `ZipReading.close()` does nothing), the
extraction and verification paths use bytes, Strings are made only for errors and display, AppleDouble keys are byte
keys (Disk's byte `AppleDouble.target`). Gate: Extract and Verify rows don't rise, not just Parse (expected ~5, 3 with
`init(path:)`).

**AEA's borrowed entry view**: optional and last. The only real lister (NativeArchives' `AppleReading.list`) builds
Strings anyway, so the saving is the benchmark's. Do it only if contained to NativeAEA and its adapter.

**Rows this round leaves as they are, documented and gated**: BytesAsync hand-off rows (parks by design: queue 100k
→ 4 consumers, index pool, limiter, handoff at ~0.2 per round trip); MQTT's conventional/copying rows and the 32-core
harness's 35; Base64's one result per call; the `for-in` compiler-bug canary.

Corrections: ZIP is 2,280 of 2,321 entries; AEA List 30,767 per iteration in the stacks; Nunarchiver uses neither
`ZipEntry` nor `AAEntry`. The syscall column below for Disk is recomputed from batch-size results, not
inline-everything: Small files 20,000 ~82,400 with batches of 64; LZBITMAP ~1,100 only with inline or much larger fork
batches (fork batch memory is 18 chunks per writer today).

## Scheduling (the user, 2026-12-11)

Agents are time-boxed, start only when what they depend on has landed, and run at most 2–3 heavy ones at once with
`-j 8`. Phase A's BytesCompression and Disk agents got 40-minute boxes (P4, directories by name, and later Disk items
move to a follow-up if unfinished). Phase B, after A lands:

1. **Batch 1 (60 min each)**: NativeRar; NativeZipArchive with NativeArchives. Plus a **test-delay pass** for Bytes,
   BytesCompression, and Disk (their phase-A agents are done by then): every real-time delay in the regular test sets
   (41 sites: Bytes 2, BytesCompression 4, Disk 10, Native7z 2, NativeArchives 1, NativeZipArchive 2 files) becomes a
   wait on the code's signals or an injected clock, or moves to an opt-in timed set.
2. **Batch 2 (60 min each)**: Native7z; NativeAEA with NativeMacEncodings. Each format agent also removes its own
   package's test delays and caps its benchmarks at 5 s (`maxDuration` ≤ 5 s: NativeZip 2, NativeAEA 3, Native7z 1
   configurations today; LockContentionBenchmark's 4 are done).
3. **Phase C** as above, one agent (or the lead), on a quiet machine.

## Expected counts (estimates from stacks and probes; measured as each lands)

| Row | Now | After |
|---|---:|---:|
| Disk Single writer 2,000 / 20,000 | 696 / 6,343 | ~90 / ~150 |
| Disk Small files 20,000 (24 writers) | 4,323 / 84,000 syscalls | ~580 / ~82,400 (batches of 64) |
| Disk One file 32 KB | 233 | ~75 (writers clamped by known counts) |
| Disk Large 1 GB LZBITMAP | 6,383 / 5,155 | ~250 / ~5,000 (~1,100 only with inline or larger fork batches) |
| Disk Extended attributes 2,000 × 3 | 993 / 23,000 | ~400 / ~15,000 |
| ZIP Parse central directory | 2,290 | ~10 |
| ZIP Extract 2,000 small (1 worker) | 760 | ~120 |
| ZIP SDK ditto | 4,511 | ~1,500 |
| 7z Extract sdk-shaped | 2,865 / 32,000 | ~600 / ~28,000 |
| 7z Verify-copy / nonsolid | 172 / 186 | ~25 / ~45 |
| RAR Verify-7volumes | 6,947 | ~227 (lower with A1) |
| RAR Extract-7volumes | 17,500 / 40,580 | ~1,000 / ~28,500 |
| RAR Extract-solid | 3,488 / 3,374 | ~1,000 / ~1,500 |
| AEA List synthetic | 30,751 | ~330 |
| AEA Extract synthetic none | 12,159 | ~1,000 |
| AEA StreamArchive 4,000 files | 1,594 | ~260 |
| MacEncodings Verify | 4–8 | 0 |
| Stream source zstd 32 MiB parallel syscalls | 839 | ~400 |
| Allocations:Stream_* | 132–145 | ~100 (R3: ~0–5) |

## Outcome (2026-12-11, `sweep-after` → `round-after` on a quiet machine)

Measured, per package's RESULTS.md "round total" sections: Disk's 20,000-file rows 4,300–6,400 → 85–640 mallocs, one
file 233 → 50; ZIP Parse 2,290 → 3, every Inflate/Zstd/Stored + CRC row → 0, Extract 20,000 files 4,583 → 705; RAR
Verify-7volumes 6,947 → 206, Extract-7volumes 18,000 → 672; Native7z Verify-copy 172 → 41, sdk-shaped 2,865 → 1,088;
NativeAEA SDK-tar-gz 3,587 → 1,077, Open and verify 30 → 9, synthetic extraction ~12,000–16,000 → ~900–1,130;
NativeMacEncodings every Verify row → 0; BytesCompression Stream_* 132–145 → 105–117, zstd 32 MiB parallel syscalls 839
→ 363; Bytes' append and limiter rows → 0. Syscalls elsewhere are the floor (Disk's 4 per file, Dispatch's 4 per job).
Thresholds re-taken in every gated package; all fast, bulk, and Nunarchiver suites pass; no time regressions (suspect
rows re-run quietly matched `sweep-after`). All test real-time delays but one (Native7z `DuplicateTests.swift:89`) are
signals now.

Left for a later round: P4 attachments at `file()` time; P6 one allocation for both `PreparedFiles`; R3 (per-stream
decoder setup, the Stream rows' remaining ~110); R7 (`ChunkScheduler` parking, idle-machine decision); R10; RAR's
volume names once (Open 168 → ~50) and 8 MiB chunks; Native7z header parse (Open 45 → ~32) and lock-free
`FolderTable` counts; AEA's borrowed entry view (List ~31,000) and pax path copies; MacEncodings' FinderInfo and fork
head (3 + 2); ZIP per-writer state (DEFLATE workspaces in one allocation, an inline-slot `WriterLocal`); HTTPBytes'
static tables and `HTTPDate`; Disk `onPlanned` for Native7z's last delay; Disk "Large file: 1 GB, one write" syscalls
31 → 61 (unexplained).
