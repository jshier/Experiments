import Bytes
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import CDiskLinux
import Glibc
#endif

/// How far an extraction has got: entries and bytes written so far, against the totals the caller expects (an
/// archive's entry and byte counts, when it has them). A client (an app's progress bar) reads it whenever it likes, a
/// few times a second from a timer, say; the writers never publish anything.
///
/// Each worker counts in a slot of its own, one relaxed atomic add per entry (and per piece of a large file), on a
/// cache line of its own; reading sums the slots. Measured: no difference in instructions per entry with and without
/// it (Disk/RESULTS.md).
///
/// ```swift
/// let progress = ExtractionProgress(expectedEntries: archive.entryCount, expectedBytes: archive.uncompressedSize)
/// var options = ExtractionSettings()
/// options.progress = progress
/// // A timer: progressView.value = progress.fractionCompleted ?? 0
/// ```
@safe
public final class ExtractionProgress: @unchecked Sendable {
    // Unchecked: `counters` is written only at `init` and `deinit`; in between, only through the atomics in it.

    /// One worker's counters: five `Atomic<Int>`s padded to 128 bytes, Apple silicon's line. The progress makes the 64
    /// in one block aligned to 128 bytes (one allocation, not an object each), so each has a line of its own.
    struct Counters: ~Copyable {
        let entries = Atomic<Int>(0)
        let bytes = Atomic<Int>(0)
        /// The finished files' sizes (``ExtractionProgress/finishedBytes``).
        let finished = Atomic<Int>(0)
        /// Their stored bytes less their sizes: 0 for a plain file, so only a compressed one adds to it
        /// (``ExtractionProgress/storedBytes`` is `finished` plus this).
        let storedLessFinished = Atomic<Int>(0)
        /// The codecs of the files stored compressed, a bit each (``DiskCodec/progressBit``).
        let codecBits = Atomic<Int>(0)
        // Padding: 11 words, to the line's 128 bytes.
        private let padding = InlineArray<11, Int>(repeating: 0)
    }

    /// One worker's counters (``slot(_:)``), in the progress's block, which the slot keeps alive.
    @safe
    public struct Slot: @unchecked Sendable {
        // Unchecked: `counters` points into `owner`'s block, freed only when `owner` (kept here) goes; the counters
        // are atomics.
        private let owner: ExtractionProgress
        private let counters: UnsafeMutablePointer<Counters>

        init(_ owner: ExtractionProgress, _ counters: UnsafeMutablePointer<Counters>) {
            self.owner = owner
            // Unsafe: keeps a pointer into `owner`'s block. Safe: `owner` is kept with it.
            unsafe self.counters = counters
        }

        // Wrapping adds: one `stadd` each, where a checked `add` is a compare-and-swap loop with an overflow check (7
        // instructions). The counts are sums of sizes and entries: they don't come near `Int.max`.
        // Unsafe (each `counters.pointee` below): the slot's counters. Safe: initialized in `owner`'s block, which
        // lives as long as this slot (above); only their atomics are used.
        @inline(__always)
        public func add(entries count: Int, bytes byteCount: Int) {
            if count != 0 { unsafe counters.pointee.entries.wrappingAdd(count, ordering: .relaxed) }
            if byteCount != 0 { unsafe counters.pointee.bytes.wrappingAdd(byteCount, ordering: .relaxed) }
        }

        /// A regular file finished, its stored form final: its entry, `byteCount` bytes of contents not counted yet
        /// (`add(entries:bytes:)`'s), its size, and how it's stored. On the slot's own line: one relaxed add more than
        /// `add(entries:bytes:)` for a plain file; for a compressed one, another and a load (the codec's bit is set
        /// only the first time).
        @inline(__always)
        func addFile(bytes byteCount: Int, size: Int, stored: StoredSize) {
            unsafe counters.pointee.entries.wrappingAdd(1, ordering: .relaxed)
            if byteCount != 0 { unsafe counters.pointee.bytes.wrappingAdd(byteCount, ordering: .relaxed) }
            if size != 0 { unsafe counters.pointee.finished.wrappingAdd(size, ordering: .relaxed) }
            let extra = stored.bytes &- size
            if extra != 0 { unsafe counters.pointee.storedLessFinished.wrappingAdd(extra, ordering: .relaxed) }
            if stored.codecBit != 0, unsafe counters.pointee.codecBits.load(ordering: .relaxed) & stored.codecBit == 0 {
                unsafe counters.pointee.codecBits.bitwiseOr(stored.codecBit, ordering: .relaxed)
            }
        }

