public import Bytes
import BytesCompression
import BytesCompressionAsync
import Disk
import Synchronization

// Reading entries' contents into a consumer's bodies (Bytes' `ContentFlow`, `ContentCheck`, `ContentWindow`): the
// primitive NativeArchives' `AppleReading` adapts to its sinks. The stream formats (`.aea`, `.aar`, `.xip`, tar, cpio)
// have no index: one walk, with the walkers extraction and listing use, into `ContentReadSink`, which asks the caller
// about each header and gives the bodies of those it reads. A lone compressed file is one entry.

/// What a contents read does with an entry, given its header.
public enum EntryDecision: Sendable, Hashable {
    /// Give its start, its contents, and its end to the bodies.
    case read
    /// Pass it: its data is read past (decoded and dropped where the stream is compressed), never given.
    case skip
    /// End the walk now: the read returns `true`.
    case stopWalk
}

/// An entry's kind, as a contents read reports it.
public enum StreamEntryKind: Sendable, Hashable {
    case file, directory, symbolicLink
    /// A tar hard link (type `1`): no data of its own; ``StreamEntryHeader/linkTarget`` names the earlier entry.
    case hardLink
    /// A FIFO, device, socket, or another type.
    case other
}

/// Where an entry is in the decoded stream (the Apple Archive, tar, or cpio bytes after decryption and decompression):
/// what going back to an entry by location needs.
public struct StreamEntryLocation: Sendable, Hashable {
    /// Its header's offset (tar: the entry's own 512-byte header, after any pax or long-name records; the first of those where
    /// they hold its size or its map), or -1 where the walker gives it out of place (a cpio hard link's names held until the name carrying its data).
    public var headerOffset: Int
    /// Its data's offset (-1 when ``headerOffset`` is), and its size in the stream (-1 when unknown: a lone compressed file's;
    /// a sparse tar file's without its holes).
    public var dataOffset: Int
    public var dataSize: Int

    public init(headerOffset: Int, dataOffset: Int, dataSize: Int) {
        self.headerOffset = headerOffset
        self.dataOffset = dataOffset
        self.dataSize = dataSize
    }
}

/// One entry of a stream format, as a contents read gives it: no strings, nothing allocated. ``path`` and
/// ``linkTarget`` are ranges of the name bytes given beside the header to `selecting` (valid only for that call).
public struct StreamEntryHeader: Sendable, Hashable {
    /// Its place in the order the walker gives entries: archive order, except that a cpio hard link's names that come
    /// before its data are given after the name carrying it.
    public var index: Int
    public var kind: StreamEntryKind
    /// The Apple Archive type the walker gave (tar's and cpio's mapped to it).
    public var type: AAEntryType?
    /// Its data's size (0 without data); `nil` when unknown until decoded (a lone compressed file).
    public var size: Int?
    public var modificationTime: Timestamp?
    /// Permissions: the low 12 bits of `st_mode`.
    public var mode: UInt16?
    /// An Apple Archive or cpio hard-link cluster: every name of one file carries it, and one of them its data.
    public var hardLinkCluster: UInt64?
    /// The path's bytes, as stored (`./` and a trailing `/` dropped as the walkers drop them).
    public var path: Range<Int>
    /// A symbolic link's target, or a tar hard link's earlier path.
    public var linkTarget: Range<Int>?
    public var location: StreamEntryLocation

    public init(
        index: Int, kind: StreamEntryKind, type: AAEntryType?, size: Int?, modificationTime: Timestamp?, mode: UInt16?,
        hardLinkCluster: UInt64?, path: Range<Int>, linkTarget: Range<Int>?, location: StreamEntryLocation
    ) {
        self.index = index
        self.kind = kind
        self.type = type
        self.size = size
        self.modificationTime = modificationTime
        self.mode = mode
        self.hardLinkCluster = hardLinkCluster
        self.path = path
        self.linkTarget = linkTarget
        self.location = location
    }
}

