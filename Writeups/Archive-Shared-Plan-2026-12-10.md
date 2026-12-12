# Shared archive layers, Bytes parsing APIs, and consistency fixes: plan (2026-12-10)

M3 Ultra, macOS 27.2.1, Swift 6.4.4, Xcode 27.3. This plan comes from a review of the RAR work (`e8a4f25`, `26c0059`).
It has not been implemented. A later stage implements it.

**Line numbers** are at `HEAD` (`26c0059`). While this was written, the user was changing NativeRar (`Extraction.swift`,
`Planning.swift`, `RarArchive.swift`, `Volumes.swift`) and NativeArchives (`Archive.swift`, `ArchiveExpansion.swift`)
for item 7. In those files, find each site by its symbol. The work in progress also changes facts this plan relies on:
`appliesUnixModes` now defaults to `true`, there is a new `restoresOwnership`, and owner names are looked up with
`getpwnam_r`.

**Markers.** **[V]** means the claim was checked against the source (and, for unrar, against `unrarsrc-7.3.2` in
`TestData/rar-reference-sources`). **[J]** means a judgment: a design choice, a priority, or an estimate.

**Access** follows AGENTS.md. A type is `public` if another package uses it, `package` if only the package's own
targets use it, and `internal` otherwise. New generic API uses `@export(implementation)`. Members of `internal` and
`package` types keep `@inlinable`/`@usableFromInline` (swiftlang/swift#90225).

## Summary

| # | Item | Verdict | Goes to | Access |
|---|---|---|---|---|
| 1a | `ChunkPool` → `SegmentBufferPool` | keep | BytesAsync | public |
| 1b | Workers' claim loop → `forEachClaimed` | keep | BytesAsync | public |
| 1c | Planning with decoders alongside → `withBackgroundWork` | keep | BytesAsync | public |
| 1d | Per-writer kits → `WriterLocal` | keep | Disk | public |
| 1e | The driver's tail: `Extraction.run(…mappingDisk:)` (closes the target), `EntryError.flattened`, `ExpectedWork` | keep | Disk | public |
| 1f | A generic `ChunkTable<Failure>` | **drop** [J] | — | — |
| 2 | `DecoderBudget` → `OrderedByteBudget`, adopted by Native7z | keep | BytesAsync | public |
| 3 | `MappedFile.ReadAhead`, adopted by NativeRar and by Native7z (measured cold) | keep | Disk | public |
| 4 | RAR/7z/Zip options embed `disk: ExtractionSettings`; `ArchiveSummary.init(report:failures:)` | keep | formats, NativeArchives | public / package |
| 5a | `Timestamp(windowsFileTime:)` | keep (RAR, 7z; not Zip) | Disk | public |
| 5b | `Timestamp?(unixSeconds:nanoseconds:)` | **drop** | — | — |
| 5c | `RarTimes` → `EntryTimes` | keep | NativeRar | — |
| 5d | Modes through Disk's `.umask` | keep for RAR; **drop** for 7z and Zip | NativeRar | — |
| 6a | RAR's `FieldReader` on Bytes' cursor; lenient LEB128 | keep (measured) | Bytes, NativeRar | public |
| 6b | `forEachRecord` with variable-length tag and length | **drop**; keep a "stop at an incomplete record" option for Zip | Bytes | public |
| 6c | `SevenZipNumber: IntegerEncoding` | keep (measured) | Native7z | internal |
| 6d | Error mapping: generic `rethrowing(as:_:)`; a `Planner` overload | keep the generic; **drop** the `Planner` overload | Bytes | public |
| 6e | `RawSpan.utf8ValidPrefixByteCount` | keep | Bytes | public |
| 6f | `firstByteOffset(where:)`, `append(copying:)`, `bytesEqual` | keep (adoption only: the API exists) | NativeRar | — |
| 6g | `[UInt8].append(_:as: some IntegerEncoding)` for test builders | keep | Bytes | public |
| 6h | An MSB-first `BitWriter`; a non-reversed `canonicalCodewords` | **drop** `BitWriter` (`BytesWriter` already does this); the other is optional | BytesCompression tests | package |
| 6i | One shared RAR5 test parser | keep | BytesCompression (new internal target) | package |
| 7 | Volume-set naming | the user's; plug-in points only | — | — |
| 8 | NativeRar consistency (verify, errors, skips, `RarPaths`, owner names, NativeArchives mapping, docs, dates, `.diskLifetimes`) | keep, with corrections | NativeRar, Native7z, NativeArchives, DiskTestSupport | mixed |
| 9 | Disk consistency (pass names, phases, file placement, `try?`, `isCopy`, docs) | keep, with corrections | Disk | mixed |
| 10 | `ArchiveReading` and a format-error protocol | keep | NativeArchives (package), Disk (public) | mixed |

**The stated dependency order is off.** Disk depends on BytesCompression (`Disk/Package.swift:47,60`: the APFS
compression encoders). The real order is Bytes (with BytesAsync) → BytesCompression → Disk → formats → NativeArchives
→ Nunarchiver. Every BytesCompression change below is to tests and benchmarks only, so it can run alongside Disk.

---

## 1. Shared extraction machinery

### What was verified

- **[V]** `NativeRar/Sources/NativeRar/Streams.swift:21-168` (`ChunkPool`) matches
  `Native7z/Sources/Native7z/Segments.swift:23-196` line for line, apart from comments.
- **[V]** The writer slot and source state are the same pattern: RAR `ContentSource.swift:240-279` and 7z
  `ContentSource.swift:172-209`. One difference: RAR's `SourceState` also holds a `DecoderBudget`. 7z's
  `WriterSlot.buffer(_ size:)` ignores its argument. Zip does the same job a third way, with raw pointer slots
  (`NativeZipArchive/Sources/NativeZip/ZipContentSource.swift:252-286`). All three rely on one guarantee: Disk's
  `FileOutput.writerIndex` is used by one writer at a time.
- **[V]** The driver skeleton is the same in RAR `Planning.swift:41-117`, 7z `Extraction.swift:493-578`, and Zip
  `ZipArchive+Extraction.swift:366-430`:
  - settings built field by field;
  - progress totals summed with saturation (RAR inline, 7z in `adding(_:to:)`);
  - `Extraction.run`;
  - `async let workers`; if planning fails, close the pool and fail the tables;
  - `target.close()` on both paths;
  - `.disk` mapped through `init(DiskError)`;
  - failures sorted by entry index.

  7z adds `fillLinks()` after the workers finish. Two inconsistencies came out of reading this:
  - **[V]** RAR, 7z, and Zip drop `ExtractionSettings.collectsTimings`. They also set `fileSystemWidth` themselves
    (`min(DiskDefaults.fileSystemWidth, writers)`), so `ArchiveOptions.disk.fileSystemWidth` is ignored for those three
    formats.
- **[V]** The workers' loops match: RAR `Extraction.swift:381-401` and 7z `:379-397`. Each is a `RelaxedCounter` claim
  loop in a discarding task group with per-worker state and a cancel handler that closes the pool. The same loop
  appears three more times:
  - RAR's verifier (`Planning.swift:346-387`);
  - 7z's verifier (`Verification.swift:18-37`);
  - Zip's `forEachConcurrently` (`Concurrency.swift:21-55`). Zip measured the throwing discarding group at 10 fewer
    mallocs per call.
- **[V] (1f dropped)** `StreamTable` (RAR) and `FolderTable` (7z) are different designs:
  - RAR: one segment per stream; a sparse list of live chunks, so memory follows the reservation and not the claimed
    sizes; `skip(to:)`; `fileEnded`; `streamFailed(from:)`.
  - 7z: arrays per chunk; a map from chunk to segment, because one folder holds several LZMA2 blocks; failure
    ranges; link targets captured as chunks are published.
  - **[J]** A generic table with hooks would be more complicated than either one. Leave both as they are. If 7z's
    per-chunk arrays ever matter, port RAR's sparse design into 7z.

### 1a. `SegmentBufferPool` (BytesAsync, public)

`ChunkPool` moves unchanged. Only its name and documentation change.

```swift
// Bytes/Sources/BytesAsync/SegmentBufferPool.swift
/// Fixed-size buffers that numbered segments (decoded in parallel, consumed in order) reserve in segment order and
/// cycle: the earliest segment not yet consumed always holds its buffers, so a FIFO consumer always makes progress.
public final class SegmentBufferPool: Sendable {
    public let bufferSize: Int
    public let capacity: Int
    public let maximumReservation: Int
    public init(segments: Int, bufferSize: Int, capacity: Int, maximumReservation: Int)
    public func storage(_ index: Int32) -> RawStorage
    public nonisolated(nonsending) func reserve(_ segment: Int, count: Int) async -> Bool   // false: closed
    public nonisolated(nonsending) func acquire(_ segment: Int) async -> Int32?            // nil: closed
    public func release(_ index: Int32, segment: Int)
    public func finish(_ segment: Int)
    public func close()
}
```

Its methods run once per chunk, and chunks are 4 MiB. Keep them out of line, as `AsyncLimiter`'s are (the class isn't
generic).