        /// A finished file's stored bytes changed by `delta` (the kernel decompressed it).
        func addStored(_ delta: Int) {
            if delta != 0 { unsafe counters.pointee.storedLessFinished.wrappingAdd(delta, ordering: .relaxed) }
        }
    }

    /// What the extraction is doing, for a client to say ("Finishing", "Stopping"): set by `Extraction.run` and by the
    /// code around it (opening an archive, publishing, discarding). One relaxed atomic, read with the counters.
    public enum Stage: UInt8, Sendable, Hashable {
        /// Opening the archive, making the destination.
        case preparing
        /// Waiting to start: other expansions take what the machine or the destination's volume has.
        case waiting
        /// Planning and writing entries (`Extraction.run`).
        case extracting
        /// The passes after the writers: links, metadata, directories.
        case finishing
        /// Moving a staging directory into place.
        case publishing
        /// Stopping and setting aside what was made (a failure or a cancellation).
        case discarding
        /// Over: ``readings(every:)`` ends after the reading that says so.
        case done
    }

    /// Slots handed to workers by index (wrapping).
    static var slotCount: Int { 64 }
    /// Apple silicon's cache line: the counters' alignment and stride.
    package static var lineBytes: Int { 128 }
    /// One slot's counters' stride in the block.
    package static var countersStride: Int { MemoryLayout<Counters>.stride }
    /// The slots' counters, ``slotCount`` of them, a line each.
    private let counters: UnsafeMutablePointer<Counters>
    private let expected: Mutex<(entries: Int, bytes: Int)>
    private let stageValue = Atomic<UInt8>(Stage.preparing.rawValue)

    /// Progress against `expectedEntries` and `expectedBytes` (0: unknown).
    public init(expectedEntries: Int = 0, expectedBytes: Int = 0) {
        let block = UnsafeMutableRawPointer.allocate(byteCount: Self.slotCount * Self.countersStride, alignment: Self.lineBytes)
        // Unsafe: binds the block to the counters. Safe: `slotCount` counters' bytes at the line's alignment (their
        // stride is the line), just allocated, owned by the progress and freed in `deinit`.
        unsafe counters = block.bindMemory(to: Counters.self, capacity: Self.slotCount)
        for index in 0..<Self.slotCount {
            // Unsafe: initializes counters `index`. Safe: within the block, each once.
            unsafe (counters + index).initialize(to: Counters())
        }
        expected = Mutex((expectedEntries, expectedBytes))
    }

    deinit {
        // Unsafe: deinitializes the counters and frees the block. Safe: `init`'s, every one initialized there; no slot
        // outlives the progress (each keeps it).
        unsafe counters.deinitialize(count: Self.slotCount)
        unsafe counters.deallocate()
    }

    /// `body`'s value for every slot's counters, combined with `combine`.
    @inline(__always)
    private func sum(_ combine: (Int, Int) -> Int = (+), _ body: (borrowing Counters) -> Int) -> Int {
        var total = 0
        for index in 0..<Self.slotCount {
            // Unsafe: reads counters `index`. Safe: initialized in `init`, alive until `deinit`.
            total = combine(total, body(unsafe counters[index]))
        }
        return total
    }

    /// What the extraction is doing now. Acquiring: a reading that sees a stage sees the counts made before it was set.
    public var stage: Stage { Stage(rawValue: stageValue.load(ordering: .acquiring)) ?? .preparing }

    /// Says what the extraction is doing now (releasing: the counts before it are seen with it). `Extraction.run` sets
    /// ``Stage/extracting`` and ``Stage/finishing``; the code around it sets the rest, ``Stage/done`` included (which
    /// ends ``readings(every:)``): `NativeArchives`' expansion and the command-line tools do.
    public func setStage(_ stage: Stage) {
        stageValue.store(stage.rawValue, ordering: .releasing)
    }

    /// Sets the totals, when they're learned after the extraction starts.
    public func setExpected(entries: Int, bytes: Int) {
        expected.withLock { $0 = (entries, bytes) }
    }