/// Blocks the walker took from the decoding (segments, `pbz` blocks, slices), and an `.aea`'s segments decoded: for
/// tests that a stopped read stops decoding.
package final class ContentReadCounter: Sendable {
    package let blocksTaken = Atomic<Int>(0)
    /// An `.aea`'s segments decoded (``AEAReadOptions/decodeCounter``), counted as each finishes, before its checksum.
    package let segmentsDecoded = Atomic<Int>(0)

    package init() {}
}

/// The damaged entries an archive's walks met, by where their headers are: each once, however often it's walked.
final class DamagedEntries: Sendable {
    private let found = Mutex<[Int: DamagedEntry]>([:])

    var all: [DamagedEntry] { found.withLock { entries in entries.sorted { $0.key < $1.key }.map(\.value) } }

    func add(_ entry: DamagedEntry, at headerOffset: Int) {
        found.withLock { $0[headerOffset] = entry }
    }
}

/// What vouches for a stream format's entries' bytes.
enum ContentAssurance {
    /// Every segment's MAC, or its checksum, checked before the walker sees it (`.aea`).
    case authenticated
    /// Each decoded block's own check (``DecodedBlock/check``): an entry is checked when every block holding its bytes
    /// was ``BlockCheck/verified`` (a `.xip`'s pbzx blocks: xz's CRC-32 or CRC-64).
    case blocks
    /// Nothing (plain and `pbz` `.aar`, tar, cpio; compressed streams' checks come only at their ends).
    case none
}

extension ContentAssurance {
    /// An entry's check once its bytes were given (`given` of them): `.checked` means every byte given was verified.
    /// Segments' MACs and blocks' checks run before their bytes are used, so they cover the bytes given whatever the
    /// range (with blocks, when every block given was verified: `allVerified`; an entry given no bytes spans no block).
    /// With nothing checked per block, decoding that stopped before the entry's end (`stoppedEarly`: the range ended,
    /// or wanted none of it) is `.partialRange`.
    func check(stoppedEarly: Bool, given: Int, allVerified: Bool, verifies: Bool) -> ContentCheck<AEAError> {
        switch self {
        case .authenticated: .wholeEntry(verifies: verifies, matched: true, failure: { .cancelled })
        case .blocks: .wholeEntry(verifies: verifies, matched: given > 0 && allVerified ? true : nil, failure: { .cancelled })
        case .none: stoppedEarly ? .partialRange : .wholeEntry(verifies: verifies, matched: nil, failure: { .cancelled })
        }
    }
}

/// The block the walker took last, and what vouched for it: the source writes it as it hands the block on, the sink
/// reads it when the walker gives that block's bytes (the walker gives only the newest block's).
final class BlockLedger: Sendable {
    let index = Atomic<Int>(-1)
    let check = Atomic<UInt8>(BlockCheck.unknown.rawValue)

    init() {}
}

/// A chunk source passed through, counting the blocks the walker takes and noting each one's check.
final class ObservedSource<Base: ChunkSource>: OrderedBlockSource, Sendable {
    typealias Failure = AEAError
    let base: Base
    let counter: ContentReadCounter?
    let ledger: BlockLedger

    init(_ base: Base, counter: ContentReadCounter?, ledger: BlockLedger) {
        self.base = base
        self.counter = counter
        self.ledger = ledger
    }

    var pool: BlockBufferPool { base.pool }
    var pools: [BlockBufferPool] { base.pools }
    var counters: BlockDecodingCounters { base.counters }
    nonisolated(nonsending) func run() async { await base.run() }
    nonisolated(nonsending) func prepare() async throws(AEAError) { try await base.prepare() }

    nonisolated(nonsending) func nextBlock() async throws(AEAError) -> DecodedBlock? {
        guard let block = try await base.nextBlock() else { return nil }
        counter?.blocksTaken.add(1, ordering: .relaxed)
        ledger.index.store(block.index, ordering: .relaxed)
        ledger.check.store(block.check.rawValue, ordering: .relaxed)
        return block
    }

    func stop(_ failure: AEAError?) { base.stop(failure) }
    func releaseUnconsumed() { base.releaseUnconsumed() }
}

