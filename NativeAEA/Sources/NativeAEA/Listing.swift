public import BytesAsync
import BytesCompression
import BytesCompressionAsync
public import Disk

/// An entry of the archive, for listing.
public struct AAEntry: Sendable {
    public var header: AAEntryHeader
    public var path: String
    public var linkTarget: String?
    /// The file's size (a sparse one's with its holes).
    public var size: Int { header.data?.count ?? 0 }
}

/// Settings for reading segments: how many decode at once, how they're read, and what's checked.
public struct AEAReadOptions: Sendable {
    /// Options for a machine with `resources`, by default this one.
    public init(resources: SystemResources = .current) {
        self.resources = resources
    }

    /// The machine the choices left to the reader are made for: ``decodeThreads``, and through it ``extraBuffers``, and
    /// ``bufferBudget``.
    public var resources: SystemResources
    /// Segments (or blocks) decoded at once: one child task each. `nil` chooses by the format and where its bytes go
    /// (``decoders(for:into:)``).
    public var decodeThreads: Int?
    /// The decoded segments a reader that writes nothing holds beyond one per decoder, for each decoder, when
    /// ``extraBuffers`` is `nil`; `nil` chooses that too (``resolvedExtraBuffers(held:decoders:ofSegments:)``).
    public var extraBuffersPerDecoder: Int?

    /// ``decodeThreads``, or as many as keep busy decoding `format` (`nil`: stored) into `output` on ``resources``: all
    /// the cores with nothing written; as many as the writes take in otherwise (LZFSE 11 and LZMA every one of an M3
    /// Ultra's 32 for a tree of files; NativeArchives/RESULTS.md, "The sweeps behind the rules").
    ///
    /// - Parameter checked: Whether each block is authenticated and checksummed too, as an AEA segment is.
    package func decoders(for format: DecompressionFormat?, into output: DecodedOutput, checked: Bool = false) -> Int {
        if let decodeThreads { return max(1, decodeThreads) }
        // The time a byte takes: its decoding's, and its checks' (a stored block is all copying or checks).
        let checking = checked || format == nil ? 1 / Self.checkingRate : 0
        return resources.decoders(decodingAt: 1 / ((format.map { 1 / $0.decodingRate } ?? 0) + checking), into: output)
    }

    /// ``resources``, when the decoders are chosen for them rather than asked for.
    package var chosenResources: SystemResources? { decodeThreads == nil ? resources : nil }

    /// Bytes a second a core copies, or authenticates (HMAC-SHA256) and checksums: about SHA-256's on Apple silicon.
    private static let checkingRate = 2e9
    /// Decoded segments held at once beyond one per decoder: how far decoding may run ahead of what reads it. `nil`
    /// chooses by the reader (``resolvedExtraBuffers(held:decoders:)``).
    public var extraBuffers: Int?

    /// ``extraBuffers``, or one chosen by the reader when it's `nil`: 8 for an extraction (writers holding `held`
    /// buffers), twice the `decoders` for a reader that writes nothing (verifying, listing, decrypting to a file),
    /// within its budget (``resolvedBufferBudget(held:)``). Segments are consumed in order, and one several times slower
    /// than the rest (LZMA's time per byte varies 4x with content) keeps every buffer decoded after it: a short window
    /// stops each decoder that finishes ahead. Since the largest of the next segments are claimed first (2026-12-29), twice the
    /// decoders are as many as help: verifying Xcode 27.3 beta 2's `.aea` on 10 cores took 6.94 s with 20 and 6.95 with 30 (526 and
    /// 694 MB), 7.06 with 16, and its `.xip` 5.98 and 5.95 s. (In order it took three times, and four before that: NativeAEA/RESULTS.md,
    /// 2026-12-05, 2026-12-19.) An extraction is bound by the file system: there the deeper window changed nothing but the
    /// memory.
    ///
    /// An `.aea`'s segments take three times where more than 16 decode: on an M3 Ultra's 32 cores the slowest segments held up the others with twice, and
    /// two Xcodes' took 5 to 7% longer to verify (1.93 against 1.79 s, 1.96 against 1.87; four times gained no more). Their `.xip`s didn't (1.55 and 1.54 s).
    ///
    /// - Parameter ofSegments: Whether what's decoded are an `.aea`'s segments.
    package func resolvedExtraBuffers(held: Int, decoders: Int, ofSegments: Bool = false) -> Int {
        if let extraBuffers { return extraBuffers }
        if held > 0 { return 8 }
        // Clamped: `decodeThreads` is the caller's, and twice `Int.max` traps (a window past 8,192 segments is no
        // deeper in practice: the budget bounds it).
        return (extraBuffersPerDecoder ?? (ofSegments && decoders > 16 ? 3 : 2)) * min(max(1, decoders), 1 << 12)
    }

