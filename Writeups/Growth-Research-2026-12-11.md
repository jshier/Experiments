# Growth, reallocation, and allocation research (2026-12-11)

This is the research half of the malloc-and-syscall round: what grows and how, what the platform does underneath it,
what the literature offers, and what to change where. Other agents are attributing each benchmark row's mallocs and
syscalls. This document gives the policy side and the evidence for it.

**Machine:** Apple M3 Ultra (24P + 8E, 256 GB), macOS 27.2.1 (26B131), Xcode 27.3 (27C47), Swift 6.4.4
(swiftlang-6.4.4.3.6). The default allocator is xzone malloc, which a probe confirmed: `malloc_zones[0]->introspect
== &xzm_malloc_zone_introspect`. Apple's source used is libmalloc-812.100.31, from the
[apple-oss-distributions/libmalloc](https://github.com/apple-oss-distributions/libmalloc) head of 2026-04-17.

**Probes:** they are in `~/Scratch/malloc-round.noindex/research/` and are left for the lead to clean up.
- `zone.c` gives the size classes.
- `realloc.c` and `realloc2.c` cover growth, syscalls, faults and reuse.
- `counter/` holds Swift probes that count with libmalloc's exported `malloc_logger` hook:
  - `probe.swift`, `probe2.swift`: Array, String, and temporary allocations.
  - `handoff.swift`: locks and handoffs.
  - `tasks.swift`: tasks and Dispatch.
- Syscalls come from `task_info(TASK_EVENTS_INFO)`, which reports Mach and Unix syscall counts and faults per task.

---

## 1. Ranked recommendations

The detail for each is in §5. "Mallocs" and "syscalls" are per benchmark row unless stated otherwise.

| # | Change | Where | Expected | Risk |
|---|---|---|---|---|
| 1 | **Never grow by an exact reserve in a loop; grow ×2 (or reserve once from a known total).** Swift's `Array` never calls `realloc`, so each exact `reserveCapacity(count + n)` is a malloc, a copy, and a free. Above 2 MiB it also faults every page of the new block. | Any loop doing `reserveCapacity(count + n)` or `String.reserveCapacity(count + n)`, for example `NativeAEA/JSON.swift:67`. Every other site in scope already doubles (`Bytes/Buffers.swift:368`). | 64 MiB in 4 KiB rounds: **4,103 mallocs and 10.0 s → 16 mallocs and 12 ms** (probe). | None. |
| 2 | **Lane jobs without escaping closures.** `Lanes.run` makes an escaping `submit {}` closure around an escaping `work` closure for each job: about 2–3 context mallocs per job (a guess from the code, needing confirmation). | `Disk/Lanes.swift:111-129`, `Writer.swift:122-126` | Disk's own count for "Small files: 20,000" was 186 mallocs on 2026-11-28 (`Disk/RESULTS.md:268`). The process total is now about 4,300. 1,250 batched jobs × 3 is about 3,750, which matches the gap. If confirmed: **about −4,000 mallocs** on every 20,000-file row, and a proportional cut in ZIP, 7z, RAR and AEA extraction. | New concurrency code, so it needs an adversarial review. |
| 3 | **Names in one byte arena per archive instead of a `String` per entry.** A `String` longer than 15 UTF-8 bytes is 1 malloc (probe). | ZIP `ZipArchive.swift:348, 536-538`; 7z `HeaderParser.swift:740-743`; XAR `XAR.swift:203`; listing in NativeArchives | "Parse central directory (2,000 entries)": **2,290 → about 290 mallocs**. 7z Extract-sdk-shaped: most of its 2,865. RAR's `Catalog.names` already works this way. | Reshapes public API (`ZipEntry.name`): make the `String` lazily. Needs review. |
| 4 | **Flat index tables instead of `[Key: [Int]]` per stream or per file.** | NativeRar `Extraction.swift:267-282` (`streams: [Int: [Int]]`, one array per non-solid file); `Planning.swift:352-360`; `RarArchive.swift:214-227` | Extract-7volumes: about −1 to −2 mallocs per file out of 16 (1,103 files). | Low. |
| 5 | **Per-file objects in the RAR data path made once per writer.** `BLAKE2sp()` is created per file (`DataReader.swift:12-20`), and possibly `RAR5Decoder.reset`. | NativeRar `DataReader`; BytesCrypto `BLAKE2sp` | Verify-7volumes: 6,947 for 1,103 files, about 6 per file. Allocation-free resets would make that about 0 per file. Extract gets the same saving. | Low, but the resets must be allocation-free, checked with `Tools/calls --callee swift_allocObject`. |
| 6 | **`async let` or a reused worker set instead of a task group per call for fixed small fan-out.** A task-group child costs **4 mallocs**; `async let` costs **0** (it uses the task's slab); `concurrentPerform(n)` costs 3 + about 1 per extra thread (probe). | `forEachClaimed` (per call: `_Claims` plus width children); `ParallelBlockDecoder.run` and `ParallelStreamSource` (1 + N children per stream); ParallelCodecs; ZIP entries of 4 MB or more (`ZipContentSource.swift:195-216`) | Stream-source rows: about 4 × N per run (24 lanes: about 100). The Allocations:Stream_* rows are 132–145 in total. | Medium. Fan-out of a variable width can't use `async let`, so keep workers alive across runs instead. |
| 7 | **`decompressAll` continues decoding instead of restarting at ×4.** Decode into a scratch buffer the decoder owns and grows with `realloc`, then copy once into an exactly sized `[UInt8]`. | `BytesCompression/Decompressor.swift:611-694` (DEFLATE, Brotli and bzip2 have no stated size) | Mallocs per call: (1 + retries) → 1, plus none in steady state. Never a second decode. The result is exact rather than up to 4× + 64 KiB. | Low. The cost is one memcpy of the output, about 0.08 ms/MB. |
| 8 | **Fewer wake-ups per element in the async primitives**: batch (a consumer takes everything available per wake), wake one waiter per burst, spin briefly before parking. | BytesAsync `AsyncQueue`, `AsyncIndexPool`, handoff | "Async: queue, 100,000 elements to 4 consumers": 20,000 syscalls, 1 per 5 elements. A probe ping-pong is 0.2 syscalls per round trip; a contended `Mutex` is 1.2 per 100 operations. | Medium: concurrency, so it needs a review. |
| 9 | **Codec windows of 9 MiB or more that are created per task: pool the decoders across runs** rather than mapping fresh each time. Fresh `mmap` costs 2 syscalls and 64 faults per MiB touched; malloc's cached reuse costs 0 and 0. | `CodecMemory` (`Workspace.swift:20-53`) through `ParallelStreamSource`'s fresh `LZMA2Decoder()`/`ZstdDecoder()`/`BZip2BlockDecoder()` per decode task (`:987, 1009, 1036`) | xz/zstd parallel rows: about 2 syscalls and about 0.5 ms of faults per decoder per run. | Low. Footprint stays as now, since windows are kept until the decoder dies. |
| 10 | **Reserve from counts that are already known** (each is a few regrowths, so tens of mallocs and copies). | Disk planner arena, `ClaimTable` and side arrays (from `ExpectedWork`); 7z `chunkSegments`; RAR `hashes`/`checks`/`rare`; AEA `hardLinkTargets`; `ParallelBlockDecoder.describedBlocks`; ZIP `record.tags` | About 6 regrowths per array for 20 K entries: tens of mallocs per row. | None. |

What not to chase:
- **Disk's per-file syscalls** are at the platform floor: `openat` (mode included), `pwrite`, `fsetattrlist` (times,
  owner, mode and flags in one call), `close`, plus one `fsetxattr` when quarantined. That is 4, or 5 quarantined.
  Darwin has no call that creates a file with contents or times, and no batching interface (§3.6). The gap to the
  process totals (84,000 against 80,000) is wake-ups, not file calls.
- **Allocations that are owned results**:
  - Base64 `decodedBytes`/`encodedString`: 1 per call, against Foundation's 2.
  - `[UInt8]` returns.
  - A worker thread's first stack.
- **MQTT's "conventional" rows** are a deliberately allocating reference; the library itself is at 0.

**Two lessons need correcting in `LESSONS.md`:**
- 2026-11-27 says "macOS's `realloc` grows large blocks in place, so [exact reserves] cost 2x, not a quadratic copy."
  Swift's `Array` never calls `realloc`: the probe counted **0 reallocs** across every `Array` growth. At 64 MiB the
  cost is quadratic: 10 s.
- `withUnsafeTemporaryAllocation` is "no allocation" **only up to 1,024 bytes**. Above that it always calls `malloc`, on
  every thread, even with a literal size (§3.4). Disk's `CString.with` (`Metadata.swift:625`) and the planner's
  quarantine path (`Planner.swift:492`) say "on the stack". They malloc for paths of 1,024 bytes or more. That is rare,
  but the comment is wrong, and `InlineArray<1025, UInt8>` or `InlineArray<2048, UInt8>` (always stack) would make it
  true.

---

## 2. Inventory

Two read-only surveys produced this inventory; their full reports are in the session.
- `Bytes/` = `Bytes/Sources/`
- `BC/` = `BytesCompression/Sources/`

The scope contains no `malloc_size`, `malloc_good_size`, `realloc`, `posix_memalign`, `vm_allocate` or `Thread(`.
- `mmap` appears only in `CodecMemory` (at 9 MiB or more) and `MappedFile`.
- `madvise` appears only in `RawStorage` (`FREE_REUSABLE` past a 2 MiB floor) and `MappedFile` (`SEQUENTIAL`, `WILLNEED`).
- Every "grow" is a new allocation, a copy, and a free.

### 2.1 Growth policies

| Site | What grows | Policy | Frequency | Final size knowable? |
|---|---|---|---|---|
| `Bytes/Bytes/Buffers.swift:365-381` `[UInt8].append(writingUpTo:)` | codec output | `max(count + n, capacity × 2)`; exact for an empty array; never trimmed | per call | caller's bound |
| `Bytes/BytesAsync/Buffers.swift:34` | async twin | same | per call | — |
| `Bytes/Bytes/Buffers.swift:489-503` `ByteBuffer.reserveCapacity` | FIFO | **exact** (allocate, copy unread, free); `fill`/`compact` memmove, never grow | rare (one-shot callers) | yes |
| `Bytes/Bytes/Pipeline.swift:121-129` `ByteTransform.transform(_:appending:growth:)` | output | `max(minimumOutputCapacity, 16 KiB, input left)` through the above, so geometric | per round | partly |
| `Bytes/Bytes/RawStorage.swift` | fixed block | never grows; 16 KiB-aligned; `madvise` give-back | once | — |
| `BC/Decompressor.swift:611-694` `decompressAll` | result | stated size (zstd, gzip ISIZE, xz index, LZ4, LZMA), else 4× input, floor 64 KiB; on overflow **re-decodes from scratch at ×4**; not trimmed | per call | yes for 5 formats; DEFLATE, Brotli and bzip2 no |
| `BC/ZstdDecoder.swift:499-528` (tests) | result | zeroed array per try, ×2 retry | per call | header |
| `BC/Workspace.swift:142-155` `GrowableWorkspace.replace` | codec workspaces | allocate, copy, free (an mmapped one is copied too) | on growth | — |
| `BC/BrotliDecoder.swift:142-156` | window | `history + max(area, min(history, 16 MiB))` | on slide | — |
| `BC/LZMAStreaming.swift:96-125` | window | stated target, else ×2 up to target | per stream | header |
| `BC/FramedBlocks.swift:64-69` `InputCarry` | carry | `min(unit, max(needed, cap × 2, 4096))` | per unit | — |
| `BC/ZstdEncoder.swift:333, 409-411` | window | `min(cap, max(content, 64 KiB))`, then ×2 | per frame | — |
| `BC/ParallelInflate.swift:647-750` | per-segment output | kept across calls; estimate 4× input; ×2 capped by a shared budget | per segment | no |
| `BC/BytesCompressionAsync/ParallelStreamSource.swift:1112` | read buffer | **exact** `max(readCapacity, job.count)` when too small | per job (rare) | unit headers |
| `BC/BytesCompressionAsync/StreamSources.swift:88-92` | analysis read | new zeroed array when the requested count changes | per header switch | yes |
| `BC/ChunkedDecompressor.swift:122-151` | 2 × (256 KiB + 1 MiB) + staging | once; staging lazy, then exact | per instance | — |
| `Bytes/BytesAsync/Waiting.swift:70-194` `WaiterQueue` | ring | ×2 on overflow; `removeAll()` allocates a same-size replacement | rare | — |
| `UniqueArray` (swift-collections) | anything | **×1.5**, `(3c+1)/2`; allocate, move, free; no `malloc_size` rounding | — | — |
| Swift `Array` | anything | **×2** (`_growArrayCapacity`); capacity set from `malloc_size`; never `realloc` | — | — |
| Disk `Planner.swift:209, 337-342` arena | paths | reserve 64 KiB, then doubling | per entry, amortized | yes: entry count × name bytes (ZIP CD size, RAR `nameBytes`) |
| Disk `Claims.swift:316-372` `ClaimTable` | claims, slots | reserve 512, then ×2; slots rebuilt at half full | amortized, about 6 regrowths for 20 K | yes |
| Disk `Planner.swift:42-81, 1806-1863` | side arrays, directory table | append, no reserve | per kind | partly |
| Disk `JobQueue.swift:116-122` | jobs, paths | fixed 16,384 slots + 4 MiB | per extraction | over-sized for small archives |
| Disk `FileWriter.swift:62-165` `WriterCore` | output (~1.1 MB), table, staging (1 MiB), chunk | lazy, once per writer or lane core | — | — |
| Disk `PreparedFiles.swift:63-123` | batch arena | `need(largest) + 512 KiB`; two per writer, swapped | pooled | — |
| Disk `InputFile.swift:150-160` | `contents(of:)` | start `min(cap, max(size + 1, 4096))`, then ×2 | small key files | stat size |
| NativeMacEncodings `BinHex.swift:327-345` | resource fork | reserve `min(length, 1 MiB)`, then 1 MiB `append(writingUpTo:)` pieces (doubling) | per item | stated length, capped deliberately |
| Native7z `SevenZipArchive.swift:324-325` | encoded header | reserve `min(size, 4 MiB)` | once | yes, capped deliberately |

### 2.2 Allocations per item (the ones that scale with entries)

| Site | Allocation | Per |
|---|---|---|
| `NativeZipArchive/ZipArchive.swift:348, 536-538` | `String(copying:)` name (more than 15 bytes) | entry. This is about 2,000 of the 2,290 in "Parse central directory". |
| `Native7z/HeaderParser.swift:740-743` | `String` from UTF-16LE | entry |
| `NativeAEA` XAR `XAR.swift:203`; listing | `String` path | entry (List synthetic: 31 K, about 1 per entry) |
| `NativeRar/Extraction.swift:267-282` | `[Int]` per stream; dict rehash | file (non-solid) |
| `NativeRar/DataReader.swift:12-20` | `BLAKE2sp()` | file |
| `NativeRar/RarArchive.swift:214-227` | `[[UInt8]: [Int]]` key, value and path arrays (lazy, only with copies) | entry |
| `NativeRar/Headers.swift:616-620` | owner names, on both parses | header with an owner |
| `Disk/Lanes.swift:111-129` | escaping closure contexts (guess: 2–3) | lane job: 1 per 16 small files batched, 2 per non-batched file |
| `NativeAEA` tar `TarWalker.swift:629-690` | pax path, link and xattr names and values | pax header |
| `NativeAEA` cpio `CpioWalker.swift:309` | held hard-link names | hard-link entry |
| `HTTPBytes/StaticFieldEntries.swift:44-79` | 3 tables rebuilt | **per HPACK/QPACK coder** (could be one shared immutable `static let`) |
| `HTTPBytes/HTTPDate.swift:128-138` | `[UInt8]` + `String` (29 bytes) | `description` |
| BytesCompression parallel drivers | `concurrentPerform` 3 + ~1/thread; `StopFlag` + `ChunkBatch` per batch | round |
| `ParallelBlockDecoder.swift:918, 1041, 1066` | 16-byte header `RawStorage` | produce call |
| `ParallelStreamSource.swift:987-1036` | fresh decoder per decode task (and its window, mmapped at 9 MiB or more) | task per run |

Allocated once and reused, so nothing to do: ParallelDeflate and ParallelBrotli lanes and slots, `BlockBufferPool` (one
`RawStorage`, stride rounded to 16 KiB), `AsyncSegmentBufferPool` (lazy `RawStorage` per buffer, free list),
`WriterLocal` decoders (ZIP about 2 MB, 7z and RAR 8 MiB), and BytesAsync's waits (the noncopyable continuation stored
by value: 0 per wait).