/// The walkers' sink for a contents read: each header to `decide`, and the bodies of the entries it reads.
///
/// A stop (a body's `.stop`, `decide`'s `.stopWalk`) is thrown as ``AEAError/cancelled`` with ``stopped`` set: the
/// walk and the decoding end as on any failure, and the read returns normally.
struct ContentReadSink: ArchiveSink, ~Copyable {
    enum State { case idle, reading, rangeEnded, skipped }

    let decide: (StreamEntryHeader, RawSpan) -> EntryDecision
    let begin: (StreamEntryHeader) -> ContentFlow
    let piece: (RawSpan) -> ContentFlow
    let end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    let range: Range<Int>?
    let verifies: Bool
    let assurance: ContentAssurance
    let ledger: BlockLedger
    var index = 0
    var nextHeaderOffset = -1
    var current: StreamEntryHeader?
    var state = State.idle
    var window = ContentWindow(range: nil, size: 0)
    /// A block holding the current entry's bytes wasn't verified by a check of its own.
    var unchecked = false
    var stopped = false
    /// Where the archive keeps the damaged entries it meets; `nil`: one ends the read.
    var damaged: DamagedEntries?
    /// What's wrong with the current entry: no bytes come.
    var problem: AEAError?
    /// Added to header offsets for ``damaged`` (a walk that starts at an entry).
    var damagedBase = 0
    /// The current entry's map, while it's a sparse file being read, and the place in its stored bytes.
    var sparseMap: SparseMap?
    var sparseCursor = SparseMap.Cursor()
    /// What a sparse file's holes are given as: made at the first.
    var zeros: [UInt8] = []

    /// Blobs aren't kept: any size is read past.
    var maximumMetadataByteCount: Int { .max }
    /// `._NAME` entries are entries like any other here (the archive layer merges them, if it does).
    var maximumAppleDoubleByteCount: Int { 0 }

    mutating func entryStarts(at offset: Int) {
        nextHeaderOffset = offset
    }

    mutating func stop() -> AEAError {
        stopped = true
        return .cancelled
    }

    nonisolated(nonsending) mutating func entry(_ entry: AAEntryHeader, header: RawSpan, buffer: Int) async throws(AEAError) {
        let headerOffset = nextHeaderOffset
        nextHeaderOffset = -1
        let size = entry.data?.count ?? 0
        let kind: StreamEntryKind = switch entry.type {
        // A tar hard link (an earlier path), or a cluster's name without its data (the name carrying it has the same
        // cluster and is a file).
        case .regularFile?: entry.hardLinkTarget != nil || (entry.hardLinkCluster != nil && size == 0) ? .hardLink : .file
        case .directory?: .directory
        case .symbolicLink?: .symbolicLink
        default: .other
        }
        let link = entry.linkTarget ?? entry.hardLinkTarget
        let location = StreamEntryLocation(
            headerOffset: headerOffset, dataOffset: headerOffset < 0 ? -1 : headerOffset + entry.byteCount + (entry.data?.offset ?? 0),
            // (Data that goes on in later members, their headers between, is found again by walking.)
            dataSize: entry.mayContinue ? -1 : entry.isSparse ? entry.blobByteCount : size
        )
        let made = StreamEntryHeader(
            index: index, kind: kind, type: entry.type, size: entry.mayContinue ? nil : kind == .file ? size : 0, modificationTime: entry.modificationTime,
            mode: entry.mode, hardLinkCluster: entry.hardLinkCluster, path: entry.path.map { $0.offset..<($0.offset + $0.count) } ?? 0..<0,
            linkTarget: link.map { $0.offset..<($0.offset + $0.count) }, location: location
        )
        index += 1
        switch decide(made, header) {
        case .stopWalk: throw stop()
        case .skip: return
        case .read: break
        }
        guard kind == .file else {
            // No contents, whatever bytes follow it (a tar hard link with a size, an Apple Archive directory with data):
            // its start and end, and the state stays idle so none of them is given.
            let end = end
            let stopped = ContentFlow.giveEntryWithoutBytes(begin: { begin(made) }, check: { .noContents }, end: { end(made, $0) })
            if stopped { throw stop() }
            return
        }
        switch begin(made) {
        case .stop: throw stop()
        case .skipEntry:
            if end(made, .skipped) == .stop { throw stop() }
            return
        case .continue: break
        }
        current = made
        state = .reading
        window = ContentWindow(range: range, size: entry.mayContinue ? nil : size)
        unchecked = false
    }