    /// Bytes of buffers decoding may take at once, or `nil` to have the reader choose (``resolvedBufferBudget(held:)``):
    /// decoded segments and blocks (writers' included), the decoders' read buffers, and a `pbz` stream's staging inside
    /// segments. When the archive's blocks are large (`pbz` and AEA allow 256 MiB), writers come down first (to as many
    /// as fit beside one decoder), then ``extraBuffers``, then ``decodeThreads`` (BytesCompressionAsync's
    /// `BlockBufferPool.sizing`); never below one decoder, one writer, and the walk's buffers, so a 256 MiB-block archive
    /// still takes about three blocks' worth. It's what a hostile archive can make decoding take (a 2.6 MB `.aar` of 256
    /// MiB blocks took 5.1 GB listing, 27 GB extracting, before the budget; a flat 2 GiB left 128 MiB segments at 2.0 GB
    /// on 10 cores).
    public var bufferBudget: Int?

    /// ``bufferBudget``, or one chosen by the reader when it's `nil`: an extraction's (writers holding `held` buffers),
    /// ``defaultBufferBudget``; a reader's that writes nothing, ``readerBufferBudget``.
    package func resolvedBufferBudget(held: Int) -> Int {
        bufferBudget ?? (held > 0 ? defaultBufferBudget : readerBufferBudget)
    }

    /// The budget of a `pbz` stream's blocks decoded from segments whose buffers take `segments` bytes: what those leave
    /// of ``resolvedBufferBudget(held:)``, and, when the budget is the reader's choice (``bufferBudget`` is `nil`), at
    /// least half of ``defaultBufferBudget``, so a deep window of large segments can't leave the blocks one decoder.
    package func blockBudget(held: Int, beside segments: Int) -> Int {
        let left = resolvedBufferBudget(held: held) - segments
        return bufferBudget == nil ? max(left, defaultBufferBudget / 2) : left
    }

    /// An extraction's budget: 64 MiB per core, at least 1 GiB, and at most an eighth of the memory (512 MiB where that's
    /// less). With 16 MiB blocks (Xcode's) the default
    /// counts take 594 MiB extracting on 10 cores (8 performance), 851 MiB on 16 (12), 1,557 MiB on 32 (24): about 48
    /// MiB a core, which this keeps (1 GiB on 10 cores, 2 GiB on 32).
    public var defaultBufferBudget: Int { resources.wholeUnitMemory }

    /// A budget for a reader that writes nothing (verifying, listing, decrypting to a file): room for its deeper window,
    /// 100 MiB per core (with 16 MiB blocks, a decoder's buffer and read buffer and four decoded blocks), at
    /// most an eighth of the memory, and at least ``defaultBufferBudget``: 3.1 GiB on 32 cores, the default where memory
    /// is short.
    package var readerBufferBudget: Int {
        max(defaultBufferBudget, min(resources.memory / 8, resources.cores &* (100 << 20)))
    }

    /// How segments' stored bytes are read, or `nil` to have the archive choose (``resolvedInput(encrypted:mappingCanFault:)``).
    public var input: SegmentInput?

    /// ``input``, or, when it's `nil`, a mapping for an archive that isn't encrypted on a volume where a mapping can't
    /// fault (an internal, local APFS or HFS+ volume: Disk's `InputFile.mappingCanFault`), and positioned reads
    /// otherwise. Mapped, decoders need no read buffer: 32 × 16 MiB less with Xcode's segments on 32 cores, at the same
    /// speed (NativeAEA/RESULTS.md, 2026-12-19). A mapping raises `SIGBUS`, which ends the process (the app expands
    /// several archives at once, from anywhere), when someone else truncates the file on FAT or exFAT
    /// (Disk/RESULTS.md, 2026-11-23), or when the volume goes away under it (an ejected external disk, a disk image on
    /// a network share, a network volume); there positioned reads, which fail with an error instead (a private copy, as
    /// Disk's `MappedFile` makes for truncation, costs the archive's size in time and space, the read buffers less).
    /// Decrypting needs a writable copy either way: an encrypted archive is read.
    package func resolvedInput(encrypted: Bool, mappingCanFault: Bool) -> SegmentInput {
        input ?? (encrypted || mappingCanFault ? .read : .mapped)
    }