    /// Adds to the totals: a client learning them as it goes (archives added one at a time). Negative counts take
    /// entries back off (ones it then skipped).
    /// The totals saturate at `Int.max` (and `Int.min`) rather than overflow: they're the archives' claims, which a
    /// damaged or hostile archive makes as large as it likes.
    public func addExpected(entries: Int, bytes: Int) {
        expected.withLock { $0 = ($0.entries.addingSaturating(entries), $0.bytes.addingSaturating(bytes)) }
    }

    /// Entries made so far: directories, files, links, and special files.
    public var entries: Int { sum { $0.entries.load(ordering: .relaxed) } }

    /// Bytes of file contents written so far (before compression), with the resource forks sources write
    /// (``FileOutput/writeResourceFork(_:)``, counted when their file is done).
    public var bytes: Int { sum { $0.bytes.load(ordering: .relaxed) } }

    /// Bytes of the files finished so far, at their own sizes (the files counted in ``storedBytes``).
    ///
    /// Each regular file the extraction writes counts once, when its stored form is final: whole, streamed, in pieces,
    /// or prepared with others. A resource fork its source wrote counts in its size, and as stored. Not counted: files
    /// not written (skipped, superseded, dropped, failed), and hard links, even those a volume without them gets as
    /// copies. A file a later one replaces (``DuplicatePolicy/keepLast``) stays counted, as in ``bytes``.
    public var finishedBytes: Int { sum { $0.finished.load(ordering: .relaxed) } }

    /// The same files' bytes as stored: a plain file's size, an APFS-compressed file's `com.apple.decmpfs` attribute
    /// (header and inline data) plus its resource fork. Not allocation blocks.
    ///
    /// A compressed file the kernel decompresses afterwards (a resource fork among its attachments) counts at its size
    /// from then on. A one-chunk file stored inline can take more bytes than its own (the 16-byte header).
    public var storedBytes: Int {
        sum { $0.finished.load(ordering: .relaxed) + $0.storedLessFinished.load(ordering: .relaxed) }
    }

    /// The codecs of the files stored compressed so far (one decompressed afterwards by the kernel leaves its codec here).
    public var codecs: Set<DiskCodec> { DiskCodec.codecs(bits: sum(|) { $0.codecBits.load(ordering: .relaxed) }) }

    /// Every slot's counters summed, in one pass.
    private func totals() -> (entries: Int, bytes: Int, finished: Int, stored: Int, codecBits: Int) {
        var totals = (entries: 0, bytes: 0, finished: 0, stored: 0, codecBits: 0)
        for index in 0..<Self.slotCount {
            // Unsafe: reads counters `index`. Safe: initialized in `init`, alive until `deinit`.
            let slot = unsafe counters + index
            let finished = unsafe slot.pointee.finished.load(ordering: .relaxed)
            totals.entries += unsafe slot.pointee.entries.load(ordering: .relaxed)
            totals.bytes += unsafe slot.pointee.bytes.load(ordering: .relaxed)
            totals.finished += finished
            totals.stored += unsafe finished + slot.pointee.storedLessFinished.load(ordering: .relaxed)
            totals.codecBits |= unsafe slot.pointee.codecBits.load(ordering: .relaxed)
        }
        return totals
    }

    public var expectedEntries: Int { expected.withLock { $0.entries } }
    public var expectedBytes: Int { expected.withLock { $0.bytes } }

    /// The furthest fraction any ``read(entryWeight:)`` has returned, as its bit pattern (non-negative doubles order as
    /// their bit patterns do), so readings never go back.
    private let furthest = Atomic<UInt64>(0)

    /// One reading of the counters and totals, with the fraction done.
    public struct Reading: Sendable, Equatable {
        /// Entries made so far.
        public var entries: Int
        /// Bytes of file contents written so far (before compression).
        public var bytes: Int
        /// The totals expected (0: not known).
        public var expectedEntries: Int
        public var expectedBytes: Int
        /// Done, from 0 to 1, by bytes and entries together; `nil` when neither total is known. Never less than an
        /// earlier reading's.
        public var fraction: Double?
        /// What the extraction was doing.
        public var stage: Stage
        /// Bytes of the files finished so far, at their own sizes (``ExtractionProgress/finishedBytes``).
        public var finishedBytes: Int
        /// The same files' bytes as stored (``ExtractionProgress/storedBytes``).
        public var storedBytes: Int
        /// The codecs of the files stored compressed so far (``ExtractionProgress/codecs``).
        public var codecs: Set<DiskCodec>