    nonisolated(nonsending) mutating func data(_ bytes: RawSpan, offset: Int, fileOffset: Int, buffer: Int, segment: Int) async throws(AEAError) {
        guard state == .reading else { return }
        if case .blocks = assurance {
            // The walker gives bytes of the block it took last only; another index would be a walker's change.
            let verified = ledger.index.load(ordering: .relaxed) == segment
                && ledger.check.load(ordering: .relaxed) == BlockCheck.verified.rawValue
            // Only blocks whose bytes are given count (a range's bytes before its start aren't).
            let start = window.decoded, wanted = window.range
            if !verified, max(wanted.lowerBound, start) < min(wanted.upperBound, start + bytes.byteCount) { unchecked = true }
        }
        switch window.give(bytes, to: piece) {
        case .continue: break
        case .rangeEnd: state = .rangeEnded
        case .skipEntry: state = .skipped
        case .stop: throw stop()
        }
    }

    nonisolated(nonsending) mutating func damagedEntry(_ entry: AAEntryHeader, header: RawSpan, buffer: Int, _ problem: AEAError) async throws(AEAError) {
        guard let damaged else { throw problem }
        damaged.add(DamagedEntry(entry, header: header, problem), at: nextHeaderOffset + damagedBase)
        try await self.entry(entry, header: header, buffer: buffer)
        if state == .reading { self.problem = problem }
    }

    nonisolated(nonsending) mutating func sparse(_ map: SparseMap) async throws(AEAError) {
        guard state == .reading else { return }
        sparseMap = map
        sparseCursor = SparseMap.Cursor()
    }

    nonisolated(nonsending) mutating func sparseData(_ bytes: RawSpan, offset: Int, storedOffset: Int, buffer: Int, segment: Int) async throws(AEAError) {
        var taken = 0
        while state == .reading, taken < bytes.byteCount, let map = sparseMap {
            let run = sparseCursor.next(bytes.byteCount - taken, in: map)
            try giveHole(run.hole)
            try await data(bytes.extracting(taken..<(taken + run.count)), offset: offset + taken, fileOffset: run.offset, buffer: buffer, segment: segment)
            taken += run.count
        }
    }

    /// A hole's zeros, as many as the range wants of them.
    private mutating func giveHole(_ range: Range<Int>) throws(AEAError) {
        guard state == .reading, !range.isEmpty else { return }
        guard window.wantsBytes else {
            state = .rangeEnded
            return
        }
        // A hole can be larger than anything could be given: straight to the range's start, and no further than its end
        // (where `give` says so).
        let first = min(range.upperBound, max(range.lowerBound, window.firstWantedOffset))
        if first > window.decoded { window.skip(to: first) }
        if zeros.isEmpty { zeros = [UInt8](repeating: 0, count: Self.zeroPieceSize) }
        let zeros = zeros
        while state == .reading, window.decoded < range.upperBound {
            if Task.isCancelled { throw .cancelled }
            let count = min(zeros.count, range.upperBound - window.decoded)
            switch window.give(zeros.span.bytes.extracting(0..<count), to: piece) {
            case .continue: break
            case .rangeEnd: state = .rangeEnded
            case .skipEntry: state = .skipped
            case .stop: throw stop()
            }
        }
    }

    /// The zeros given at once.
    static let zeroPieceSize = 256 << 10

    mutating func metadata(_ blob: AAMetadataBlob, _ bytes: RawSpan, offset: Int) throws(AEAError) {}

    nonisolated(nonsending) mutating func endEntry() async throws(AEAError) {
        guard let made = current else { return }
        if let map = sparseMap.take() { try giveHole(sparseCursor.lastHole(in: map)) }
        current = nil
        let check: ContentCheck<AEAError>
        switch state {
        case .idle: return
        case _ where problem != nil: check = .failed(problem.take()!)
        case .skipped: check = .skipped
        case .rangeEnded, .reading:
            let stoppedEarly = state == .rangeEnded || ((made.size ?? 0) > 0 && !window.wantsBytes)
            check = assurance.check(stoppedEarly: stoppedEarly, given: window.given, allVerified: !unchecked, verifies: verifies)
        }
        state = .idle
        if end(made, check) == .stop { throw stop() }
    }