    /// Check each segment's MAC (over its stored bytes) before decoding it.
    public var verifyMACs = true
    /// Check each segment's checksum (over its decoded bytes).
    public var verifyChecksums = true
    /// Tests' count of the segments decoded (``ContentReadCounter/segmentsDecoded``): `nil`, the default, costs a check
    /// per segment.
    package var decodeCounter: ContentReadCounter?
    /// Called as an extraction ends, however it ends, with the buffers not given back: ``AEAStatistics/unreleasedBuffers``, for
    /// one that throws too. For tests.
    package var onEnd: (@Sendable (_ unreleasedBuffers: Int) -> Void)?
}

/// An entry whose data can't be read, though the entries around it can: a sparse tar file whose map is wrong.
public struct DamagedEntry: Sendable {
    /// Its path, as the archive stores it.
    public var path: String
    public var error: AEAError
}

/// What a pass over an archive did.
public struct AEAStatistics: Sendable {
    /// Entries passed over for what's wrong with them, which stopped nothing: a listing's and a verification's always (the
    /// archive isn't intact), an extraction's when it goes on after a failure (the first is thrown otherwise).
    public var damagedEntries: [DamagedEntry] = []
    public var entries = 0
    public var files = 0
    public var directories = 0
    public var symbolicLinks = 0
    public var otherEntries = 0
    public var fileBytes = 0
    /// Files by on-disk compression (`AFT`): 0 when there's none.
    public var filesByDiskCompression: [UInt32: Int] = [:]
    /// Entries in hard-link clusters (every name of each file).
    public var hardLinks = 0
    public var withExtendedAttributes = 0
    public var withAccessControlLists = 0
    /// FIFOs, devices, and sockets made (``otherEntries`` counts them too), and entries skipped: sockets, whiteouts,
    /// doors, ports, metadata entries, and devices without root.
    public var specialFiles = 0
    public var skippedEntries = 0
    /// Entries left out of an extraction because another entry is the same item on the destination's volume (one path
    /// twice, or names the volume folds together), by `AEAExtractionOptions.disk.duplicates` (Disk's
    /// `ExtractionReport.duplicatesDropped`): later ones dropped (`.keepFirst`), earlier ones replaced (`.keepLast`).
    /// Counted among ``entries`` and done in the progress; directories that merge aren't counted.
    public var duplicatesDropped = 0
    /// An extraction's top-level names as planned (Disk's `ExtractionReport.topLevelNames`: each entry's first
    /// component, exact bytes, the root entry left out, dropped duplicates included): Archive Utility's count for
    /// publishing one item unwrapped (`Destination.publishUnwrapped(as:topLevel:)`).
    public var topLevelNames = TopLevelNames()
    /// Entries that failed without stopping the extraction (Disk's `ExtractionReport.failures`): duplicates refused by
    /// `.fail` when `AEAExtractionOptions.disk.stopsOnFirstFailure` is off (with it on, the first is thrown once
    /// everything else is extracted), and any entry's failure with it off.
    public var failures: [EntryFailure<Never>] = []
    /// What the volume couldn't hold (Disk's `ExtractionReport.shortfalls`): items unquarantined, hard links made as
    /// copies, items not made, flags dropped (exFAT and FAT have no hard links or FIFOs and keep few flags).
    public var shortfalls = VolumeShortfalls()
    /// Seconds from start to end.
    public var seconds = 0.0
    /// Seconds the decoders were busy, summed, and the part spent reading.
    public var decodeSeconds = 0.0
    public var readSeconds = 0.0
    /// Seconds the walker spent on its own (parsing, planning, creating directories), and waiting for segments.
    public var walkSeconds = 0.0
    /// Of ``walkSeconds``, the time it waited for decoded segments and for room in the writers' queue.
    public var walkWaitForSegments = 0.0
    public var walkWaitForWriters = 0.0
    /// The writers' busy time, summed (with `collectsTimings` in ``AEAExtractionOptions/disk``).
    public var writeSeconds = 0.0
    public var peakSegmentBuffers = 0
    /// Buffers still referenced after the pass, in every pool the decoding used: 0 unless something leaked (the tests
    /// check).
    public var unreleasedBuffers = 0
    /// Entries a filtered extraction's walks read (its walk and a second walk's for late files, each up to where it
    /// stopped): for tests that a complete selection stops reading.
    package var walkedEntries = 0
    /// Seconds per kind of writer work, summed across writers (Disk's `ExtractionReport.writerSeconds`, with
    /// `collectsTimings` in ``AEAExtractionOptions/disk``).
    public var writerWork: [WriterWork: Double] = [:]
    /// Seconds of each phase (Disk's `ExtractionReport.phaseSeconds`): `planning` (the walk), then the passes after
    /// the writers.
    public var phaseSeconds: [ExtractionPhase: Double] = [:]
}