---

## 3. Platform facts, measured

### 3.1 The allocator is xzone malloc, derived from mimalloc

libmalloc's [`doc/xzone_malloc.md`](https://github.com/apple-oss-distributions/libmalloc/blob/main/doc/xzone_malloc.md)
describes it: "partly derived from the mimalloc allocator", with type-bucketed isolation, zero-on-free, externalized
metadata, guard pages, and MTE support. Apple's
[Memory Integrity Enforcement](https://security.apple.com/blog/memory-integrity-enforcement/) post dates it to iOS 17.
The thresholds in `src/xzone_malloc/xzone_malloc.h` are:

| Range | Strategy | Granularity measured (`malloc_good_size` and `malloc_size`, identical) |
|---|---|---|
| ≤ 4 KiB | TINY: slab xzones in 16 KiB chunks, atomic per-chunk free lists | 16 B steps to 128, then **4 classes per power of two** (128, 160, 192, 224, 256, 320, …, 4096) |
| 4–32 KiB | SMALL: 64 KiB chunks (bitmaps) or SMALL_FREELIST (128 KiB) | 4 per power of two (5120, 6144, …, 32768) |
| 32 KiB–2 MiB | LARGE: spans of 16 KiB slices in 4 MiB segments, split and coalesce | 16 KiB |
| > 2 MiB | HUGE: a private VM segment per block; a huge cache of 64 entries with **deferred reclaim** on macOS | 16 KiB |

Consequences:
- Rounding wastes at most 25% below 32 KiB (4 classes per binade) and less than 16 KiB above it.
- The classic "round requests to the allocator's classes" advice (folly's `goodMallocSize`) buys little, except that
  Swift's `Array` gets the slack for free: `reserveCapacity(1000)` gives capacity 1,248, and 4096 gives 5088, because
  of the 32-byte header plus `malloc_size`.
- Raw buffers (`RawStorage`, `UninitializedBuffer`, `ByteBuffer`) could ask `malloc_good_size` and use the slack, but
  nothing in scope needs it.
- Freed HUGE blocks stay cached: LESSONS 2026-11-25 already found the footprint doesn't drop. The doc's "deferred
  reclaim" explains it: pages go into a ring buffer shared with the kernel, which decommits them only under pressure.
  Re-taking them costs no syscall if the kernel hasn't drained them.
- Thread caches start only for blocks of 256 B or less, and only after contention or volume is seen
  (`XZM_THREAD_CACHE_THRESHOLD`).

Measured malloc + free pairs (warm, 100,000 each):

| Size | Time per pair |
|---|---|
| 16–256 B | 9–11 ns |
| 1–32 KiB | 15–20 ns |
| 64 KiB–1 MiB | 79 ns |
| 8 MiB | 132 ns |

A malloc is cheap. What costs is what comes with it: copies, first-touch faults, and frees that zero.

### 3.2 `realloc`: in place above 32 KiB, a VM copy above 2 MiB, never from Swift

`_xzm_realloc_inner` (`xzone_malloc.c:5674`):
- For a LARGE block it tries `xzm_segment_group_try_realloc_large_chunk`, which extends into free neighbouring slices.
- For a HUGE block it tries `…_try_realloc_huge_chunk`, which extends the VM mapping.
- Shrinking to at least half the size keeps the block.
- Otherwise it mallocs, then `mach_vm_copy` (copy-on-write) when the valid size is over 2 MiB, else `memcpy`.

Measured with `realloc2.c` (`-fno-builtin`; pages touched as a writer would):

| Growth | Reallocs (in place) | Mach traps | Faults | Time |
|---|---|---|---|---|
| ×2, 16 B → 32 KiB | 11 (0) | 1 | 2 | 25 µs |
| ×2, 32 KiB → 1 MiB | 5 (4) | 0 | 0 | 14 µs |
| ×2, 1 → 64 MiB | 6 (5) | 5 | 4,162 | 4.1 ms |
| malloc + copy + free ×2, 1 → 64 MiB | 6 | 4 | 3,973 | 6.6 ms |
| +64 KiB steps to 64 MiB | 1,023 (1,021) | 992 | 4,097 | 13.3 ms |
| +4 KiB steps to 64 MiB | 16,383 (16,373) | 3,969 | 3,979 | **185 ms** |
| 64 → 128 MiB with a live neighbour | in place | 1 | 0 | 46 µs |
| ×2, 1 MiB → 1 GiB (`realloc.c`) | 10 (9) | — | 65,537 | 66 ms; ×1.5: 18 reallocs, 88 ms |

What this shows:
- In-place growth isn't free: each extension of a HUGE block is a Mach trap, about 11 µs per call when growing
  linearly. Geometric growth is what makes it cheap.
- A moved HUGE realloc is a `mach_vm_copy`: 64 MiB in about 3 ms with 0 faults in the call. That is **slower than a
  memcpy of touched memory** (1.1 ms for 64 MiB), so "realloc remaps, so moving is free" is false here.
- **Swift never benefits.** `Array`, `ContiguousArray` and `UniqueArray` always allocate new storage, move, and free.
  The `malloc_logger` probe counted 0 reallocs for every Array growth; it does see C's (49 reallocs, 48 in place, in
  `counter/chk.c`). `Array` **exact** reserves are therefore quadratic in time *and* faults. `probe2.swift`, 64 MiB
  built from 4 KiB chunks:

  | Strategy | Mallocs | Time |
  |---|---|---|
  | exact `reserveCapacity(count + 4096)` | 4,103 | 10.0 s |
  | `append` (×2) | 16 | 12 ms |
  | reserved once | 2 | 2.2 ms |

  At 1 MiB the same exact pattern is 71 mallocs (malloc's size-class slack absorbs some rounds), which is why a
  "256 of 256" count looked benign.
- A raw-pointer buffer that wants in-place growth (a decoder's scratch, a `decompressAll` staging area) can get it
  with `realloc` and 64-byte alignment. xzone serves 64-byte alignment from normal blocks above 16 bytes of
  alignment, through `malloc_zone_memalign` and `aligned_alloc`. Note that `realloc` doesn't preserve an alignment
  above 16 (C11), so check the result, or keep 16-byte alignment for such buffers.

### 3.3 Reuse, `mmap`, and faults

| Operation (`realloc2.c`) | Syscalls | Faults | Time |
|---|---|---|---|
| malloc after free of the same size (64 B, 64 KiB, 1, 8, 32 MiB) | 0 | 0 | same block back (LIFO), except 4 KiB (another block) |
| 100 × (malloc 1 MiB, touch, free) | 0 | 0 | 10.6 µs each |
| 100 × (malloc 16 MiB, touch, free) | 0 | 0 | 155 µs each (touch-bound) |
| 100 × (`mmap` 1 MiB, touch, `munmap`) | 200 | 6,400 | **62 µs each** |
| `mmap` 64 GiB reservation | 1 | 0 | 51 µs |
| first touch | — | 1 per 16 KiB page | **0.72 µs per page** (44 µs/MiB) |
| `MADV_FREE_REUSABLE` / `REUSE` on 256 MiB | 2 | 0 on re-touch | 1.2 ms / 7.7 ms |

What this shows:
- Recycling a block through malloc is free of syscalls and faults.
- Mapping per use costs 2 syscalls plus a fault per page touched: about 6× slower per MiB. `CodecMemory`'s 9 MiB
  threshold exists for footprint (LESSONS 2026-11-25), and it is right for that. But a decoder made per task, per run,
  pays it every time. Keep such decoders alive, not their memory unmapped (recommendation 9).
- **Reserving address space once and committing by touch** (the "virtual reservation" strategy of databases and of
  Mesh/LLAMA-style allocators) works on Darwin: a 64 GiB `MAP_ANON` reservation takes 51 µs and commits nothing.
  Faults then cost the same 0.72 µs per page as any first touch. It would let a growable window never move. But
  windows here are bounded by a header up front, so there is no site in scope that needs it. `ParallelInflate`'s
  output, which grows to an unknown size, is the only candidate, and it already doubles inside a budget.

### 3.4 Stack and inline storage

**`withUnsafeTemporaryAllocation` is on the stack only for 1,024 bytes or less.** `_isStackAllocationSafe`
([TemporaryAllocation.swift](https://github.com/swiftlang/swift/blob/main/stdlib/public/core/TemporaryAllocation.swift))
returns true at or below 1,024 and false otherwise. The runtime hook it would call,
`swift_stdlib_isStackAllocationSafe` ([Stubs.cpp](https://github.com/swiftlang/swift/blob/main/stdlib/public/stubs/Stubs.cpp)),
is `return false` ("not currently implemented"). Measured: 1,025 bytes is 1 malloc on the main thread, on a 512 KiB
`Thread`, and on the cooperative pool. 2,048 and 16,384 with **literal** sizes are also 1 malloc.

**`InlineArray<N, UInt8>` locals are on the stack at any size.** 4,096 and 65,536 bytes measured 0 mallocs. The stack
limit is the caller's concern: cooperative-pool and secondary threads have 512 KiB by default.

**`String` is inline up to 15 UTF-8 bytes.** 15 ASCII bytes or 14 bytes of `é` is 0 mallocs; 16 bytes is 1 malloc,
whatever the content. The definition is in
[StringObject.swift](https://github.com/swiftlang/swift/blob/main/stdlib/public/core/StringObject.swift). Names and
paths are usually longer than 15 bytes, so a `String` per entry is a malloc per entry.

**Arrays:**
- `Array(unsafeUninitializedCapacity: 1 MiB)` initialized to 10 bytes keeps its 1 MiB capacity: no realloc, no trim.
- Overestimates cost memory, not mallocs.
- LESSONS ("Allocations, concurrency, and codegen") already notes that this initializer is unspecialized (about 500
  instructions).

### 3.5 Concurrency primitives: mallocs and syscalls (`tasks.swift`, `handoff.swift`; run off the main actor)

| Operation, per call | Mallocs | Syscalls | Time |
|---|---|---|---|
| `withUnsafeContinuation`, resumed inline | 0 | 0 | 23 ns |
| `withCheckedContinuation`, resumed inline | 1 | 0 | 69 ns |
| `async let` (1 child) | **0** | 0 | 0.27 µs |
| `withDiscardingTaskGroup`, 1 / 4 / 24 children | **4 / 16 / 96** | 0.6 / 1.4 / 9 | 1 / 3.6 / 17 µs |
| `Task { }.value` | 4 | 0.1 | 0.6 µs |
| `Task.yield()` | 1 | 0 | 0.24 µs |
| `concurrentPerform(1 / 4 / 24)` | 3 / 8 / 28 | 0 | 0.18 / 0.32 / 1.7 µs |
| Uncontended `Mutex`, 100,000 | 0 | 0 | 2 ns each |
| `Mutex`, 8 threads × 100,000 | — | 9,669 (`__ulock_wait`/`wake`) | 1 per 83 operations |
| Two tasks' ping-pong through continuations, 10,000 round trips | 16 | 2,036 | 0.2 per round trip |

Measuring from a `@MainActor` `main` added about 5 syscalls per await (the hop) and once doubled every number. Measure
off the main actor. The task rows were measured off the main actor; the `Mutex` and ping-pong rows, whose work runs on
other threads, from `main`.

- **A task group costs 4 mallocs per child.** `async let` has a fixed arity and allocates its child in the parent's
  task allocator: 0 mallocs.
- Syscalls come from parking and waking threads. On Darwin these are `__ulock_wait2`/`__ulock_wake` for
  `os_unfair_lock` (Swift's `Mutex`) and workqueue thread requests for the cooperative pool.

**Spin-then-block.** Before parking, spin for about the cost of a park; this is within 2× of optimal (Karlin, Li,
Manasse, Owicki, "Empirical studies of competitive spinning for a shared-memory multiprocessor", SOSP 1991). Darwin's
public futex is [`os_sync_wait_on_address`](https://developer.apple.com/documentation/os/os_sync_wait_on_address),
available from macOS 14.4; libc++ moved `atomic::wait` onto it
([libcxx-commits](https://lists.llvm.org/pipermail/libcxx-commits/2025-July/108235.html)). It would let a pool park on
its own word without a lock and a continuation, but the cost per park is the same syscall.

### 3.6 Syscall batching on Darwin (macOS 27 SDK)

- **No io_uring equivalent.** There is no submission-queue interface. POSIX `lio_listio`/`aio_*` exist
  (`kern.aiomax 1024`, `aioprocmax 256`, `aiothreads 4`), but they are serviced by 4 kernel threads and still cost a
  syscall per list plus completions. They are not a win for small files.
- **`pwritev`/`preadv`** (macOS 11 and later, `sys/uio.h`) gather several buffers into one write. They are useful only
  where one file's data sits in several buffers at once: a large file's consecutive chunks, or a decmpfs resource fork
  with its header. Disk writes whole small files with one `pwrite` already.
- **`openat(…, O_CREAT, mode)`** sets the mode at creation, subject to the umask; Disk passes it. **`fsetattrlist`** sets
  crtime, mtime, atime, owner, mode and flags in one call. Disk's probe measured 12,000 → 8,005 syscalls for 2,000 files
  against `fchmod` + `fchflags` + `fsetattrlist`, and Disk already uses it.
- **`setattrlistat`** works by path; it would save the open and close for directories, but Disk keeps descriptors on
  purpose (`PostPasses.swift:721-723`).
- **`clonefileat`/`fclonefileat`**: one call per identical file, but measured +26% wall time (`Disk/RESULTS.md`).
- **`getattrlistbulk`**: a directory's attributes in one call. It suits reading trees (collision checks, `readTree`),
  not writing them.
- **`F_PREALLOCATE`** measured no gain (`Disk/RESULTS.md`). `F_NOCACHE` saved 38% CPU but leaves the file uncached.
- **No call** sets xattrs together with other attributes, writes contents at creation, or creates several files at
  once. So 4 calls per file (5 quarantined) is the floor for a file with contents, times and mode.

---

## 4. Literature

### 4.1 Growth factors

- **Swift's `Array`**: ×2 (`_growArrayCapacity`,
  [ArrayShared.swift](https://github.com/swiftlang/swift/blob/main/stdlib/public/core/ArrayShared.swift)). The
  capacity is taken from `malloc_size`
  ([ContiguousArrayBuffer.swift](https://github.com/swiftlang/swift/blob/main/stdlib/public/core/ContiguousArrayBuffer.swift)).
  The measured sequence for `[UInt8]` is 16, 32, 64, 128, 288, 608, 1,248, 2,528, 5,088, 10,208, 20,448, 49,120, …;
  the odd values come from the 32-byte header plus size classes.
- **swift-collections `UniqueArray`**: ×1.5 ("a reasonable compromise", `_growUniqueArrayCapacity`), allocating and
  moving with no `malloc_size`.
- **Rust `RawVec::grow_amortized`**: `max(cap * 2, required)`, with a minimum non-zero capacity of 8, 4 or 1 by
  element size ([raw_vec/mod.rs](https://github.com/rust-lang/rust/blob/main/library/alloc/src/raw_vec/mod.rs)).
- **libc++ `__recommend`**: `max(new_size, 2 * cap)`
  ([vector.h](https://github.com/llvm/llvm-project/blob/main/libcxx/include/__vector/vector.h)). libstdc++ also uses ×2;
  MSVC uses ×1.5.
- **folly `fbvector`**: ×1.5, and rounds to jemalloc's size classes. Its argument is that factors below the golden
  ratio let the next block fit in the sum of freed earlier ones: "1.5 allows memory reuse after 4 reallocations"
  ([FBVector.md](https://github.com/facebook/folly/blob/main/folly/docs/FBVector.md)). Nethercote's
  ["Please grow your buffers exponentially"](https://blog.mozilla.org/nnethercote/2014/11/04/please-grow-your-buffers-exponentially/)
  is the practical case against linear growth.
- **The reuse argument doesn't hold under xzone.** Below 32 KiB, freed blocks of different sizes live in different
  xzones and never coalesce. Above 2 MiB each block is its own VM mapping, and `realloc` extends it in place. Only the
  32 KiB–2 MiB LARGE spans coalesce. And Swift doesn't `realloc`. So on this platform ×1.5 against ×2 is a pure
  time-versus-slack trade: ×1.5 took 18 growths and 88 ms against 10 and 66 ms to reach 1 GiB. **Keep ×2.** The win
  is never growing by a constant (§3.2).
- **Amortized against worst case.**
  - Brodnik, Carlsson, Demaine, Munro, Sedgewick,
    ["Resizable Arrays in Optimal Time and Space"](https://link.springer.com/doi/10.1007/3-540-48447-7_4) (WADS 1999):
    O(1) worst-case append with N + O(√N) space, through √N-sized blocks indexed by a directory.
  - Goodrich and Kloss's tiered vectors (WADS 1999) add O(√N) insertion in the middle.
  - Tarjan and Zwick, ["Optimal resizable arrays"](https://arxiv.org/abs/2211.11009) (SOSA 2023): N + O(N^(1/r)) space
    with O(r) amortized resize, shown optimal.
  - [Farach-Colton et al., "A Nearly Quadratic Improvement for Memory Reallocation"](https://arxiv.org/abs/2405.12152)
    (2024) is about allocators moving objects, not arrays.
  - All of these give up contiguity, which the decoders' hot loops need: a match copy reads back across the window.
    They apply only where output is consumed in pieces (§5.3, segmented output).

### 4.2 Allocators (2019–2026)

- **mimalloc**: Leijen, Zorn, de Moura,
  ["Mimalloc: Free List Sharding in Action"](https://www.microsoft.com/en-us/research/publication/mimalloc-free-list-sharding-in-action/)
  (APLAS 2019). Free lists per page, plus a separate thread-free list for remote frees; xzone's ancestor.
  - Lesson for us: frees from another thread are cheap and contention-free, so **handing a buffer to another task to
    free is fine**. A pool exists to avoid the first touch and the malloc, not because cross-thread free is slow.
- **snmalloc**: Lietar et al., "snmalloc: A Message Passing Allocator" (ISMM 2019,
  [github.com/microsoft/snmalloc](https://github.com/microsoft/snmalloc)). Remote frees are batched as messages to the
  owning thread. It shows that producer/consumer allocation (allocate on one thread, free on another) is the pattern
  allocators now optimize for, as with our decode-then-write pipelines.
- **Mesh**: Powers, Tench, Berger, McGregor, ["Mesh: Compacting Memory Management for C/C++
  Applications"](https://arxiv.org/abs/1902.04738) (PLDI 2019). It merges sparsely used pages by remapping virtual
  pages onto one physical page. It addresses footprint, not malloc count.
- **TCMalloc**:
  - Hunter et al., ["Beyond malloc efficiency to fleet efficiency: a hugepage-aware memory
    allocator"](https://www.usenix.org/conference/osdi21/presentation/hunter) (OSDI 2021).
  - Kanev et al., ["Profiling a warehouse-scale computer"](https://research.google/pubs/profiling-a-warehouse-scale-computer/)
    (ISCA 2015): malloc is about 7% of fleet cycles.
  - Zhou et al., ["Characterizing a Memory Allocator at Warehouse Scale"](https://people.csail.mit.edu/delimitrou/papers/2024.asplos.memory.pdf)
    (ASPLOS 2024): 3.6–10.1% of cycles in the top applications. Caches sized by usage gave +1.4% throughput and −3.4%
    RAM fleet-wide.
  - All three find that **the allocator's cost is in what it does to the program** (TLB reach, cache misses,
    fragmentation) as much as in malloc's own instructions. That agrees with §3.1: 10–130 ns a call, with faults and
    copies dominating.
- **LLAMA**: Maas et al., ["Learning-based Memory Allocation for C++ Server
  Workloads"](https://research.google/pubs/learning-based-memory-allocation-for-c-server-workloads/) (ASPLOS 2020).
  It predicts lifetimes from call sites and groups objects by lifetime class, cutting fragmentation up to 78%. For us,
  the lifetime-grouping idea is what region and arena allocation does by hand: per-archive name arenas, per-extraction
  planners.
- **Region allocation**: Berger, Zorn, McKinley,
  ["Reconsidering Custom Memory Allocation"](https://people.cs.umass.edu/~emery/pubs/berger-oopsla2002.pdf)
  (OOPSLA 2002). Most custom allocators don't beat a good general allocator. **Regions** do, where a phase frees
  everything at once. That is exactly an archive's catalog: names, entries and per-stream tables die together.
- **Single-threaded specialization**: ExGen-Malloc ([arXiv 2510.10219](https://arxiv.org/abs/2510.10219), 2025) reports
  1.19× over dlmalloc and 1.03× over mimalloc on SPEC by dropping thread-safety metadata. Small, and not available to a
  library.
- **Apple's xzone malloc**: §3.1. Its priorities are security (type isolation, zero-on-free, MTE) with performance kept
  through adaptive per-CPU chunks, thread caches and deferred reclaim. Two consequences:
  - Pure-data byte buffers are untagged by default, so MTE costs our byte buffers nothing.
  - Zero-on-free (`XZM_ZERO_ON_FREE_THRESHOLD`) means freeing a small block writes it, which is another reason not to
    churn small blocks.

**What applies to a Swift library that wants zero mallocs per item:**
- The allocator research says malloc is fast but not free, and that the big wins are in fewer, longer-lived, phase-scoped
  allocations. That means pools (we have them), regions or arenas (the gap: names and per-entry tables), and never
  re-growing.
- No allocator change is available to us: Swift can't swap the system zone per type, and a custom `malloc_zone` would
  forfeit xzone's security.
- The tools are therefore structural:
  - reserve from counts;
  - put names in an arena;
  - use flat index tables;
  - use `async let` or persistent workers instead of per-call task groups;
  - use unsafe continuations;
  - use `InlineArray` scratch (not `withUnsafeTemporaryAllocation` above 1 KiB);
  - grow by `realloc` for raw scratch buffers that may grow, and by ×2 everywhere else.

---

## 5. Recommendations by site

### 5.1 Disk (extraction rows: about 4,300 mallocs and 84,000 syscalls for 20,000 small files)

**Syscalls.** At the floor (§3.6): 4 per file, 5 with quarantine. Disk's own counter is exactly 80,000 (100,000
quarantined). The other 4,000 are thread wake-ups, which §5.6 covers.

What could still go:
- **Deferred files are opened twice.** Files with xattrs, an ACL, or locking flags are reopened by path after the
  writers: `openat` + `fstat` + `fsetxattr`… + `fsetattrlist` + `close` (`PostPasses.swift:415-547`). Where the
  metadata is known before the file's data is written, it could be applied before the first `close`.
  - ZIP's AppleDouble comes after the file, so ZIP can't do this.
  - AEA's xattrs arrive in the entry header, so AEA can: that is −3 calls per such file.
  - The "Extended attributes: 2,000 files x 3" row (23,000) is where this would show.
  - Keep `UF_COMPRESSED` and locking flags last (the mtime reset and the lock are why the pass exists).

**Mallocs.** Disk's own were 186 per 20,000 files on 2026-11-28; the process now shows about 4,300.
- Hypothesis: the lane jobs added since. `Lanes.run` wraps `work` (an escaping `@Sendable` closure the writer creates
  per job) in another escaping closure passed to `submit` and stored in `state.jobs`. That is 2 context boxes, plus
  `work`'s captures, per job. 20,000 files / 16 per batch is about 1,250 jobs, so about 2,500–3,750 mallocs.
- **The attribution agents should confirm** with `Tools/allocations --history` or LLDB on `swift_allocObject` in
  `Lanes.run`.
- If confirmed:
  - make the job a value in the lane's ring, for example `enum LaneJob { case batch(PreparedBatchIndex), case
    finish(FileSlot), … }` dispatched by a `switch` on the lane, with the `UnsafeContinuation` stored in the slot;
  - or keep one closure, but pass the core in and the result out through the slot, so the outer wrapper isn't boxed.
- Expected: about −1.5 to −3 mallocs per lane job, about −2,500 to −3,750 on the 20,000-file rows.
- Risk: new concurrency code, so it needs an adversarial review.

**Planner and claims.** Reserve the arena, claims, slots and the side arrays from `ExpectedWork` (entries, name bytes),
which every format computes before planning. This saves about 6 regrowths per array, which is tens of mallocs and
copies. Size `JobQueue`'s 16,384-slot ring and 4 MiB path ring down from the same counts for small archives: a footprint
saving, not a malloc saving.

### 5.2 Archive readers: per-entry allocations

- **ZIP names**:
  - `decodeName` makes a `String` per entry, which is 1 malloc whenever the name is longer than 15 bytes (almost
    always: "dir/sub/file-1.txt" is 18).
  - Use RAR's model: one `[UInt8]` arena of all names (its size is known, since it is bounded by the central
    directory's size), entries hold `(offset, length)`, and `name: String` becomes a computed property, or a `nameSpan:
    UTF8Span` / `nameBytes: RawSpan` with the `String` made on demand.
  - The CP437 fallback can transcode into the same arena (at most 3 bytes per byte); the Unicode-path extra field and
    the backslash replacement write their result into the arena too.
  - Expected: "Parse central directory (2,000 entries)" 2,290 → about 290 (the rest is per archive). Extraction rows
    lose the same 2,000 per 2,000 entries.
  - Risk: public API change (allowed by AGENTS.md's access rule). NativeArchives' `ArchiveEntry` and Nunarchiver
    consume `name`, so give them the span and make strings at display time.
- **7z names**: UTF-16LE → `String` per entry. Transcode into one UTF-8 arena while parsing: the UTF-16 length is
  known from the terminator scan, and UTF-8 is at most 3 bytes per unit. Most of Extract-sdk-shaped's 2,865 mallocs
  are expected to go.
- **RAR** (Extract-7volumes: about 16 per file):
  1. Replace `streams: [Int: [Int]]` + `order` with a flat sort: `(streamStart, index)` pairs sorted once, then a
     `streamOffsets: [Int]` (CSR layout, 2 arrays). That is −1 or more per file in non-solid sets.
  2. Create `BLAKE2sp` once per writer kit and `reset()` it per file.
  3. Check `RAR5Decoder.reset(…)` for allocations: `Tools/calls --target BytesCompression BytesCompression
     'RAR5Decoder.reset' --callee 'swift_allocObject|swift_slowAlloc'`.
  4. Reserve `hashes` (32 bytes × headers), `checks` and `rare` from the first pass's counts.
  5. Parse `ownerName` as ranges, not `[UInt8](copying:)`.
  - Expected: Verify-7volumes 6,947 → under 1,000 if the per-file objects are the 6; Extract by the same amount
    plus (1).
- **AEA/tar/cpio/XAR**: AAR headers already allocate nothing per entry. tar's pax records copy each path and link
  (`Array(value)`): point into the gathered header instead (it lives until the entry is planned). XAR's `String` per
  path: the same arena treatment as ZIP. List rows (31 K for synthetic) lose about 1 per entry.
- **NativeMacEncodings**: per item, not per entry. The 103–267 mallocs per row are fixed setup plus the resource
  fork's deliberately capped reserve. No change is recommended; the cap is a hostile-size defence (AGENTS.md).

### 5.3 BytesCompression

- **`decompressAll` with no stated size** (DEFLATE, Brotli, bzip2):
  - Now: allocate 4× the input, decode, and on overflow throw the result away, allocate ×4 and decode again. The
    result is up to 4× + 64 KiB too large and never trimmed.
  - Proposed: a decoder-owned raw scratch (16-byte aligned, `malloc`/`realloc` ×2, kept across calls like the
    windows). Decode into it through the streaming API: `.needsOutput` → `realloc(×2)` → continue, with no restart.
    Then build the result `[UInt8]` with exactly `written` bytes (`Array(UnsafeRawBufferPointer)`, which LESSONS
    found specialized and cheap).
  - Cost: 1 malloc per call (the owned result, inherent), 0 for the scratch in steady state, one memcpy of the output.
    `realloc` grows in place above 32 KiB (§3.2), and a move above 2 MiB is a VM copy.
  - The stated-size formats keep their direct path, decoding straight into the exact array.
  - Risk: low. Hostile sizes are already bounded by `maximumSize`; keep that check on each `realloc`.
- **`GrowableWorkspace.replace`** allocates, copies and frees, even for mapped blocks of 9 MiB or more. For
  malloc-backed blocks below the threshold, `realloc` would grow in place (LARGE spans) at no copy. For mapped ones,
  `mmap` a larger region and copy (Darwin has no `mremap`), or reserve the window's maximum at once (§3.3) when the
  header bounds it. This matters only if growth happens per stream; the survey found windows sized from headers, so
  it is low priority.
- **Parallel drivers.** Fresh decoders per decode task (`ParallelStreamSource.swift:987-1036`) re-create windows; at
  9 MiB or more those are fresh mappings with faults (§3.3). Keep a decoder per worker across runs (a `WriterLocal`-style
  slot in the source, or a small decoder pool): about 2 syscalls and about 0.5 ms of faults per decoder per run fewer,
  and that decoder's mallocs. The `ParallelStreamSource` read buffer's exact regrow (`:1112`) should be ×2, which costs
  nothing and avoids a regrow per slightly larger unit.
  - The per-stream task group costs 4 mallocs per child (§3.5). With 24 lanes that is about 100 per run: most of the
    "Allocations:Stream_*_parallel" rows' 132–145. Keep the workers as long-lived children that take jobs from the
    queue for the whole source (one group per source, not per run), or accept it as per-stream setup.
  - `concurrentPerform` per round in ParallelDeflate/Inflate (3 + about 1 per thread): already skipped for one-chunk
    rounds; inherent otherwise unless a persistent worker pool replaces it, which is a large change. Not recommended
    for this round.
- **`StreamSources.swift:88-92`** reallocates (zeroed) when the read size changes: keep the largest buffer and slice
  it. Expect −1 or 2 per header switch.
- **`ParallelBlockDecoder`**: the 16-byte header `RawStorage` per produce call should be an `InlineArray<16, UInt8>`
  (0 mallocs). Reserve `describedBlocks` from the file size / block size. The `pools` getter builds an array on every
  access: store it.

### 5.4 Bytes and BytesAsync

- `append(writingUpTo:)` is right (×2 with an exact floor). `ByteBuffer.reserveCapacity` is exact, but its callers
  are one-shot, so no change.
- The `withUnsafeTemporaryAllocation` sites (`GroupShuffle.swift:286`, `BytesReader.swift:1465`) need no change. They
  allocate `chunkVectors` (32) × `valuesPerVector` × the integer's size, which is 32 × 4 × 4 or 32 × 2 × 8 = 512
  bytes: under the 1,024-byte stack limit. A comment there should say it relies on that limit, so that raising
  `chunkVectors` past 64 doesn't silently start mallocing.
- `AsyncOrderedByteBudget`/`AsyncByteBudget`: `queued.insert` into a `Set<Int>` on each wait that queues. That is
  storage allocated on the first insert, then kept, until `close()`'s `removeAll()` frees it. Make it
  `removeAll(keepingCapacity: true)`, or a small ring of tickets (tickets are dense integers, so a bitset over a
  window).
- `WaiterQueue.removeAll()` allocates a replacement of the same size: swap the elements out in place instead.
- **Wake-ups** (the "Async:" rows): 20,000 syscalls for 100,000 elements to 4 consumers, 4,065 for the index pool,
  1,864 for the 10,000-element handoff. Each is a waiter resumed while its thread is parked. Batching is the
  dependable lever:
  - a consumer resumed by a `push` takes every available element before awaiting again;
  - a producer pushing a burst resumes one consumer per element available, not one per push;
  - pools hand several indexes to a waiter when several are free.
  Spinning before parking (Karlin et al.) helps only when the other side is running on another core; in a benchmark
  saturating every core it burns cycles. Measure both.

### 5.5 HTTPBytes and MQTT

- **`StaticFieldEntries` is rebuilt for every HPACK/QPACK coder** (3 allocations each). It is immutable static data,
  so make it one `static let` built once (a literal table, if possible, to avoid `swift_once` on hot paths; see AGENTS.md
  on lazy globals). That is −3 mallocs per connection or coder.
- `HTTPDate.description`: write the 29 bytes into an `InlineArray<29, UInt8>` and make the `String` from it. That is 1
  malloc (inherent: the string is longer than 15 bytes) instead of 2.
- MQTT: nothing. The library is at 0; the conventional rows are a reference.

### 5.6 A shared primitive worth adding (in Bytes, for its second user)

`ByteArena` would be a `~Copyable` region: one growable `[UInt8]` (or `UniqueArray<UInt8>`), ×2 growth, `reserve`
from a known total, `append(_:) -> Range<Int>` returning a handle, `span(at:)` / `utf8Span(at:)` /
`string(at:)` borrowing, and `removeAll(keepingCapacity:)`.

- **Users:** ZIP names, 7z names, XAR paths, tar pax values, the Disk planner's arena and `DirectoryTable`'s arena, and
  RAR's `Catalog.names` (already hand-rolled). That is 5 or more users, so it belongs in Bytes.
- Per AGENTS.md, Bytes is read-only to other agents in a round, so prototype in the first consumer (NativeZip) and
  propose the API.
- Its rules: handles are offsets, not pointers, so growth can move storage; it is reserved from the format's stated
  totals with the usual hostile-size cap; there is one malloc per archive in steady state.

A **growth helper** (`Bytes.grownCapacity(current:needed:)` = `max(needed, current × 2)`) would only name what
`append(writingUpTo:)` already does. Not worth a type. Better: a rule in AGENTS.md ("grow ×2; exact reserves only from
a stated total, never per round") and the corrected lesson.

A **raw growable scratch** with `realloc` (16-byte aligned, ×2, kept across calls) has two users:
`decompressAll` and `GrowableWorkspace`. Both are in BytesCompression, so it lives there (`CodecMemory`).

---

## 6. Probe index (`~/Scratch/malloc-round.noindex/research/`)

| File | Shows |
|---|---|
| `zone.c` | default zone; `malloc_good_size` granularity table; `malloc_size` per request |
| `realloc.c` | realloc in place by size and policy; large realloc with a neighbour; reservation and touch; `madvise` costs; malloc+free timing |
| `realloc2.c` (`-fno-builtin`) | the same with Mach and Unix syscall counts and faults (`TASK_EVENTS_INFO`); malloc reuse; mmap per use |
| `counter/counter.c` | counts malloc, free and realloc through `malloc_logger` |
| `counter/chk.c` | checks that the counter sees `realloc` |
| `counter/probe.swift` | Array growth sequence; exact against geometric growth; `reserveCapacity` rounding; overestimated `unsafeUninitializedCapacity`; small strings; temporary allocation by size and thread |
| `counter/probe2.swift` | temporary allocation with literal sizes; `InlineArray` locals; the 64 MiB exact-reserve timing; per-entry `String`s |
| `counter/tasks.swift` | task group, `async let`, `Task`, `Task.yield`, `concurrentPerform`, continuations: mallocs and syscalls per call |
| `counter/handoff.swift` | contended `Mutex`; ping-pong through continuations |
| `src/` | fetched sources read for this document: libmalloc, Swift stdlib, Rust `raw_vec`, libc++ `vector.h` |