    mutating func attachments(attributes: RawSpan, accessControlList: RawSpan, toPath path: RawSpan) throws(AEAError) {}
}

/// The walk behind every stream format's `readContents`.
enum ContentWalk {
    typealias Decide = (StreamEntryHeader, RawSpan) -> EntryDecision
    typealias Begin = (StreamEntryHeader) -> ContentFlow
    typealias Piece = (RawSpan) -> ContentFlow
    typealias End = (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow

    /// Walks `source` (not yet running) with `format`'s walker into the bodies.
    ///
    /// - Returns: `true` if a body or `decide` stopped the walk.
    nonisolated(nonsending) static func read<Source: ChunkSource>(
        _ source: Source, format: StreamFormat, assurance: ContentAssurance, counter: ContentReadCounter?,
        decide: Decide, range: Range<Int>?, verifies: Bool, begin: Begin, piece: Piece, end: End, package: PackageWalk? = nil,
        damaged: DamagedEntries? = nil, damagedBase: Int = 0
    ) async throws(AEAError) -> Bool {
        // The bodies are the caller's, used only during this call: the sink holds them for the walk. They're made
        // escaping one at a time by local functions (which may capture the others, being passed on only as
        // non-escaping arguments), each on the caller's executor.
        func withDecide(_ decide: @escaping Decide) async throws(AEAError) -> Bool {
            func withBegin(_ begin: @escaping Begin) async throws(AEAError) -> Bool {
                func withPiece(_ piece: @escaping Piece) async throws(AEAError) -> Bool {
                    func withEnd(_ end: @escaping End) async throws(AEAError) -> Bool {
                        let ledger = BlockLedger()
                        let observed = ObservedSource(source, counter: counter, ledger: ledger)
                        var sink = ContentReadSink(
                            decide: decide, begin: begin, piece: piece, end: end, range: range, verifies: verifies, assurance: assurance,
                            ledger: ledger
                        )
                        sink.damaged = damaged
                        sink.damagedBase = damagedBase
                        // A `.deb`'s control archive first, before the data's decoding starts: a read that stops in
                        // it decodes none of the data.
                        func observe(_ control: some ChunkSource) -> any ChunkSource {
                            ObservedSource(control, counter: counter, ledger: ledger)
                        }
                        do throws(AEAError) {
                            try await package?.walkControl(into: &sink, offsetBit: 0, observing: { observe($0) })
                        } catch {
                            if sink.stopped { return true }
                            throw error
                        }
                        let failure: AEAError? = await observed.withDecoding { _ in
                            do throws(AEAError) {
                                try await observed.prepare()
                                if let package {
                                    try await package.walkData(observed, format: format, into: &sink, offsetBit: package.listingBit)
                                } else {
                                    try await format.walk(observed, into: &sink)
                                }
                                return nil
                            } catch {
                                return error
                            }
                        }
                        if sink.stopped { return true }
                        if let failure { throw failure }
                        return false
                    }
                    return try await withoutActuallyEscaping(end, do: withEnd)
                }
                return try await withoutActuallyEscaping(piece, do: withPiece)
            }
            return try await withoutActuallyEscaping(begin, do: withBegin)
        }
        return try await withoutActuallyEscaping(decide, do: withDecide)
    }
}

// MARK: - The formats' entry points

public extension AEAArchive {
    /// Walks the archive's entries (every profile it was opened for; a plain Apple Archive or a `pbz` stream in its
    /// segments), asking `decide` about each header in order and giving the bodies the entries it answers `.read`.
    ///
    /// For each entry read: `begin`, then `piece` with its bytes within `range` (spans of decoded segments or blocks,
    /// valid only during the call: as large as the data allows within one), then `end` with its check:
    /// - `.checked`: every segment's MAC, or its checksum (one other than none), was checked before the walker saw it
    ///   (``AEAReadOptions/verifyMACs``, ``AEAReadOptions/verifyChecksums``), so every byte given was verified, for any
    ///   `range`; `.noChecksum` when neither ran; `.disabled` when `verifies` is `false`;
    /// - `.partialRange` (with neither check) when `range` ended before the entry did; `.skipped` after a body's
    ///   `.skipEntry`;
    /// - `.noContents` for directories, links (symbolic and tar hard), special files, and a hard-link cluster's names
    ///   without its data.
    ///
    /// Entries answered `.skip` are decoded (the stream has no index) but never given. A `.stop` from a body or
    /// `.stopWalk` from `decide` ends the walk at once: decoding stops, its tasks end, its buffers are released.
    /// `._NAME` AppleDouble entries are entries here, not merged. A hard-link cluster (Apple Archive's, cpio's) gives its
    /// data under the name that carries it, a ``StreamEntryKind/file``; its other names are ``StreamEntryKind/hardLink``s
    /// with no link target and the same ``StreamEntryHeader/hardLinkCluster``: the caller resolves the cluster (one
    /// whose names all lack data is an empty file).
    ///
    /// - Parameters:
    ///   - options: How segments are decoded and checked (``AEAReadOptions/verifyChecksums`` is off when `verifies` is).
    ///   - decide: Each header, in order, and the bytes its path and link target index; valid only for the call.
    ///   - range: The bytes of each entry to give (`nil`: all), clamped to the entry.
    ///   - verifies: Whether checks are reported (and segment checksums checked).
    /// - Returns: `true` if a body or `decide` stopped the walk.
    /// - Throws: ``AEAError``: a segment's MAC or checksum (container damage, never an entry's `.failed`), a malformed
    ///   or truncated stream, ``AEAError/cancelled`` when the task is cancelled.
    func readContents(
        options: AEAReadOptions = .init(),
        selecting decide: (_ entry: StreamEntryHeader, _ names: RawSpan) -> EntryDecision,
        range: Range<Int>? = nil, verifies: Bool = true,
        begin: (StreamEntryHeader) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        try await readContents(options: options, counter: nil, selecting: decide, range: range, verifies: verifies, begin: begin, piece: piece, end: end)
    }