        public init(
            entries: Int = 0, bytes: Int = 0, expectedEntries: Int = 0, expectedBytes: Int = 0, fraction: Double? = nil,
            stage: Stage = .preparing, finishedBytes: Int = 0, storedBytes: Int = 0, codecs: Set<DiskCodec> = []
        ) {
            self.entries = entries
            self.bytes = bytes
            self.expectedEntries = expectedEntries
            self.expectedBytes = expectedBytes
            self.fraction = fraction
            self.stage = stage
            self.finishedBytes = finishedBytes
            self.storedBytes = storedBytes
            self.codecs = codecs
        }
    }

    /// A reading every `interval` (the first at once), until the stage is ``Stage/done`` (that reading is the last) or
    /// the task iterating is cancelled: what a command-line tool's progress line and an app's poll read. Nothing is
    /// published per entry; each reading sums the slots. Disk never sets ``Stage/done`` itself (it doesn't know whether
    /// more archives follow): the code driving the extraction does, or cancels the iterating task.
    public func readings(every interval: Duration) -> AsyncStream<Reading> {
        readings(every: interval, clock: ContinuousClock())
    }

    /// ``readings(every:)`` on `clock` (a test's).
    public func readings(every interval: Duration, clock: some Clock<Duration>) -> AsyncStream<Reading> {
        let state = ReadingsState()
        return AsyncStream(unfolding: { [self] in
            switch state.step.add(1, ordering: .relaxed).oldValue {
            case 0: break
            case _ where state.ended.load(ordering: .relaxed): return nil
            default:
                do { try await clock.sleep(for: interval) } catch { return nil }
            }
            let reading = read()
            if reading.stage == .done { state.ended.store(true, ordering: .relaxed) }
            return reading
        })
    }

    /// A readings stream's own state: whether it has yielded its first reading, and its last.
    private final class ReadingsState: Sendable {
        let step = Atomic<Int>(0)
        let ended = Atomic<Bool>(false)
    }

    /// The bytes written per second, from readings taken at a fixed interval: what a progress line or row shows.
    ///
    /// Bytes are the counter's (each file's own bytes as its writer finishes them, before any APFS compression), so a
    /// compressed archive reads faster than the archive file is consumed, and entries without contents (directories,
    /// links, a `.xip`'s hard links) add nothing: the rate falls while they're made. The window is ``windowTicks``
    /// readings: long enough to smooth the writers' bursts (a large file lands at once), short enough to follow a change.
    public enum Rate {
        /// The intervals a rate is averaged over (2 s at 250 ms).
        public static let windowTicks = 8

        /// `samples` with `bytes` appended, trimmed to the window (one more sample than intervals).
        public static func recording(_ bytes: Int, in samples: [Int]) -> [Int] {
            var samples = samples
            samples.append(bytes)
            if samples.count > windowTicks + 1 { samples.removeFirst(samples.count - windowTicks - 1) }
            return samples
        }

        /// The rate over `samples` (the counter at successive readings, oldest first, `interval` apart): `nil` with
        /// fewer than two samples, or if the counter went backwards (an extraction started over).
        public static func bytesPerSecond(samples: [Int], interval: Duration) -> Double? {
            guard samples.count >= 2, let first = samples.first, let last = samples.last, last >= first else { return nil }
            let seconds = Double(samples.count - 1) * (interval / .seconds(1))
            guard seconds > 0 else { return nil }
            return Double(last - first) / seconds
        }
    }

    /// What an entry weighs against bytes of contents in ``read(entryWeight:)``: 64 KiB. Roughly what making one costs
    /// (Xcode's archives on an M3 Ultra: about 30,000 entries a second where contents are written at 1.5 to 2.5 GB a
    /// second); it only has to keep a bar moving at a believable pace through both kinds of work.
    public static let defaultEntryWeight = 65_536