public extension AEAArchive {
    /// Decodes every segment and calls `body` with each entry, in order.
    ///
    /// Runs off the caller's actor; decoders are child tasks, and `body` is called on the calling task, one entry at a
    /// time. Cancelling the task stops decoding and throws ``AEAError/cancelled``.
    ///
    /// - Returns: Counts and timings.
    @concurrent @discardableResult
    func forEachEntry(options: AEAReadOptions = .init(), _ body: @escaping (AAEntry) -> Void) async throws(AEAError) -> AEAStatistics {
        try await list(options, body)
    }

    /// Decodes and checks every segment and parses every entry, as ``forEachEntry(options:_:)`` does, without making
    /// an ``AAEntry`` (and its strings) for each: verification alone.
    ///
    /// - Returns: Counts and timings.
    /// - Throws: ``AEAError``: a failed check, a malformed stream, or cancellation.
    @concurrent @discardableResult
    func verify(options: AEAReadOptions = .init()) async throws(AEAError) -> AEAStatistics {
        try await list(options, nil)
    }

    private nonisolated(nonsending) func list(_ options: AEAReadOptions, _ body: ((AAEntry) -> Void)?) async throws(AEAError) -> AEAStatistics {
        let started = MonotonicClock.now
        var statistics = try await Lister.list(payload(options, heldBeyondDecoding: 0), body)
        statistics.seconds = MonotonicClock.seconds(since: started)
        return statistics
    }
}

/// Files counted by on-disk compression type (`AFT`: small numbers) in a fixed table, made into
/// ``AEAStatistics/filesByDiskCompression`` at the end: no hashing per file.
public struct DiskCompressionCounts: Sendable {
    private var small = InlineArray<16, Int>(repeating: 0)
    private var others: [UInt32: Int] = [:]

    public init() {}

    @inline(__always)
    public mutating func count(_ type: UInt32?) {
        let type = type ?? 0
        if type < 16 { small[Int(type)] += 1 } else { others[type, default: 0] += 1 }
    }

    public func add(to counts: inout [UInt32: Int]) {
        for type in 0..<16 where small[type] > 0 {
            counts[UInt32(type), default: 0] += small[type]
        }
        for (type, count) in others {
            counts[type, default: 0] += count
        }
    }
}

public enum Lister {
    /// Walks the stream `source` decodes (not yet running), calling `body` with each entry (`nil`: only verifying, no
    /// entries made).
    public nonisolated(nonsending) static func list(
        _ source: some ChunkSource, format: StreamFormat = .appleArchive, _ body: ((AAEntry) -> Void)?
    ) async throws(AEAError) -> AEAStatistics {
        try await list(source, format: format, package: nil, body)
    }