    /// ``readContents(options:selecting:range:verifies:begin:piece:end:)``, counting the blocks taken in `counter`.
    package func readContents(
        options: AEAReadOptions, counter: ContentReadCounter?,
        selecting decide: (StreamEntryHeader, RawSpan) -> EntryDecision,
        range: Range<Int>?, verifies: Bool,
        begin: (StreamEntryHeader) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        var options = options
        options.verifyChecksums = options.verifyChecksums && verifies
        // A checksum of `.none` checks nothing: then only the MACs vouch for the bytes.
        let assured = options.verifyMACs || (options.verifyChecksums && rootHeader.checksum != .none)
        let payload = try payload(options, heldBeyondDecoding: 0)
        let stopped = try await ContentWalk.read(
            payload, format: .appleArchive, assurance: assured ? .authenticated : .none, counter: counter,
            decide: decide, range: range, verifies: verifies, begin: begin, piece: piece, end: end
        )
        // What the segments hold, for reads by location.
        if let holds = payload.holdsPBZ { payloadKind.store(holds ? PayloadKind.pbz : PayloadKind.archive, ordering: .relaxed) }
        return stopped
    }
}

public extension AppleArchiveFile {
    /// Walks the archive's entries (plain or `pbz`) into the bodies, as ``AEAArchive``'s
    /// `readContents(options:selecting:range:verifies:begin:piece:end:)` does. Apple Archive streams have no checks:
    /// entries read whole end `.noChecksum` (`.disabled` when `verifies` is `false`).
    ///
    /// - Throws: ``AEAError``: a block that doesn't decode, a malformed or truncated stream, ``AEAError/cancelled``.
    func readContents(
        options: AEAReadOptions = .init(),
        selecting decide: (_ entry: StreamEntryHeader, _ names: RawSpan) -> EntryDecision,
        range: Range<Int>? = nil, verifies: Bool = true,
        begin: (StreamEntryHeader) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        try await readContents(options: options, counter: nil, selecting: decide, range: range, verifies: verifies, begin: begin, piece: piece, end: end)
    }