    /// The counters and totals, and the fraction done by both together.
    ///
    /// Bytes alone leave out the work that writes none: a `.xip`'s hard links (a third of Xcode's expansion, during
    /// which a bar by bytes sat full), symbolic links, and directories. Entries alone would stall on a large file. So
    /// each entry counts as `entryWeight` bytes on both sides of the ratio (``fraction(entries:of:bytes:of:entryWeight:)``).
    ///
    /// The totals change under a running extraction (an estimate of the bytes, then exact counts once an archive has
    /// been walked; more as archives are added), and the fraction with them: a reading's fraction is never less than
    /// an earlier one's (kept in an atomic, whatever the weight), so a bar never goes back. Several clients may read.
    public func read(entryWeight: Int = ExtractionProgress.defaultEntryWeight) -> Reading {
        // The stage first: counts loaded after it include everything counted before it was set (a final `done` reading
        // has the final counts).
        let stage = stage
        let (entryTotal, byteTotal) = expected.withLock { $0 }
        let totals = totals()
        var reading = Reading(
            entries: totals.entries, bytes: totals.bytes, expectedEntries: entryTotal, expectedBytes: byteTotal, stage: stage,
            finishedBytes: totals.finished, storedBytes: totals.stored, codecs: DiskCodec.codecs(bits: totals.codecBits)
        )
        if let fraction = Self.fraction(entries: reading.entries, of: entryTotal, bytes: reading.bytes, of: byteTotal, entryWeight: entryWeight) {
            let (_, kept) = furthest.max(fraction.bitPattern, ordering: .relaxed)
            reading.fraction = Double(bitPattern: kept)
        }
        return reading
    }

    /// How far along an extraction is, from 0 to 1, by its bytes and its entries together: `nil` when neither total is
    /// known, by whichever is when only one is. Counts past a total (counters run ahead of an estimate) count as the
    /// total; negative ones as none.
    ///
    /// - Parameters:
    ///   - entries: Entries made so far.
    ///   - expectedEntries: The entries in all (0: not known).
    ///   - bytes: Bytes of contents written so far.
    ///   - expectedBytes: The bytes in all (0: not known).
    ///   - entryWeight: What an entry counts as, in bytes.
    public static func fraction(
        entries: Int, of expectedEntries: Int, bytes: Int, of expectedBytes: Int, entryWeight: Int = defaultEntryWeight
    ) -> Double? {
        guard expectedEntries > 0 || expectedBytes > 0 else { return nil }
        let weight = Double(max(0, entryWeight))
        let done = (expectedBytes > 0 ? Double(max(0, min(bytes, expectedBytes))) : 0)
            + (expectedEntries > 0 ? Double(max(0, min(entries, expectedEntries))) * weight : 0)
        let total = Double(max(0, expectedBytes)) + Double(max(0, expectedEntries)) * weight
        guard total > 0 else { return nil }
        return min(1, max(0, done / total))
    }

    /// The fraction done, as ``read(entryWeight:)`` reads it (bytes and entries, entries weighing 64 KiB; never going
    /// back); `nil` with no totals.
    public var fractionCompleted: Double? { read().fraction }

    /// Worker `index`'s slot.
    @inline(__always)
    public func slot(_ index: Int) -> Slot {
        // Unsafe: counters `index` (wrapping), for the slot. Safe: within the block (`slotCount` is 64), alive as long
        // as the slot, which keeps the progress.
        unsafe Slot(self, counters + (index & (Self.slotCount - 1)))
    }
}

/// Defaults derived from the machine.
public enum DiskDefaults {
    /// Performance cores (`hw.perflevel0.physicalcpu`; all cores where there are no levels).
    static let performanceCores: Int = {
        #if !canImport(Darwin)
        // Linux: the CPUs this process may run on (`sched_getaffinity`: a container's or `taskset`'s share).
        let count = disk_cpu_count()
        return count > 0 ? Int(count) : 4
        #else
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        // Unsafe: `sysctlbyname` writes through pointers to `count` and `size`. Safe: locals that outlive the call;
        // `size` is `count`'s size, so at most an `Int32` is written (both of these integer values are `Int32`s).
        if unsafe sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 { return Int(count) }
        // Unsafe: `sysctlbyname` again, the same pointers. Safe: as above (`size` is still at most 4).
        if unsafe sysctlbyname("hw.physicalcpu", &count, &size, nil, 0) == 0, count > 0 { return Int(count) }
        return 4
        #endif
    }()

    /// Writers: one per performance core (compression is CPU work; queue-fed workers gain from more).
    public static var writers: Int { performanceCores }