    nonisolated(nonsending) static func list(
        _ source: some ChunkSource, format: StreamFormat, package: PackageWalk?, reservesControl: Bool = false, _ body: ((AAEntry) -> Void)?
    ) async throws(AEAError) -> AEAStatistics {
        let started = MonotonicClock.now
        var sink = ListingSink(body: body)
        // A `.deb`'s control archive first, before the data's decoding starts.
        try await package?.walkControl(into: &sink, offsetBit: 0)
        let failure: AEAError? = await source.withDecoding { _ in
            do throws(AEAError) {
                try await source.prepare()
                if let package {
                    try await package.walkData(source, format: format, into: &sink, offsetBit: package.listingBit, reservesControl: reservesControl)
                } else {
                    try await format.walk(source, into: &sink)
                }
                return nil
            } catch {
                return error
            }
        }
        if let failure { throw failure }
        var statistics = sink.statistics
        sink.diskCompression.add(to: &statistics.filesByDiskCompression)
        statistics.seconds = MonotonicClock.seconds(since: started)
        statistics.decodeSeconds = Double(source.counters.busy.load(ordering: .relaxed)) / 1e9
        statistics.readSeconds = Double(source.counters.read.load(ordering: .relaxed)) / 1e9
        statistics.peakSegmentBuffers = source.pool.peakInUse.load(ordering: .relaxed)
        statistics.unreleasedBuffers = source.pools.reduce(0) { $0 + $1.buffersInUse }
        return statistics
    }
}

extension DamagedEntry {
    init(_ entry: AAEntryHeader, header: RawSpan, _ error: AEAError) {
        let path = entry.path.map { String(decoding: header.extracting($0.offset..<($0.offset + $0.count)), as: UTF8.self) }
        self.init(path: path ?? "", error: error)
    }
}

struct ListingSink: ArchiveSink, ~Copyable {
    /// Called with each entry; `nil` when only verifying (no ``AAEntry`` or strings are made).
    let body: ((AAEntry) -> Void)?
    var statistics = AEAStatistics()
    var diskCompression = DiskCompressionCounts()
    /// A listing holds no blobs: any size is read past.
    var maximumMetadataByteCount: Int { .max }

    nonisolated(nonsending) mutating func entry(_ entry: AAEntryHeader, header: RawSpan, buffer: Int) async throws(AEAError) {
        func string(_ range: AAHeaderRange?) -> String? {
            guard let range else { return nil }
            return String(decoding: header.extracting(range.offset..<(range.offset + range.count)), as: UTF8.self)
        }
        statistics.entries += 1
        switch entry.type {
        case .regularFile:
            statistics.files += 1
            // (Saturating: a sparse file's size is only the archive's word.)
            statistics.fileBytes = statistics.fileBytes.addingSaturating(entry.data?.count ?? 0)
            diskCompression.count(entry.diskCompression)
        case .directory: statistics.directories += 1
        case .symbolicLink: statistics.symbolicLinks += 1
        default: statistics.otherEntries += 1
        }
        if entry.hardLinkCluster != nil || entry.hardLinkTarget != nil { statistics.hardLinks += 1 }
        if entry.extendedAttributes != nil { statistics.withExtendedAttributes += 1 }
        if entry.accessControlList != nil { statistics.withAccessControlLists += 1 }
        if let body {
            body(AAEntry(header: entry, path: string(entry.path) ?? "", linkTarget: string(entry.linkTarget ?? entry.hardLinkTarget)))
        }
    }

    nonisolated(nonsending) mutating func data(_ bytes: RawSpan, offset: Int, fileOffset: Int, buffer: Int, segment: Int) async throws(AEAError) {}
    nonisolated(nonsending) mutating func damagedEntry(_ entry: AAEntryHeader, header: RawSpan, buffer: Int, _ problem: AEAError) async throws(AEAError) {
        try await self.entry(entry, header: header, buffer: buffer)
        statistics.damagedEntries.append(DamagedEntry(entry, header: header, problem))
    }

    nonisolated(nonsending) mutating func sparse(_ map: SparseMap) async throws(AEAError) {}
    nonisolated(nonsending) mutating func sparseData(_ bytes: RawSpan, offset: Int, storedOffset: Int, buffer: Int, segment: Int) async throws(AEAError) {}
    mutating func metadata(_ blob: AAMetadataBlob, _ bytes: RawSpan, offset: Int) throws(AEAError) {}
    nonisolated(nonsending) mutating func endEntry() async throws(AEAError) {}
    mutating func attachments(attributes: RawSpan, accessControlList: RawSpan, toPath path: RawSpan) throws(AEAError) {}
}