    package func readContents(
        options: AEAReadOptions, counter: ContentReadCounter?,
        selecting decide: (StreamEntryHeader, RawSpan) -> EntryDecision,
        range: Range<Int>?, verifies: Bool,
        begin: (StreamEntryHeader) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        try await ContentWalk.read(
            source(options, heldBeyondDecoding: 0), format: .appleArchive, assurance: .none, counter: counter,
            decide: decide, range: range, verifies: verifies, begin: begin, piece: piece, end: end
        )
    }
}

public extension StreamArchive {
    /// Walks the tar or cpio archive's entries (plain, or in any compression this reads) into the bodies, as
    /// ``AEAArchive``'s `readContents(options:selecting:range:verifies:begin:piece:end:)` does. tar and cpio have no
    /// checks, and a compressed stream's own comes only at its end (a failure there is thrown): entries end
    /// `.noChecksum` (`.disabled` when `verifies` is `false`). A tar hard link is ``StreamEntryKind/hardLink`` with its
    /// target's path and no contents; a newc cpio hard-linked file's data comes under its last name, and its other
    /// names after it.
    ///
    /// - Throws: ``AEAError``: a stream that doesn't decode, a malformed or truncated archive, ``AEAError/cancelled``.
    func readContents(
        options: AEAReadOptions = .init(),
        selecting decide: (_ entry: StreamEntryHeader, _ names: RawSpan) -> EntryDecision,
        range: Range<Int>? = nil, verifies: Bool = true,
        begin: (StreamEntryHeader) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        try await readContents(options: options, counter: nil, selecting: decide, range: range, verifies: verifies, begin: begin, piece: piece, end: end)
    }

    package func readContents(
        options: AEAReadOptions, counter: ContentReadCounter?,
        selecting decide: (StreamEntryHeader, RawSpan) -> EntryDecision,
        range: Range<Int>?, verifies: Bool,
        begin: (StreamEntryHeader) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        try await ContentWalk.read(
            source(options, heldBeyondDecoding: 0), format: streamFormat, assurance: blocks == nil ? .none : .blocks, counter: counter,
            decide: decide, range: range, verifies: verifies, begin: begin, piece: piece, end: end, package: package, damaged: damaged
        )
    }
}

public extension XIPArchive {
    /// Walks the `.xip`'s content (its cpio, in pbzx blocks) into the bodies, as ``AEAArchive``'s
    /// `readContents(options:selecting:range:verifies:begin:piece:end:)` does. Each pbzx block's xz check is checked as
    /// it decodes: an entry ends `.checked` when every block its given bytes came from (any `range`) had a check that was verified
    /// (xz's CRC-32 or CRC-64), `.noChecksum` if one was stored as is or its xz check was none or SHA-256 (and for an
    /// empty file). Apple's encoder writes xz with check none, so Xcode's xips' entries end `.noChecksum`: only the
    /// signed SHA-1 vouches for them. The content's signed SHA-1 isn't checked: ask for it with
    /// ``readContents(options:authenticatingContent:selecting:range:verifies:begin:piece:end:)``.
    ///
    /// - Throws: ``AEAError``: a block that doesn't decode or fails its check, a malformed or truncated stream,
    ///   ``AEAError/cancelled``.
    func readContents(
        options: AEAReadOptions = .init(),
        selecting decide: (_ entry: StreamEntryHeader, _ names: RawSpan) -> EntryDecision,
        range: Range<Int>? = nil, verifies: Bool = true,
        begin: (StreamEntryHeader) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        try await readContents(
            options: options, counter: nil, authenticatingContent: false, selecting: decide, range: range, verifies: verifies,
            begin: begin, piece: piece, end: end
        )
    }