    /// File system lanes (threads in file system calls at once): a quarter of the performance cores, from 2 to 5. Measured
    /// on the M3 Ultra (24 performance cores) extracting Xcode with the lanes (2026-12-05, Disk/RESULTS.md): system time
    /// grows with every lane (plain: 15.9 s at 4, 21.1 s at 6, 36.1 s at 12), and 5 is the fastest or equal to it plain,
    /// compressed, and quarantined (compressed: 4: 7.62 s, 5: 7.36 s, 6: 7.51 s, 8: 7.97 s). Before the lanes, with a
    /// permit for each call, 6 was (4: 11.2 s, 6: 9.9 s, 8: 10.5 s). Other machines aren't measured: set
    /// ``ExtractionSettings/fileSystemWidth`` to tune.
    public static var fileSystemWidth: Int { min(5, max(2, performanceCores / 4)) }

    /// Workers in the passes after the writers (``ExtractionSettings/passWidth``): the performance cores of one cluster
    /// (`hw.perflevel0.cpusperl2`), at least 2; ``fileSystemWidth`` where the system doesn't say. Measured on the M3
    /// Ultra (6 cores to a cluster, 2026-12-18, Disk/RESULTS.md): `linkat`, file creation, and `mkdirat` from threads
    /// of their own peak at 6 threads and fall at 7 (links 12.8 K/s at 6, 8.7 K/s at 7), and the Xcode RC's hard links
    /// took 2.8 s at 6 against 3.1 s at 5 and 3.5 s at 7–8. The writers' lanes stay at ``fileSystemWidth``: with
    /// decoders running, 6 lanes were slower there (an SDK tarball 163–181 → 179–206 ms). That a cluster is the limit
    /// is inferred from one machine; set ``ExtractionSettings/passWidth`` to tune.
    public static var passWidth: Int { performanceClusterCores.map { max(2, $0) } ?? fileSystemWidth }

    /// Performance cores sharing an L2 cache (`hw.perflevel0.cpusperl2`), or `nil` where the system doesn't say.
    static let performanceClusterCores: Int? = {
        #if canImport(Darwin)
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        // Unsafe: `sysctlbyname` writes through pointers to `count` and `size`. Safe: locals that outlive the call;
        // `size` is `count`'s size, so at most an `Int32` is written.
        if unsafe sysctlbyname("hw.perflevel0.cpusperl2", &count, &size, nil, 0) == 0, count > 0 { return Int(count) }
        #endif
        return nil
    }()

    /// Raises the process's soft descriptor limit as far as the system allows (directory descriptors).
    static func raiseDescriptorLimit() {
        var limit = rlimit()
        #if !canImport(Darwin)
        // Linux: the hard limit is the whole allowance (no per-process ceiling below it).
        let resource = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
        // Unsafe: `getrlimit` writes through a pointer to `limit`. Safe: a local `rlimit`, the type the call fills.
        guard unsafe getrlimit(resource, &limit) == 0, limit.rlim_cur < limit.rlim_max else { return }
        limit.rlim_cur = limit.rlim_max
        // Unsafe: `setrlimit` reads through a pointer to `limit`. Safe: the local `rlimit`, read during the call.
        _ = unsafe setrlimit(resource, &limit)
        #else
        // Unsafe: `getrlimit` writes through a pointer to `limit`. Safe: a local `rlimit`, the type the call fills.
        guard unsafe getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        var perProcess: Int32 = 0
        var size = MemoryLayout<Int32>.size
        // Unsafe: `sysctlbyname` writes through pointers to `perProcess` and `size`. Safe: locals that outlive the
        // call; `size` is `perProcess`'s size, so at most an `Int32` (this value's type) is written.
        let maximum = unsafe sysctlbyname("kern.maxfilesperproc", &perProcess, &size, nil, 0) == 0 ? rlim_t(perProcess) : limit.rlim_max
        let wanted = min(limit.rlim_max, maximum)
        if limit.rlim_cur < wanted {
            limit.rlim_cur = wanted
            // Unsafe: `setrlimit` reads through a pointer to `limit`. Safe: the local `rlimit`, read during the call.
            _ = unsafe setrlimit(RLIMIT_NOFILE, &limit)
        }
        #endif
    }
}