**Replaces:** RAR `Streams.swift:21-168`; 7z `Segments.swift:23-196`. Uses:
- RAR: `ExtractionLayout.pool`, `StreamTable.pool`, `StreamWorkers`;
- 7z: `ExtractionLayout`, `FolderTable.pool`, `FolderWorkers`.

**Tests.** Move 7z's pool tests to Bytes' `BytesAsyncTests` (the "pool of one reservation" progress test, plus
`Segments`' ordering cases). Add forced orderings with gates rather than repetition (LESSONS, 2026-11-28):
- a later segment reserving before an earlier one;
- `release` after `finish`;
- `close` with both reservation and buffer waiters queued.

**Measurements.** Run NativeRar `Verify-solid`/`Extract-solid` and Native7z `Extract-solid-on-*` before and after. Same
build, interleaved: instructions within ±0.5%, and the malloc thresholds pass unchanged.

**Risks.**
- The pool's waiters use `wait(in:)`/`WaiterQueue`, which are already in BytesAsync, so nothing new crosses a module
  boundary.
- Renaming `chunkSize` to `bufferSize` touches every use: the compiler finds them all.

### 1b. `forEachClaimed` (BytesAsync, public, `@export(implementation)`)

```swift
/// Runs up to `workers` child tasks over items `0..<count`, each claiming the next unclaimed item and keeping its own
/// state across items; with one worker or one item, inline on the caller's task. Cancellation stops claims and calls
/// `onCancel` (close the pools the workers wait on). Returns each worker's final result.
public nonisolated(nonsending) func forEachClaimed<State: ~Copyable, Result: Sendable>(
    _ count: Int, workers: Int,
    state makeState: @escaping @Sendable () -> sending State,
    onCancel: @escaping @Sendable () -> Void = {},
    _ body: @escaping @Sendable (Int, inout State) async -> Void,
    finish: @escaping @Sendable (consuming State) -> Result
) async -> [Result]
```

Use the throwing discarding group, which Zip measured at 10 fewer mallocs per call. Check
`Task.isCancelled` before each claim (LESSONS, 2026-12-05: check a stop before taking work).

**Replaces:**
- RAR `StreamWorkers.run` (`Extraction.swift:381-401`) and `RarVerifier.verify`'s group (`Planning.swift:346-387`);
- 7z `FolderWorkers.run` (`Extraction.swift:379-397`) and `SevenZipVerifier.verify` (`Verification.swift:18-37`);
- optionally Zip's `forEachConcurrently` (`Concurrency.swift:21-55`), which would pass items already sorted by weight.

**Tests.**
- Every item claimed exactly once, for 0, 1, and N items and 1 or N workers.
- Cancellation before the first claim and in the middle of a run; `onCancel` called once.
- A `~Copyable` state.
- `finish` results, one per worker.

**Measurements.** Mallocs on Zip's `Verify 2,000 small files (parallel)` if Zip adopts it, NativeRar `Verify-solid`, and
Native7z `Verify-*`: equal or fewer.

**Risks.**
- `~Copyable` generic state in an `async` closure: probe it on 6.4.4 first.
- Each verifier collects failures in a different place; `finish` returns them per worker.

### 1c. `withBackgroundWork` (BytesAsync, public, `@export(implementation)`)

```swift
/// Runs `work` alongside `body`. When `body` ends, waits for `work`; when `body` throws, calls `stop` first (so `work`
/// ends early), then waits, then rethrows.
public nonisolated(nonsending) func withBackgroundWork<R: ~Copyable, Failure: Error>(
    _ work: sending @escaping () async -> Void,
    stoppingWith stop: () -> Void,
    _ body: () async throws(Failure) -> R
) async throws(Failure) -> R
```

**Replaces:** the `async let workers` blocks in RAR `Planning.swift:72-94` and 7z `Extraction.swift:524-549`. 7z's
`fillLinks()` stays in its own closure and runs after the helper returns.

**Tests.**
- `body` throws while `work` is blocked on a pool: `stop` unblocks it.
- `body` returns: `work` is awaited.
- Cancellation of the parent task.

**Risks.** None found beyond the usual `sending` diagnostics.

### 1d. `WriterLocal<Value>` (Disk, public)

```swift
/// One value per extraction writer, made on its first use and touched only by that writer (Disk runs a writer's jobs
/// one at a time on `FileOutput.writerIndex`): the guarantee written down once, here.
public final class WriterLocal<Value: ~Copyable>: @unchecked Sendable {
    public init(writers: Int, _ make: @escaping @Sendable () -> Value)
    /// The writer's box (made on first use); its `value` is the writer's alone.
    public func slot(for output: borrowing FileOutput) -> Slot
    public final class Slot: @unchecked Sendable { public var value: Value { get set } }   // `_modify` for `~Copyable`
}
```

**Replaces:**
- RAR `WriterSlot`/`SourceState.slots` (`ContentSource.swift:240-279`; the slot holds a `DataReader` and a lazy
  buffer);
- 7z `WriterSlot`/`SourceState.slots` (`ContentSource.swift:172-209`);
- optionally Zip `SourceState` (`ZipContentSource.swift:252-286`). Zip lends a raw pointer to a child task; switching
  it to a `Slot` reference removes `@unsafe DecoderSlot`.

**Tests.** In DiskTests, a source that records `writerIndex` for each job and checks that each slot is only ever seen by
one writer at a time. Run with 1 and N writers.

**Measurements.** Zip `Extract 2,000 small files` instructions and mallocs, if Zip adopts it.

**Risks.**
- `~Copyable` values in a class property, accessed through `_modify`: probe first.
- If it fails, constrain `Value: AnyObject`. That still serves RAR and 7z, since both slots are classes.

### 1e. The driver's tail (Disk, public)

A single generic driver with closures for planning, workers, and links became awkward (7z's `fillLinks` needs the
extractor after the workers finish), so **[J]** it is split into four small pieces:

```swift
public extension Extraction {
    /// `run(into:source:settings:_:)`, then `target.close()` on every path, failures as the format's own.
    @concurrent
    static func run<Source: ContentSource>(
        into target: Destination, source: Source, settings: ExtractionSettings,
        mappingDisk disk: (DiskError) -> Source.Failure,
        _ plan: (inout Planner<Source>) async throws(Source.Failure) -> Void
    ) async throws(Source.Failure) -> ExtractionReport<Source.Failure>
}
public extension EntryError {
    /// The failure as its format reports it: its own, or Disk's through `disk`.
    func flattened(_ disk: (DiskError) -> SourceFailure) -> SourceFailure
}
/// Totals for `ExtractionProgress.addExpected`, summed with saturation.
public struct ExpectedWork: Sendable { public var entries: Int; public private(set) var bytes: Int
    public init(); public mutating func addEntry(fileBytes: UInt64?) }
public extension ExtractionProgress { func addExpected(_ work: ExpectedWork) }
```

**Replaces:**
- RAR `Planning.swift:45-117`; 7z `Extraction.swift:498-584` (including `adding(_:to:)`); Zip
  `ZipArchive+Extraction.swift:372-430`.
- Settings construction disappears with item 4.
- Each format keeps its own failure struct and the sort.

**Tests.**
- A DiskTests probe: a planning failure and a Disk failure both close the target (the descriptor audit passes) and both
  come out mapped.
- Format suites unchanged.

**Measurements.** None timed (once per extraction). The malloc thresholds on Native7z `Extract-*` and NativeRar rows
must still pass.

**Risks.** `ExtractionError.plan` and `.source` are the same type for these formats. AEA's driver differs and isn't in
scope.

---

## 2. `DecoderBudget` → `OrderedByteBudget` (BytesAsync, public)

**[V]** RAR `Streams.swift:467-597`:
- tickets are granted in order;
- `fits` grants a request larger than the capacity when the budget is idle;
- `pass(_:)` gives up a ticket, so passed tickets may arrive before their turn;
- there is a second mode with no tickets (`acquire(bytes:)`, the writers' window budget);
- it takes `probe?.held(...)` callbacks.

**[V]** Native7z has no bound on decoder memory. Its `FolderWorkers` run `maxDecoders ?? DiskDefaults.writers` decoders,
each with its folder's dictionary.

```swift
/// Bytes granted to numbered requests in their order (the earliest ungranted always goes first); a request larger
/// than the whole budget is granted alone. A second mode grants unnumbered requests in arrival order (don't mix).
public final class OrderedByteBudget: Sendable {
    public let capacity: Int
    public init(capacity: Int)
    public nonisolated(nonsending) func acquire(_ ticket: Int, bytes: Int) async -> Bool
    public nonisolated(nonsending) func acquire(bytes: Int) async -> Bool
    public func pass(_ ticket: Int)
    public func release(_ bytes: Int)
    public func close()
    /// The most granted at once since `init` (replaces the probe callback).
    public var largestHeld: Int { get }
}
```

**Replaces:** RAR `Streams.swift:467-597`. RAR's `ExtractionProbe.held` is no longer fed by callbacks; it reads
`budget.largestHeld` at the end.

**Native7z adoption.**
- A new `SevenZipExtractionOptions.decoderMemory` (default 1 GiB, as RAR).
- A per-folder estimate, `FolderDecoder.memory(of:)`: LZMA/LZMA2 dictionary capped at the folder's unpacked size, PPMd's
  `mem` property, bzip2's ~7.5 MiB at 900k, plus coder buffers.
- Each folder worker takes its ticket before decoding. The ticket is the segment number, which keeps segment order.

**Tests.**
- Move RAR's budget tests to BytesAsyncTests: order, `pass` before a ticket's turn, over-capacity requests, close with
  waiters.
- 7z: an archive whose folders' dictionaries add up to more than a small `decoderMemory`; a probe asserts the most held
  stays at or below the capacity (or one over-sized folder alone).

**Measurements.**
- Native7z `Extract-*`/`Verify-*` instructions and time: unchanged at the default.
- Peak resident memory with `Tools/compare-runs` on an archive generated with several 256 MiB-dictionary folders, one
  per core: before against after.

**Risks.**
- A wrong 7z estimate either serializes decoding (too high) or leaves memory unbounded (too low).
- 7z's segments are ordered across folders and LZMA2 blocks. Take tickets by segment index, the same order as the
  chunk pool, or two ordered resources deadlock.

---

## 3. `MappedFile.ReadAhead` (Disk, public)

**[V]**
- RAR `DataReader.swift:253-269`: constants at `:80`/`:82`, state at `:75-76`;
- calls go through `ArchiveStorage.willNeed(volume:_:)` (`RarArchive.swift:241`) to `MappedFile.willNeed`
  (`Disk/Sources/Disk/Files.swift:235`);
- 7z `StreamInput.consume` (`Native7z/Sources/Native7z/Streams.swift:71-91`) gives decoders the rest of a pack stream
  from the mapping with no advice.

```swift
public extension MappedFile {
    /// Keeps `window` bytes asked for (`willNeed`) ahead of a sequential reader, re-asked once it's within half a window
    /// of the last ask's end; runs shorter than `minimumRun` aren't asked for. Holds the file it last advised.
    struct ReadAhead: Sendable {
        public init(window: Int = 32 << 20, minimumRun: Int = 1 << 20)
        public mutating func advance(_ file: MappedFile, from position: Int, to end: Int)
        public mutating func reset()
    }
}
```

**Replaces:**
- RAR `DataReader.readAhead(volume:from:to:)` and its fields and constants (`:75-82`, `:253-269`); its caller passes
  `archive.volumes[volume]`. `ArchiveStorage.willNeed` goes away.
- 7z: add a `ReadAhead` to `StreamInput`. Call `advance(file, from: mapped.lowerBound, to: mapped.upperBound)` in
  `consume` when `file != nil`. Call `reset()` in `reset(...)`/`clear()`.

**Tests.**
- DiskTests: `advance` with a stub counter (`Sys.countOther`, already counted) asks once for the first run, not again
  until half the window is used, and not at all for runs under `minimumRun`.
- Switching files resets.

**Measurements (required before 7z keeps it).**
- *Fixture.* `TestData` has no large 7z folder decoded by one thread. `big.7z` is 52 MB packed into 4.8 GB, which is
  CPU-bound and has little input. Add a generated set `native7z-large` (`Tools/test-data`, input set `rar-corpora`):
  1. `7zz x` the VTK file from `zenodo-rar5-solid` (1.78 GB);
  2. `7zz a -m0=LZMA:d=32m -mmt=1`, `-m0=PPMd:mem=256m:o=6`, and `-m0=BZip2 -mmt=1`. Each is one single-threaded
     folder; Native7z splits only LZMA2 blocks.
  3. Write a `.slt` listing and the file's SHA-256 for each.

  Check `Tools/disk-space --check 3` first. The generator writes through `in_testdata`.
- *Cold runs.* Each round, `cp -c` the archive to a fresh name in `~/Scratch/…noindex`, the same "fresh clone" method as
  RAR's measurement. Then run `nunarchive -t` (decode only) and `nunarchive -d` with old and new builds under
  `Tools/compare-runs --rounds 3`.
- *Accept* if cold `-t` wall time improves by ≥5% on at least one codec, and warm `Verify-*` instructions stay within
  ±0.5%.
- For reference, RAR's VTK went from 1.6 s to 1.07–1.35 s.
- Zip only if a cold measurement shows faults (each entry is decoded in parallel, which overlaps faults): out of scope.

**Risks.**
- PPMd and bzip2 decode slowly enough that faults may already be hidden.
- Holding a strong `MappedFile` reference in the read-ahead state is harmless (the archive holds the mappings already),
  but `clear()` must drop it.

---

## 4. Options embed `ExtractionSettings`; `ArchiveSummary.init(report:failures:)`

**[V]**
- NativeArchives copies options field by field: 7z `Archive.swift:358-364`, RAR `:391-397`, Zip `:500-506`. Each has
  `maxConcurrency = options.disk.writers == DiskDefaults.writers ? nil : options.disk.writers`.
- AEA (`:463`) and Mac encodings (`:423`) pass `options.disk` directly.
- The three report conversions are the same 12 lines: `:372-385`, `:404-417`, `:531-544`.
- `ArchiveOptions.disk.fileSystemWidth` and `.collectsTimings` are silently dropped for these three formats (see 1).

**API (public).**
- `RarExtractionOptions`, `SevenZipExtractionOptions`, and `ZipExtractionOptions` each get `public var disk =
  ExtractionSettings()`.
- That replaces `maxConcurrency`, `progress`, `stopsOnFirstFailure`, and `duplicates`. No aliases.
- The defaults match today's: `.keepLast`, stop on first failure, `DiskDefaults.writers`.
- `ZipExtractor`'s `extract(into:maxConcurrency:progress:duplicates:)` takes `disk:`. `nunzip` sets `disk.writers =
  jobs`.
- `maxDecoders` stays per format.

**`fileSystemWidth`.** The formats used `min(DiskDefaults.fileSystemWidth, writers)`. **[J]** Disk should clamp only the
writers' file-system lanes to `writers` (`Extraction.swift:539`). The post passes keep the full width, as AEA has them
today.

**NativeArchives (package).** Add `ArchiveSummary.init<F>(report: ExtractionReport<F>, failures: [ArchiveFailure])`,
used three times. Pass `options.disk` through, with `stopsOnFirstFailure` left as the formats need it.

**Tests.**
- NativeArchives: `ArchiveOptions.disk.writers = 1` reaches each format (a progress or timing probe).
- `collectsTimings` now gives `phaseSeconds` for RAR, 7z, and Zip.
- `nunzip`'s diff script (LESSONS, 2026-11-27): 44 cases, 0 differences.

**Measurements.** Zip's `(1 worker)` rows: the post passes' width rises from 1 to `DiskDefaults.fileSystemWidth`. Time
and syscalls before and after.

**Risks.**
- A public reshape across three packages and NativeArchives, plus `nunzip`.
- Nunarchiver doesn't use the format option structs (checked: only NativeArchives and `nunzip` do).

---

## 5. Disk time and mode helpers

### 5a. `Timestamp(windowsFileTime:)` (Disk, public): keep

**[V]** Three conversions:
- RAR `Headers.swift:558-568`;
- 7z `HeaderParser.swift:758-762`. The review's probe found it agrees with RAR's; both floor to whole seconds with
  nonnegative nanoseconds.
- Zip `ZipArchive.swift:380-381` stores `Double` seconds, NaN for none (deliberately, not `Date?`).

```swift
public extension Timestamp {
    /// A Windows FILETIME (100 ns since 1601) as seconds and nanoseconds since 1970; exact for every value.
    init(windowsFileTime value: UInt64)
}
```

Moves RAR's implementation, which is exact both sides of 1970. **Replaces** RAR `:558-568` and 7z `:758-762`.

**[J]** Zip stays as it is: converting a `Timestamp` back to `Double` gains nothing.

**Tests.** A differential of RAR's against 7z's formula over random values, `0`, the epoch ±1 tick, and `UInt64.max`.

### 5b. `Timestamp?(unixSeconds:nanoseconds:)`: dropped

**[V]** The three sites follow three different rules:
- RAR `Headers.swift:544-545` keeps the seconds and ignores nanoseconds ≥ 10⁹, after masking the top two bits;
- AEA `AppleArchive.swift:280-284` fails the archive (`invalidArchive`) and stores a `(seconds, nanoseconds)` tuple, not
  a `Timestamp`;
- tar `TarWalker.swift:626` normalizes a negative decimal pax time.

A shared initializer would take one line from each and none of the decisions.

### 5c. `RarTimes` → `EntryTimes`: keep

**[V]** `Headers.swift:204-208` has the same three optional `Timestamp`s as Disk's `EntryTimes` (`Metadata.swift:22`).
`Planning.swift:201-202` copies it field by field. Replace the type everywhere (`Headers.swift:192,461,531`,
`Catalog.times`). Internal only.

### 5d. Modes: keep for RAR, drop for 7z and Zip

**[V]** RAR computes `& ~umask` itself (`Planning.swift:18,33,305-310`) and asks Disk for `.exact`
(`Extraction.swift:201`). Disk's `finalMode` (`Destination.swift:787-791`) does the same masking under `.umask`:
- special bits are stripped unless kept;
- the umask comes from `getumask()`;
- the default is 0644/0755 only when `mode` is `nil`. RAR always passes a mode: 0666/0777 or the archived one.

So RAR switches to `.umask`, passes unmasked modes, and drops `umask`.

**[V] 7z cannot**, because it applies `|= 0o200` to directories *after* the umask (`Extraction.swift:742`).

**[V] Zip cannot**: archived modes are exact (Info-ZIP), while missing ones get 0644/0755 less the umask (`:617`).
`.umask` would mask archived modes too.

**[J]** Leave both. A Disk policy for "umask on defaults only" would serve Zip alone.

**Tests.** RAR's mode tests compare against `getumask()` (no process-wide umask changes), with and without
`appliesUnixModes` and `keepsSpecialBits`.

---

## 6. Bytes parsing APIs

### 6a. RAR's `FieldReader` on Bytes' cursor, and lenient LEB128

**[V]**
- `FieldReader` is `Headers.swift:84-150`.
- Its vint (`:99-110`) keeps the 10th byte's low bit and silently drops the rest. That is unrar's
  `RawRead::GetV` exactly (`rawread.cpp:125-138`: `Shift<64`, `uint64(CurByte&0x7f)<<63`).
- Bytes' LEB128 rejects a 10th byte above 1 (`IntegerEncodings.swift:219`).
- The header-size vint is hand-written at `:341-350`; the unsafe loads are at `:129`, `:136`, `:340`.

**Corrections.**
- **[V]** `expectChecksum(_:since:equals:)` doesn't fit. RAR's CRC comes *before* the bytes it covers, as 7z's start
  header does (`HeaderParser.swift:64-66` says so). Keep `CRC32.checksum(section) == crc`.
- **[V]** unrar returns 0 for a vint that runs out of buffer. NativeRar throws, on purpose. Keep that.

**Bytes API (public).**

```swift
public struct LEB128 {
    /// Whether a tenth byte's bits past the 64th are dropped (unrar's `GetV`) rather than invalid.
    public let truncatesOverflow: Bool
}
public extension IntegerEncoding where Self == LEB128 {
    static func leb128(maxByteCount: Int = 10, requiringMinimal: Bool = false, truncatingOverflow: Bool = false) -> LEB128
}
```

The check sits only on `_decodeLonger`'s byte loop (9 and 10 bytes), not on the fast path. `LEB128` is `@frozen`, so the
layout change is fine here.

**NativeRar.**
- `FieldReader` becomes a thin wrapper over `AlignedBytesReader`: `readSection(byteCount:)` per header, `read(.leb128(...,
  truncatingOverflow: true))`, `read(Byte4.self, .littleEndian)`.
- `BytesError` maps to `.invalidHeader(…)` through 6d's `rethrowing`.
- The header size uses `.leb128(maxByteCount: 3)`.
- `readExtras` (`:484-528`) keeps its unrar rules: each record reads up to the header's end, not its own. It builds its
  readers over `bytes[outer.position..<area.upperBound]`.
- The three `unsafe` loads go.

`@BitFields(UInt64.self)` for the flag masks, read as `try MainFlags(rawValue: reader.read(.leb128()))` with no
reserved bits (RAR ignores unknown flags), is **optional [J]**. It adds `BytesMacros` to NativeRar, which means building
swift-syntax: 2.5–3 min cold, and again after each plugin change. Do it only if the flags are touched anyway.

**Tests.**
- Bytes: a 10-byte LEB128 with 10th bytes 0x00–0x7F under both settings. `truncatingOverflow` matches unrar's formula,
  and the default still rejects.
- NativeRar: keep a copy of the old `FieldReader` in the tests and run a differential over every header in
  `rar-samples` and `rar-corpora`, plus each cut, mutation, and trickle (AGENTS: "a differential against the previous
  code").
- `HostileTests`: a crafted 10-byte vint with a CRC-valid header.

**Measurements.** NativeRar `Open-solid` and `Open-7volumes` instructions (both malloc thresholds must pass): within +2%,
or keep the hand vint. LEB128 and MQTT rows unchanged.

**Risks.**
- LESSONS 2026-12-06: Bytes' LEB128 lost to the HPACK hand loop at 3–5 bytes. RAR's fields are mostly 1–2 bytes, but
  measure.

### 6b. Records with variable-length tags and lengths: dropped; a stop option kept

**[V]** The planned callers don't fit:
- 7z's property loops (`HeaderParser.swift:642-683`, `wait(for:)` at `:254-261`) end on a tag with no length, and their
  bodies throw `SevenZipError`.
- RAR's extras put the size first and the type inside it, and stay custom (`:484-528`).
- No other variable-length caller exists.

**[V]** Zip's two hand loops (`ZipArchive.swift:360-363`, `:375-377`) do fit the existing fixed-width
`forEachRecord(tag:length:)` (`Sections.swift:168`), except that they *stop quietly* at an incomplete record where it
throws.

```swift
mutating func forEachRecord<Tag: ByteGroup, Length: ByteGroup>(
    tag: Tag.Type, length: Length.Type, _ byteOrder: ByteOrder, paddedTo alignment: Int = 1,
    stoppingAtIncompleteRecord: Bool = false,          // new: leave the cursor at it and return
    _ body: (Tag.Integer, inout Self) throws(BytesError) -> Void) throws(BytesError)
```

Also on the byte-ordered cursors (`ByteOrderedCursors.swift:373`).

**Tests.** A record cut at every byte: it stops, and the cursor is at the record's start.

**Measurements.** Zip `Parse central directory (2,000 entries)` instructions, ±1%.

### 6c. `SevenZipNumber: IntegerEncoding` (Native7z, internal)

**[V]** `HeaderParser.number()` is at `:163-176`: one to nine bytes, and the first byte's leading ones count the bytes
that follow.

```swift
struct SevenZipNumber: IntegerEncoding {   // maximumByteCount 9; decode/byteCount/encode @inline(__always)
}
extension IntegerEncoding where Self == SevenZipNumber { static var sevenZip: SevenZipNumber { .init() } }
```

`number()` becomes `try mapped { try reader.read(.sevenZip) }`.

**Tests.**
- `HeaderParserDifferentialTests` already compares against a copy of the old parser; extend it to every length and
  boundary.
- `HostileTests.number` (`:17-30`) moves to `[UInt8].append(_:as: .sevenZip)` (6g).

**Measurements.** Native7z `Open-*files` instructions within ±2%, or keep the hand code. The decode requirement doesn't
throw, so it is devirtualized (LESSONS, 2026-12-06); confirm there's no `blr` with
`Tools/loops --target Native7z Native7z 'HeaderParser\.number'`.

### 6d. Error mapping: generic `rethrowing(as:_:)` (Bytes, public); the `Planner` overload dropped

**[V]** Counts at `HEAD`:
- 7z `HeaderParser.swift` has 10 `do throws(BytesError)` wrappers (`:59`, 8 in `:133-244`, `:708`);
- RAR `Planning.swift:160-269` has 7 `do throws(DiskError)` wrappers (the review said 8);
- 7z `Extraction.swift` has 9;
- Zip `ZipArchive+Extraction.swift` has 9.

```swift
@export(implementation) @inline(__always)
public func rethrowing<R: ~Copyable, Failure: Error, Mapped: Error>(
    as transform: (Failure) -> Mapped, _ body: () throws(Failure) -> R) throws(Mapped) -> R
@export(implementation) @inline(__always)
public nonisolated(nonsending) func rethrowing<R: ~Copyable, Failure: Error, Mapped: Error>(
    as transform: (Failure) -> Mapped, _ body: () async throws(Failure) -> R) async throws(Mapped) -> R
```

Example: `try rethrowing(as: RarError.init) { () throws(DiskError) in try planner.directory(entryPath, metadata:
metadata, tag: tag) }`. The closure's error type must be annotated (AGENTS).

**[J] The `Planner` overload is dropped.** A mapping view would re-declare about a dozen `Planner` methods in Disk.

**[J] 7z `HeaderParser` adopts it only after a probe.**
- `malformed` reads the parser's state (`reader.located`, `root`, `isDecoded`), so the transform must capture `self`
  while `body` captures `self.reader` `inout`. That is probably an exclusivity error.
- If the probe fails, keep the primitives' wrappers; they are the parser's primitive layer.

**Replaces:** RAR `Planning.swift:160-269` (7); 7z `Extraction.swift:118,137,621,637,652,671,681,702,769`; Zip's 9. It
also covers `EntryError.fromDisk` (`Disk/Extraction.swift:109-116`), which could become a call to it.

**Tests.** Bytes: sync and async, typed errors preserved, `~Copyable` results.

**Measurements.**
- `Tools/calls --callee swift_allocObject` on the planning functions: closures must not be boxed.
- Native7z `Open-*` if `HeaderParser` adopts it.

### 6e. `RawSpan.utf8ValidPrefixByteCount` (Bytes, public)

**[V]** `RarNames.validUTF8Prefix` (`Catalog.swift:552-589`) accepts exactly what standard UTF-8 validation accepts, as
Bytes' `_isValidUTF8` (`UTF8Validation.swift:102`) does:
- no overlongs, C0/C1, surrogates, or code points past U+10FFFF;
- a sequence cut off at the end is excluded.

```swift
public extension RawSpan {
    /// How many leading bytes are whole, valid UTF-8 sequences: `byteCount` when all are.
    var utf8ValidPrefixByteCount: Int { get }
}
```

The whole span goes through `_isValidUTF8` first, at full speed. Only on failure does it find the first block with an
error, without accumulating, then resolve that block byte by byte from the last lead byte before it.

**Replaces:**
- `RarNames` entirely: `Catalog.swift:480`, `RarArchive.swift:99` (comment), `HostileTests.swift:144`. That test moves
  to Bytes as a differential.
- Owner names in item 8.

**Tests.**
- A differential against the old scalar function: every 1–4-byte sequence; random bytes at every length 0–300; errors at
  every offset in 16- and 64-byte blocks; inputs ending inside a sequence.
- The `Portable` build's fallback.

**Measurements.** A new Bytes row: a 1–64-byte name, valid, ASCII. NativeRar `Open-7volumes` instructions.

### 6f. Small replacements (adoption; the API exists)

All **[V]**:
- NUL scan `Catalog.swift:476-479` → `bytes.firstByteOffset(where: { $0.matching(0) }) ?? count` (`ByteScan.swift:311`).
- `appendBytes` `Catalog.swift:485-489` (callers `:393`, `:481`) → `[UInt8].append(copying:)` (`Buffers.swift:254`).
- `Catalog.equal` `:337-343` (callers `:278`, `:516`) → `bytesEqual` (`ByteScan.swift:436`).
- **Leave for the crypto stage:** `Headers.swift:446-449` (the SHA-256 check value) and `DataReader.swift:35-37`,
  `:284-288` (BLAKE2sp digests against `[UInt8]`). That stage changes those types.

### 6g. `[UInt8].append(_:as: some IntegerEncoding)` (Bytes, public)

**[V]** It doesn't exist. Only the `ByteGroup` form does (`Buffers.swift:279`).

```swift
public extension [UInt8] { mutating func append<E: IntegerEncoding>(_ value: UInt64, as encoding: E) }   // traps if unencodable
```

**Replaces:** `RarBuilder.vint` (`RarBuilder.swift:8-18`); 7z `HostileTests.number` (`:17-30`, after 6c).

**[V]** Zip's `le16`/`le32`/`le64` (`HostileSizeTests.swift:42-44`) are fixed-width. They move to the *existing*
`append(_:as: Byte2.self, .littleEndian)`. Hostile builders that need non-minimal or overlong encodings keep their own
code.

### 6h. MSB-first `BitWriter`: dropped; non-reversed canonical codes: optional

**[V]**
- `BitWriter` is LSB-first by design, for entropy coders.
- `GenericBytesWriter.write(_:bitCount:)` already writes MSB-first with `.mostSignificantFirst`
  (`BytesWriter.swift:507-516`). `RAR5StreamBuilder.write` (`:56-62`) should use a `BytesWriter`.
- `HuffmanCodeBuilder` is BytesCompression's and `internal` (`HuffmanCodeBuilder.swift:9,206`), not Bytes'. Tests can't
  see it.

**[J]** Leave the builder's 12-line `canonical` (`:41-54`) unless someone touches it. The alternative is `package
canonicalCodewords(_:_:reversed:)`.

### 6i. One RAR5 test parser (BytesCompression)

**[V]** `RAR5DecoderTests.swift:84-140` and `RAR5Benchmarks.swift:19-120` both walk RAR5 headers.

Add a new *internal target* `RAR5TestArchives` in BytesCompression's `Package.swift`, with no product. Both the test
target and `CompressionBenchmarks` depend on it; its types are `package`.
- **Not `BytesReferenceCodecs`:** that is zlib/Compression reference code, and NativeAEA and NativeZipArchive link it.
- **Not NativeRar:** NativeRar depends on BytesCompression, so that would be a cycle.

It reads with Bytes' cursor and `.leb128()`, and returns volumes' files (parts, sizes, CRC, dictionary, solid,
encrypted, BLAKE2sp).

**Tests.** The decoder tests' fixtures still list the same files (count, names, CRCs) before and after.

**Measurements.** None: setup only, outside the measured loops.

---

## 7. Volume-set naming (the user's; plug-in points only)

The user is adding `RarArchive.volumeSet(ofFileNamed:)` (returning `RarVolumeSetName`) and
`ArchiveExpansion.volumeSet(of:)`/`folderName(for:)`. Zip `.z01` and 7z `.001` sets would plug in at:

- **The name rules, per format.**
  - `ZipArchive.volumeSet(ofFileNamed:)`: `name.z01 … name.zNN`, then `name.zip` *last*. The first volume is `.z01`,
    and the set has a disk number.
  - `SevenZipArchive.volumeSet(ofFileNamed:)`: `name.7z.001 …`, raw byte splits.
  - When a second format has one, move `RarVolumeSetName` to a shared shape in NativeArchives (`ArchiveVolumeSet {
    firstVolume, name, key }`), mapped from each format's.
- **`ArchiveExpansion.volumeSet(of:)`.** Dispatch by name pattern to the format's rule. `folderName(for:)` uses the
  set's name.
- **`ArchiveFormat(detecting:)`.**
  - `.z01` starts with the split marker `PK\x07\x08`.
  - Later `.00N` pieces of a 7z have no signature, so detect them by extension, and only when `.001` exists.
- **Opening.**
  - 7z needs a concatenated view over `MappedFile`s, since a header can span pieces; today it throws
    `.multiVolumeUnsupported`.
  - Zip needs disk-numbered offsets; today `.multiDiskUnsupported`.
  - Both errors go away.
- **Nunarchiver.** `Archiver.swift`'s grouping of documents opened together (being edited) keys on
  `ArchiveExpansion.volumeSet(of:)` and needs nothing else.

---

## 8. NativeRar consistency

Each of these was verified, with the corrections noted.

### Verification on cancellation

The three formats behave differently (**[V]**):
- RAR (`Extraction.swift:184`) throws `.cancelled`.
- Zip (`ZipArchive+Verification.swift:20-46`) reports each unchecked entry as `.cancelled`.
- **7z (`Extraction.swift:157`; `Verification.swift:28,37`) returns the failures found so far, so the unchecked
  folders look intact.** That's a bug, not a style.

**[J]** All three should throw cancellation, RAR's convention:
- `SevenZipArchive.verify` becomes `async throws(SevenZipError)`;
- `ZipArchive.verify` becomes `async throws(ZipError)`;
- `nunzip -t` and NativeArchives' `verify` adapt.

The alternative is Zip's convention everywhere: no throw, unchecked entries reported as `.cancelled`. Either way, 7z
must change.

Tests: cancel in the middle of verification (RAR's `afterBuffer` hook as the model) in all three.

### `unsupportedMethod` and `unsupportedVersion`

**[V]**
- RAR's payload is `(name, what)` (`RarError.swift:28`); 7z's (`SevenZipError.swift:23`) and Zip's (`ZipError.swift:30`)
  are `(method, name)`.
- RAR's `unsupportedVersion(String)` (`:15`) against 7z's `(major:minor:)`.

**[J]** Use types rather than swapping two `String`s, which the compiler wouldn't catch:

```swift
public enum RarError {
    case unsupportedVersion(RarFormatVersion)                // public enum RarFormatVersion { case rar14, rar15, future(UInt8) }
    case unsupportedMethod(RarCompression, String)           // public struct RarCompression { algorithm, method, dictionarySize }
}
```

`Signature.Format` (`Headers.swift:22-31`) becomes `RarFormatVersion`. The description text stays the same.

### `.skipped`

**[V]** There are three shapes:
- RAR `.skipped(RarEntry, reason:)`;
- 7z `.skipped(SevenZipEntry)`;
- Zip `.skipped(ZipEntry, path:)` (an existing item kept).

`RarSummary.skipped` is a public array of tuples (`Extraction.swift:122,126`; `PlanRecord.skipped`,
`Planning.swift:320`).

**[J]**
- RAR: `public struct RarSkippedEntry: Sendable { public let entry: RarEntry; public let reason: RarSkipReason }`.
- 7z: `.skipped(SevenZipEntry, reason: SevenZipSkipReason)` with `.anti` and `.emptyName` (`Extraction.swift:610,632`).
- Zip: keep its shape; its skip means something else.

### `RarPaths`

**[V]** `package` (`Catalog.swift:592`) and used only by NativeRar's sources. Make it `internal`.

### Owner names

**[V]** `Headers.swift:573-574` decodes with `String(decoding:as: UTF8.self)`, which replaces bad bytes with U+FFFD.
Entry names take the valid prefix instead. unrar (`arcread.cpp:1218-1237`):
- keeps raw bytes, capped at 255 (`UnixOwnerName[256]`), as a C string (cut at a NUL) passed to `getpwnam`;
- reads only the capped bytes, so for a name over 255 bytes the following fields are read from inside the name.

With `restoresOwnership` in progress, the name now decides a `getpwnam_r` lookup.

**[J]** Store raw bytes up to a NUL, capped at 255, and replicate unrar's misaligned read. Look up with those bytes. The
public `RarOwner.userName` gets the valid UTF-8 prefix (6e).

Tests: crafted records with a NUL, invalid UTF-8, and a 300-byte name against `unrar -mt1 lt` (`rar-references`).

### NativeArchives' handling of old RAR

**[V]** An old RAR surfaces as `.rar(.unsupportedVersion)` (`Archive.swift:246-257`), where XAR is
`ArchiveError.unsupported(…)` (`:192-193`). In `openRar`, map `.unsupportedVersion(.rar15)` to `.unsupported("“name”, a
RAR 1.5–4.x archive,")`; `.rar14` and `.future` likewise. This lasts until the RAR 4 stage.

### Stale documentation

**[V]**
- `Archive.swift:60-61` says "a ZIP's or a 7z's"; add RAR.
- `:648` should say ZIP, 7z, and RAR report each failure.
- `:163-168`'s `open` list leaves out 7z (encrypted header or data) and RAR (encryption unsupported).

### One date conversion

**[V]** Written three times: `Archive.swift:606`, `:618`, `:638`. Use a private `static func date(seconds: Int64,
nanoseconds: UInt32) -> Date`. Disk doesn't import Foundation, so the helper stays in NativeArchives.

### `.diskLifetimes`

**[V]** Defined 7 times: NativeRar `Support.swift:163-168`, 7z `Lifetimes.swift`, Zip, AEA, MacEncodings,
NativeArchives, Disk's own tests.

Move it into `DiskTestSupport` as `public`, which means DiskTestSupport depends on `BytesTesting` and imports Testing.
Checked: only test targets depend on DiskTestSupport. Delete the seven copies.

### Left out

`[UInt8]` digests, `rounds`, and `Piece.Check` belong to the crypto stage.

---

## 9. Disk consistency

**Two "copy" passes.** **[V]** `copyPass` (refused hard links, `PostPasses.swift:265`) and `fileCopyPass` (`:227`). Rename
the first `refusedLinkCopyPass`. It's internal.

**Phases.** **[V]**
- File copies are timed in `.hardLinks` (`:72-74`).
- **Correction:** the refused-link copies (`:84`) and the probe's removal are timed in `.directories` (`:85-90`).
- `ExtractionPhase` (`Extraction.swift:189-193`) has no case for either.

Add `case fileCopies` and `case refusedLinkCopies` (public enum; check `nunarchive -v`'s timing table iterates
`allCases`), and call `phase(...)` after each pass.

**Where the copy functions live.** **[V]** `makeFileCopy`/`openCopySource` are in `VolumeShortfalls.swift:152,187`, and so
is `copyRefusedHardLink` (`:106`). Move all three into Destination.swift beside `makeHardLink` (`:1213`). File
organization only.

**A discarded error.** **[V]** `try?` at `PostPasses.swift:234` throws away `findClaim`'s `DiskError`, which comes from the
volume probe in `sameItem`. The copy is then treated as having no later claim, so it may copy what a later entry makes:
exactly what the check exists to stop.

**[J]** Record that error as the copy's failure, through the same `record(…)` path as the copy's other errors.

Test: `SyscallFaults` failing the probe's create for that check. The copy fails, and nothing is copied.

**Two meanings of `isCopy`.** **[V]** `HardLinkRecord.isCopy` (`Planner.swift:143`, internal: "is a file copy") and
`MappedFile.isCopy` (`Files.swift:61`, public: "maps a private copy").
- Rename the first `isFileCopy`.
- Rename the second `isPrivateCopy`. Its users are `DestinationTests.swift:389,704`.

**Docs.**
- **[V] Correction:** `Disk/ARCHITECTURE.md` does describe file copies (`:64-72`). Its pass sequence (`:265`) omits the
  file-copies pass before the hard links; fix that.
- **[V]** `willNeed` (and the new `ReadAhead`) are missing from ARCHITECTURE.md's `MappedFile` paragraph (`:149-151`).
- **[V]** PACKAGES.md's Disk row mentions neither `willNeed` nor `fileCopy`.

**Tests.** The existing `FileCopyTests` and `PublishTests`, plus timings that have the two new phase keys when
`collectsTimings` is on.

**Measurements.** None (renames, a moved file, one error path).

---

## 10. `ArchiveReading` and a format-error protocol

**[V]** Adding RAR touched these sites in NativeArchives:
- the `Reader` enum (`Archive.swift:119`);
- switches at `:133`, `:173`, `:309`, `:329`, `:572`, `:651`;
- `openRar` and `extractRar`;
- `ArchiveError` at `:31`, `:50` (`isCancellation`), `:58` (`diskError`), `:99` (`description`);
- `ArchiveFormat`'s case, detection, and extensions;
- `ArchiveExpansion.folderName`.

The review's estimate of about 17 sites holds.

**[V]** The tools pattern-match `archive.reader` for features only one format has: `NUnarchive.swift:409-410`
(`.zip`), `:449`, `:468` (`.appleEncryptedArchive`). So **[J]** keep the enum and move the behavior behind it:

```swift
// NativeArchives, package
package protocol ArchiveReading: Sendable {
    var format: ArchiveFormat { get }
    func close()
    func extract(into: Destination, options: ArchiveOptions, archivePath: FilePath) async throws(ArchiveError) -> ArchiveSummary
    func list(options: ArchiveOptions, archivePath: FilePath, _ body: @escaping (ArchiveEntry) -> Void) async throws(ArchiveError)
    func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure]
}
extension Archive.Reader { package var reading: any ArchiveReading { switch self { … } } }   // the one switch
```

Each format gets an adapter file in NativeArchives (`ZipReading`, `RarReading`, …) holding today's `extractX`/`listX`
code. Opening stays a switch on `ArchiveFormat`, since opening takes credentials and builds the enum. A new format then
touches:
1. the enum case;
2. `reading`;
3. the adapter;
4. its `open` arm;
5. `ArchiveFormat`;
6. `ArchiveError`'s case.

**The format-error protocol** (Disk, public, so the formats can conform):

```swift
public protocol DiskComposedError: Error, Equatable, CustomStringConvertible {
    static var cancelled: Self { get }                 // satisfied by `case cancelled`
    static func disk(_ error: DiskError) -> Self       // satisfied by `case disk(DiskError)`
}
public extension DiskComposedError {
    var isCancellation: Bool { self == .cancelled || self == .disk(.cancelled) }
    var diskError: DiskError? { get }                  // needs a requirement or a per-type override: see risks
}
```

- **[V] Conformers:** RarError, SevenZipError, ZipError, AEAError, MacEncodingError. All five have `.disk(DiskError)`
  and `.cancelled`, the same `isCancellation`, and (four of five) the same `init(_ error: DiskError)`.
- AEA's `init` also maps `.unsafePath` and `.endOfFile` (`AEAError.swift:94-100`), and it is `internal`.
- So `init(_:)` must be an extension method, *not* a requirement. Otherwise AEA's internal one can't witness it, and a
  default would shadow it.
- `ArchiveError` gets one `var formatError: (any DiskComposedError)?` switch. `isCancellation`, `diskError`, and
  `description` derive from it, which removes three per-format switches (`ArchiveError.swift:43-61,95-99`).

**Coordination with `Writeups/Decompressor-Design-Plan-2026-12-10.md`** (it appeared while this plan was being
finished; read, not re-verified). **[V]** Its error rule is that decoders throw only `BytesError` and containers wrap it
with the entry's name (its section 3: "no new protocol now"). That sits one layer below `DiskComposedError`: the
formats' `.decoding(BytesError, name)` cases are untouched, and the two plans don't compete. Where they touch the same
code, the decompressor plan goes first (its R1–R7 are already scheduled with NativeRar):
- **NativeRar `DataReader`.** Its R1 removes the stall counter and the trim, and its R5 replaces the three `DataReader`
  recreations (`ContentSource.swift:135`, `Planning.swift:367`, `Extraction.swift:428`) with `releaseMemory()`. Item
  3's `ReadAhead` and 1b's verifier loop go in after those changes. 1b's per-worker state then calls `releaseMemory()`
  instead of making a new reader.
- **`Catalog.dictionary`.** Its R2 replaces it with `RAR5Parameters(compressionInfo:)`, which 8's `RarCompression`
  payload should carry.
- **RAR5 test code.** Its R1/R2 change `RAR5StreamBuilder.swift:180` and `RAR5Benchmarks.swift:96,111-131`. Do 6h and
  6i after them, in the same files.
- **Native7z memory.** Its section 4 item 2 adds `Decompressor.init(maximumDictionarySize:)`, and item 4 enforces
  `decodedSize` in `CodecStreams.swift`. Item 2's `FolderDecoder.memory(of:)` estimate should read the same limits,
  and C2 should go in after those changes.

**Tests.**
- NativeArchives' suite unchanged: every format's open, extract, list, and verify.
- Each error type: cancellation, and Disk's cancellation mapped.

**Risks.**
- Deriving `diskError` needs pattern matching on `Self`. Either add `var diskError: DiskError? { get }` as a requirement,
  implemented per type (five three-line switches, replacing the larger ones in NativeArchives), or skip `diskError`.
- An existential call per operation: once per archive, so not measured.

---

## Implementation order and agent split

Each phase starts when the previous one's packages build without warnings and their suites pass. Agents in the same
phase edit disjoint packages, and their shared dependencies are read-only to them (AGENTS: Parallel agents).
**Formatting:** each agent runs `swiftformat` over its own changed files before reporting; run `swiftformat .` from the
root only once no agent is editing.

**The decompressor plan** (`Decompressor-Design-Plan-2026-12-10.md`) touches BytesCompression, NativeRar's
`DataReader`, and Native7z's `CodecStreams`. Land its R1–R7 and section 4 items 2 and 4 before B2, C1, and C2 (see item
10's coordination notes), or give the same agent both plans' work in each package.

**Phase 0: this plan's adversarial review** (AGENTS: plans get one). A read-only agent with this file and the cited
sources, probing in `~/Scratch/archive-shared-review.noindex`.

**Phase A: Bytes** (one agent).
- 1a `SegmentBufferPool`, 1b `forEachClaimed`, 1c `withBackgroundWork`, 2 `OrderedByteBudget` (all BytesAsync).
- 6a LEB128 `truncatingOverflow`, 6b `stoppingAtIncompleteRecord`, 6d `rethrowing`, 6e `utf8ValidPrefixByteCount`, 6g
  `[UInt8].append(_:as:)`.
- Also: the DocC link check for Bytes (AGENTS), the portable builds' suites (`Bytes/bench portable`: the UTF-8 fallback),
  the Bytes rows for LEB128, MQTT, and the new UTF-8 prefix.
- Review: new public API and concurrency code. A separate reviewer, run in parallel with testing.

**Phase B** (two agents, in parallel).
- **B1, Disk:**
  - 1d `WriterLocal`, 1e driver tail and `ExpectedWork`;
  - 3 `MappedFile.ReadAhead`, 5a `Timestamp(windowsFileTime:)`;
  - 10's `DiskComposedError`;
  - the fileSystemWidth clamp from 4;
  - all of 9;
  - `.diskLifetimes` in DiskTestSupport (8);
  - ARCHITECTURE.md.

  Review: new public API, the driver.
- **B2, BytesCompression (tests and benchmarks only):** 6i `RAR5TestArchives`, and 6h's `BytesWriter` in
  `RAR5StreamBuilder`. No library target changes, so Disk's builds aren't affected.

**Phase C** (three agents, in parallel, after B1). Start only once the user's item-7 changes to NativeRar and
NativeArchives are in.
- **C1, NativeRar:**
  - 1a, 1b, 1c, 1d, 1e, 2, 3 (adoption);
  - 4 (options);
  - 5a, 5c, 5d;
  - 6a (differential, `Open-*` measured), 6e, 6f, 6g;
  - 8's RAR parts (verify unchanged, error payload types, `RarSkippedEntry`, `RarPaths` internal, owner names);
  - 10's conformance;
  - `.diskLifetimes` from DiskTestSupport;
  - RESULTS.md.
- **C2, Native7z:**
  - 1a, 1b, 1c, 1d, 1e;
  - 2 with `decoderMemory`; 3 with the `native7z-large` set and the cold measurement;
  - 4, 5a;
  - 6c (`Open-*` measured), 6d (probe-gated in `HeaderParser`), 6g;
  - 8: verify throws, `SevenZipSkipReason`;
  - 10's conformance, `.diskLifetimes`;
  - RESULTS.md.

  Review: decoder memory (new concurrency), read-ahead.
- **C3, NativeZipArchive + NativeAEA + NativeMacEncodings:**
  - Zip: 4 (options, `ZipExtractor`), 1e, optionally 1b/1d (measured), 6b adoption, 6d, 6g's fixed-width move, verify
    throws (8);
  - all three: 10's conformance and `.diskLifetimes`.

**Phase D, NativeArchives (+ Nunarchiver)** (one agent, after C).
- 4's `ArchiveSummary.init(report:failures:)` and passing `disk` through;
- 8's NativeArchives parts: unsupported RAR versions, docs, the date helper;
- 10's `ArchiveReading` adapters and `ArchiveError.formatError`;
- `nunzip`/`nunarchive` adapted to the throwing verifies and to `disk:`;
- the `nunzip` diff script; Nunarchiver `mise run build` and `mise run test`.

Review: the reshaped internal API is package-only, so no review unless the user asks.

**Phase E, records** (the agent of each phase, as it goes):
- `PACKAGES.md` rows: Bytes/BytesAsync, Disk, NativeRar, Native7z, NativeZipArchive;
- LESSONS.md under a dated heading;
- each project's RESULTS.md with `Tools/bench-table` before/after;
- `swiftformat .` at the end from the root, then `swift build --build-tests` per package and Nunarchiver's `mise run
  build`, with no warnings.

**Timing.** Instruction and malloc counts are fine during parallel phases. The cold read-ahead runs (3) and any wall-time
claims need an idle machine at the end of phase C (AGENTS: Parallel agents).

## Open questions for the user

1. Verification on cancellation: should every format throw (recommended), or report unchecked entries as `.cancelled`
   (Zip's convention)? 7z changes either way.
2. Owner names over 255 bytes: replicate unrar's misaligned read (recommended, to match unrar), or reject the record?

(Questions 3, `@BitFields`, and 4, Disk's clamp, are settled below.)

## Decisions after review

The adversarial review (phase 0) changed the items below. These decisions are final and override the sections above
where they differ.

### Phase A (Bytes and BytesAsync)

- **1a. The chunk pool** moves to BytesAsync under BytesAsync's `Async*` naming (`AsyncLimiter`, `AsyncIndexPool`,
  `AsyncLatch`, `AsyncQueue`), not as `SegmentBufferPool`.
  - It comes from NativeRar `Streams.swift:21-170`, which equals Native7z `Segments.swift:23-198`. Behaviour identical.
  - New: a precondition against a `reserve`/`acquire` call with a ticket below the next one (it would hang forever).
  - Its documentation says waits can't be cancelled (`close()` wakes them), as `AsyncLimiter`'s does.
  - Attributes follow AGENTS.md. `AsyncLimiter` and `AsyncIndexPool` are `@inlinable`, so "out of line, as
    `AsyncLimiter`'s are" above was wrong: decide by measuring, or justify out of line by its once-per-4 MiB-chunk use.
  - There are no pool unit tests to move (Native7z has none): BytesAsync tests are written from scratch (ordering,
    `close`, failure paths, reservations, a pool of one, cancellation behaviour).
- **1b. `forEachClaimed`.**
  - It does **not** stop claiming on `Task.isCancelled`. Today's RAR and 7z loops keep claiming after cancellation:
    each later stream or folder then fails its table, which is what wakes writers waiting in uncancellable waits.
    Keep that, and document why (the plan's "check `Task.isCancelled` before each claim" is withdrawn).
  - `body` is `@concurrent`, as Zip's `forEachConcurrently` is (`Concurrency.swift:21-25`).
  - The single-worker inline path installs the cancel handler too.
  - Items are claimed in the order given: Zip's single-worker run stays in archive order; RAR and 7z sort
    largest-first themselves.
  - Results, if returned, are collected through a `Mutex`; check Zip's mallocs (`Verify 2,000 small files
    (parallel): Bytes`, p50 137) when Zip adopts it. Prefer the throwing task group, which Zip measured at 10 fewer
    mallocs per call.
  - Probe that it compiles with `~Copyable` state.
- **1c. `withBackgroundWork`**: as planned.
- **2. The ordered byte budget**, `Async*`-named. Its two modes become two types (or one with an explicit mode): no
  "don't mix" footgun. The same ticket precondition and uncancellable-wait documentation as 1a; new unit tests.
- **6a. LEB128's lenient option** is named like its sibling `requiringMinimal`: `truncatingOverflow`, for both the
  stored property and the parameter. It matches unrar's `GetV`, which drops the 10th byte's high bits. A 10th byte with
  its high bit set (an 11th byte would follow) still throws, as NativeRar does today where unrar returns 0: Bytes keeps
  throwing, and the documentation says so. Tested.
- **6b. `forEachRecord`** gets an option to stop quietly at an incomplete record, for Zip's two hand loops
  (`ZipArchive.swift` ~:360-363, :375-377). Measured later with Zip's `Parse central directory (2,000 entries)` row
  (±1%).
- **6d. `rethrowing(as:)`**: a generic error-mapping region. A probe showed no exclusivity problem with the 7z
  `HeaderParser` shape (the transform reading the parser while the body mutates its reader).
- **6e. A public valid-UTF-8-prefix API on `RawSpan`.** Run the existing SIMD validator (`_isValidUTF8`) first; on
  failure, take the standard library's `UTF8Span(validating:)` error's `byteOffsets.lowerBound`. A probe showed that is
  exact for truncated, overlong, surrogate, past-U+10FFFF and stray continuation bytes: no block-resolution code.
  Tested on those cases plus long valid prefixes.
- **6g. `[UInt8].append(_:as: some IntegerEncoding)`** for test builders (the review's list numbered it 6h): as
  planned.
- **Out of phase A:** Disk's `WriterLocal`, `ReadAhead` and `Timestamp(windowsFileTime:)`, the decompressor work, and
  the format packages.

### Later phases (recorded here; not implemented in phase A)

- **Options embedding (item 4):**
  - `ZipExtractor`'s `stopOnFirstError` default stays `false` (nunzip relies on it), derived from
    `disk.stopsOnFirstFailure` with that default.
  - Zip always clamps writers to `min(disk.writers, fileCount)`.
  - `nunzip`'s optional `jobs` assigns `disk.writers` only if set.
  - `ZipExtractionOptions.disk` must be honoured by `ZipExtractor.add`.
  - NativeArchives documents that its top-level `.disk` wins over a format's.
- **`fileSystemWidth`:** no Disk-side clamp (item 4's "Disk should clamp" is withdrawn; open question 4 removed). Each
  format driver sets `settings.fileSystemWidth = min(disk.fileSystemWidth, disk.writers)`.
- **7z decoder memory (item 2):**
  - per-segment estimates;
  - writer-decoded folders (PPMd's full `mem`) take budget too;
  - every early return passes its ticket;
  - RAR's probe reports the maximum of the workers' budget and the writers' windows, so
    `RobustnessTests.decoderMemory` isn't weakened.
- **`ReadAhead`:** gets a pure step returning the range to advise, which is what's tested (syscall counts are visible
  only under the SyscallCounting trait). The cold measurement uses LZMA alone or a slice, within the benchmark budget.
- **`WriterLocal`:** members are `@export(implementation)`.
- **Order:** the decompressor plan's BytesCompression changes land before Disk's phase B1 (Disk depends on
  BytesCompression). B2 doesn't edit BytesCompression's manifest while B1 builds. Phase C agents can't run the
  NativeArchives or nunzip suites until phase D: their briefs say so.
- **`DiskComposedError`:** no public `init(DiskError)` extension, since it would shadow AEAError's internal mapping;
  `diskError` becomes a requirement. Defer the protocol if its value stays small.
- **`.diskLifetimes`:** goes into a new `DiskTesting` product (Swift Testing), mirroring Bytes' BytesTestSupport and
  BytesTesting split, not into DiskTestSupport. Nunarchiver's tests link DiskTestSupport.
- **Low items:**
  - `@BitFields` is removed from the plan (open question 3 dropped).
  - `RarFormatVersion` maps from the internal `Signature.Format`.
  - Owner names are raw bytes capped at 255, as unrar caps them, and `OwnerLookup`'s caches key by bytes
    (`OwnerLookup` is in NativeRar's `Planning.swift`, from step 1).
  - Phase timings travel through `ArchiveSummary.init(report:)`.
  - 6c refers to `HeaderParser.number()`, not `mapped`.
  - Zip's verify throws on cancellation only when entries went unchecked.
  - Verification throws on cancellation in all three formats.

### Phase B outcome (2026-12-10)

- **B1, Disk** (numbers in `Disk/RESULTS.md`, "the formats' shared pieces"):
  - `WriterLocal<Value: ~Copyable>`: compiled as planned with `~Copyable` (no `AnyObject` fallback needed). Slots are a
    fixed table written by each writer at its own index; `slot(for:)` and `slot(writer:)`.
  - The driver's tail: `Extraction.run(into:source:settings:mappingDisk:_:)`, `EntryError.flattened(_:)`,
    `ExpectedWork` (both totals `private(set)`; Zip's unplanned subtraction keeps `addExpected(entries:bytes:)`),
    `ExtractionProgress.addExpected(_:)`.
  - `MappedFile.ReadAhead`, its rule a `package` step tested alone; `Timestamp(windowsFileTime:)`.
  - Item 9: `refusedLinkCopyPass`; `ExtractionPhase.fileCopies` and `.refusedLinkCopies`; the copy functions in
    Destination.swift; the `try?` fixed, with a test that fails without the fix; `isFileCopy`/`isPrivateCopy`;
    ARCHITECTURE.md and PACKAGES.md.
  - `DiskTesting` (a new product): `.diskLifetimes`. Disk's own tests use it; the other six copies are phase C's.
  - Not done here: `DiskComposedError` (item 10: not in this phase's brief), and no `fileSystemWidth` clamp (decided).
  - Mallocs and Disk syscalls unchanged on the two threshold rows, once the planner's phase dictionary reserved room for
    the two new phases.
- **B2, BytesCompression:** `RAR5TestArchives` (internal target in `Tests/RAR5TestArchives`, types `package`, Bytes'
  `LittleEndianBytesReader` and `.leb128(truncatingOverflow: true)`) replaces both hand-rolled walks. A differential of
  the old test parser against it over every RAR file in `TestData` (1,004 files; 276 RAR5 archives parsed, 10,770
  entries) matched field for field before the old one was removed. 6h (`BytesWriter` in `RAR5StreamBuilder`) wasn't
  in this phase's brief.
- **What phase C adapts:** replace the six `.diskLifetimes` copies with `import DiskTesting` (each test file using it
  imports the module: `MemberImportVisibility`); adopt `WriterLocal`, `ReadAhead`, `Timestamp(windowsFileTime:)`,
  `ExpectedWork`, `run(…mappingDisk:)` and `flattened`. Nothing downstream broke: NativeRar, Native7z,
  NativeZipArchive, NativeAEA, NativeMacEncodings and NativeArchives build without warnings, and so does Nunarchiver
  (`mise run build`).