    /// ``readContents(options:selecting:range:verifies:begin:piece:end:)``, and with `authenticatingContent` the
    /// content's SHA-1 from the TOC (which the signature covers) checked beside a walk that runs to the end, as
    /// ``verify(options:)`` does: a mismatch is thrown after it (``AEAError/authenticationFailed(_:)``). A stopped walk
    /// cancels the hash and returns `true` without its answer.
    func readContents(
        options: AEAReadOptions = .init(), authenticatingContent: Bool,
        selecting decide: (_ entry: StreamEntryHeader, _ names: RawSpan) -> EntryDecision,
        range: Range<Int>? = nil, verifies: Bool = true,
        begin: (StreamEntryHeader) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        try await readContents(
            options: options, counter: nil, authenticatingContent: authenticatingContent, selecting: decide, range: range,
            verifies: verifies, begin: begin, piece: piece, end: end
        )
    }

    package func readContents(
        options: AEAReadOptions, counter: ContentReadCounter?, authenticatingContent: Bool,
        selecting decide: (StreamEntryHeader, RawSpan) -> EntryDecision,
        range: Range<Int>?, verifies: Bool,
        begin: (StreamEntryHeader) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        let check = authenticatingContent ? contentCheck() : nil
        // A stopped or failed walk leaves the scope: the hash is cancelled and awaited.
        async let mismatch = check?.run()
        let stopped = try await ContentWalk.read(
            source(options, heldBeyondDecoding: 0), format: .xipCpio, assurance: .blocks, counter: counter,
            decide: decide, range: range, verifies: verifies, begin: begin, piece: piece, end: end
        )
        if !stopped, let failure = await mismatch { throw failure }
        return stopped
    }
}

public extension CompressedFile {
    /// The decoded file as one entry: index 0, no path (the caller names it), its size unknown until decoded (`size`
    /// `nil`; its location's `dataSize` -1). `decide`, then the bodies, as the archives' `readContents` give them.
    /// Decoding stops where `range` ends. An entry decoded to its end ends `.checked` for a format whose own check ran
    /// at the stream's end (gzip's CRC-32, zlib's Adler-32, bzip2's CRCs), `.noChecksum` otherwise: xz among them for
    /// now (its check may be none, and the stream sources don't report it), LZFSE, LZ4, Zstandard (whose checksum is
    /// optional), raw LZMA.
    ///
    /// - Returns: `true` if a body or `decide` stopped the read.
    /// - Throws: ``AEAError/streamDecompressionFailed(block:_:)`` (a failed check among them), ``AEAError/cancelled``.
    func readContents(
        options: AEAReadOptions = .init(),
        selecting decide: (_ entry: StreamEntryHeader, _ names: RawSpan) -> EntryDecision,
        range: Range<Int>? = nil, verifies: Bool = true,
        begin: (StreamEntryHeader) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        let header = StreamEntryHeader(
            index: 0, kind: .file, type: .regularFile, size: nil, modificationTime: nil, mode: nil, hardLinkCluster: nil,
            path: 0..<0, linkTarget: nil, location: StreamEntryLocation(headerOffset: 0, dataOffset: 0, dataSize: -1)
        )
        let none: [UInt8] = []
        switch decide(header, none.span.bytes) {
        case .stopWalk: return true
        case .skip: return false
        case .read: break
        }
        switch begin(header) {
        case .stop: return true
        case .skipEntry: return end(header, .skipped) == .stop
        case .continue: break
        }
        var window = ContentWindow(range: range, size: nil)
        let hasCheck = switch format {
        case .deflate(.gzip), .deflate(.zlib), .bzip2: true
        default: false
        }
        let source = source(options, heldBeyondDecoding: 0)
        let pool = source.pool
        // How the decoding ended: the stream's end (`.continue`), or the window's outcome.
        let outcome: Result<ContentWindow.Outcome, AEAError> = await source.withDecoding { _ in
            do throws(AEAError) {
                guard window.wantsBytes else { return .success(.rangeEnd) }
                while let block = try await source.nextBlock() {
                    let result = window.give(pool.bytes(block.buffer.index, at: 0, count: block.rawSize), to: piece)
                    if result != .continue { return .success(result) }
                }
                return .success(.continue)
            } catch {
                return .failure(error)
            }
        }
        guard let check = try ContentCheck<AEAError>.ending(outcome.get(), whole: {
            .wholeEntry(verifies: verifies, matched: hasCheck ? true : nil, failure: { .cancelled })
        }) else { return true }
        return end(header, check) == .stop
    }
}
