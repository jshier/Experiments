import Bytes
import BytesCompression
import BytesCompressionAsync
import Disk
import Synchronization

// Going back to entries by their recorded locations (``StreamEntryLocation``, from a walk): each format reads only what
// holds the entries. `.aea` decrypts and authenticates only the segments overlapping them; `pbz` `.aar` and the
// `.xip`'s pbzx decode only the blocks overlapping them; plain `.aar`, tar and cpio walk one entry from its header in
// the file. What can't be entered in the middle (a `pbz` stream inside `.aea` segments, compressed tar and cpio) is
// walked again, stopped after the last entry asked for. Every path reads an entry's header at its location first and
// requires the location's data offset and size to be its own; every path gives the entries in archive order, each
// distinct location once.

/// The headers a read by location parses at each location's header offset.
enum LocatedHeaderFormat {
    case appleArchive, cpio

    /// What `bytes` (a header's first bytes) say so far.
    enum Examined {
        /// At least this many bytes are needed.
        case needs(Int)
        /// The entry: where its data starts after the header's first byte, its size, its kind.
        case entry(dataStart: Int, size: Int, kind: StreamEntryKind)
    }

    func examine(_ bytes: RawSpan) throws(AEAError) -> Examined {
        switch self {
        case .appleArchive:
            guard bytes.byteCount >= 6 else { return .needs(6) }
            let count = try AppleArchive.headerByteCount(bytes)
            guard bytes.byteCount >= count else { return .needs(count) }
            let entry = try AppleArchive.parseHeader(bytes.extracting(0..<count))
            let size = entry.data?.count ?? 0
            // As a walk's (`ContentReadSink`).
            let kind: StreamEntryKind = switch entry.type {
            case .regularFile?: entry.hardLinkTarget != nil || (entry.hardLinkCluster != nil && size == 0) ? .hardLink : .file
            case .directory?: .directory
            case .symbolicLink?: .symbolicLink
            default: .other
            }
            return .entry(dataStart: count + (entry.data?.offset ?? 0), size: size, kind: kind)
        case .cpio:
            guard bytes.byteCount >= 6 else { return .needs(6) }
            guard let size = Cpio.headerSize(magic: bytes) else { throw AEAError.invalidArchive("no cpio header at the location") }
            guard bytes.byteCount >= size else { return .needs(size) }
            let fixed = bytes.extracting(0..<size)
            let header = try size == Cpio.headerSize ? Cpio.parseHeader(fixed) : Cpio.parseNewcHeader(fixed)
            guard header.nameSize >= 1, header.nameSize <= 4_096 else { throw AEAError.invalidArchive("a cpio name size \(header.nameSize)") }
            var dataStart = size + header.nameSize
            // newc pads the name to a multiple of 4 (headers start on one).
            if header.isNewc { dataStart = (dataStart + 3) & ~3 }
            let kind: StreamEntryKind = Cpio.type(header.mode) == .regularFile ? .file : .other
            return .entry(dataStart: dataStart, size: header.fileSize, kind: kind)
        }
    }
}

/// One location of a read by location, checked against its stream.
struct LocatedRead {
    enum Phase { case header, data }

    let location: StreamEntryLocation
    var window: ContentWindow
    /// Where in the decoded stream the data bytes to give are.
    let needed: Range<Int>
    /// Where in the decoded stream the bytes to decode are: the header's first byte to the needed data's end.
    let span: Range<Int>
    /// The next offset in the decoded stream to take.
    var position: Int
    var phase = Phase.header
    /// How many of the header's bytes are needed (its bytes so far are the feed's `header`).
    var headerTarget = 6
    /// Whether every block given so far had its check verified (`ContentAssurance.blocks`).
    var allVerified = true
}

/// A read by location's entries in archive order, and where it is.
struct LocatedFeed {
    typealias Begin = (StreamEntryLocation) -> ContentFlow
    typealias Piece = (RawSpan) -> ContentFlow
    typealias End = (StreamEntryLocation, ContentCheck<AEAError>) -> ContentFlow

    private(set) var reads: [LocatedRead]
    private var next = 0
    /// The current entry's header bytes so far: one buffer for every entry (one header is read at a time).
    private var header: [UInt8] = []
    private var begun = false
    let format: LocatedHeaderFormat
    let assurance: ContentAssurance
    let verifies: Bool

    init(_ reads: [LocatedRead], format: LocatedHeaderFormat, assurance: ContentAssurance, verifies: Bool) {
        self.reads = reads
        self.format = format
        header.reserveCapacity(1_024)
        self.assurance = assurance
        self.verifies = verifies
    }

    /// Whether every entry has ended.
    var isDone: Bool { next == reads.count }

    /// Begins entries whose headers were read, and ends those that need no more bytes, until one needs bytes.
    /// Returns `true` if a body stopped.
    mutating func advance(begin: Begin, end: End) -> Bool {
        while next < reads.count {
            if reads[next].phase == .header { return false }
            if !begun {
                switch begin(reads[next].location) {
                case .stop: return true
                case .skipEntry:
                    let location = reads[next].location
                    next += 1
                    if end(location, .skipped) == .stop { return true }
                    continue
                case .continue: begun = true
                }
            }
            if reads[next].position < reads[next].needed.upperBound { return false }
            if finish(.continue, end: end) { return true }
        }
        return false
    }

    /// Ends the current entry as `outcome` says. Returns `true` if `end` stopped.
    private mutating func finish(_ outcome: ContentWindow.Outcome, end: End) -> Bool {
        let read = reads[next]
        next += 1
        begun = false
        let check: ContentCheck<AEAError>
        if outcome == .skipEntry {
            check = .skipped
        } else {
            // As a walk's (``ContentAssurance/check(stoppedEarly:given:allVerified:verifies:)``).
            let stoppedEarly = outcome == .rangeEnd || (read.location.dataSize > 0 && !read.window.wantsBytes)
            check = assurance.check(stoppedEarly: stoppedEarly, given: read.window.given, allVerified: read.allVerified, verifies: verifies)
        }
        return end(read.location, check) == .stop
    }

    /// Takes the current entry's header bytes from `chunk` (at `offset`); once the header is complete, checks it
    /// against the location. Returns `true` if a body stopped.
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` when the header isn't one whose data is the location's.
    private mutating func takeHeader(_ chunk: RawSpan, at offset: Int, begin: Begin, end: End) throws(AEAError) -> Bool {
        let location = reads[next].location
        let room = location.dataOffset - location.headerOffset
        while reads[next].phase == .header {
            let low = reads[next].position
            let target = location.headerOffset + reads[next].headerTarget
            let high = min(target, offset + chunk.byteCount)
            guard low < high else { return false }
            // The span's bytes, copied during the call: safe.
            chunk.extracting((low - offset)..<(high - offset)).withUnsafeBytes { unsafe header.append(contentsOf: $0) }
            reads[next].position = high
            guard high == target else { return false }
            // Examined before the buffer changes: a copy alive across `removeAll` would be copied on write.
            let examined = try format.examine(header.span.bytes)
            switch examined {
            case let .needs(count):
                guard count > reads[next].headerTarget, count <= room else {
                    throw AEAError.invalidArchive("the header at offset \(location.headerOffset) doesn't fit before its data")
                }
                reads[next].headerTarget = count
            case let .entry(dataStart, size, kind):
                if kind == .file {
                    guard dataStart == room, size == location.dataSize else {
                        throw AEAError.invalidArchive("the entry at offset \(location.headerOffset) has other data than its location says")
                    }
                    reads[next].phase = .data
                    header.removeAll(keepingCapacity: true)
                    reads[next].position = reads[next].needed.lowerBound
                } else {
                    // No contents (a directory, a link, a special file): as a walk gives it.
                    header.removeAll(keepingCapacity: true)
                    next += 1
                    begun = false
                    return ContentFlow.giveEntryWithoutBytes(begin: { begin(location) }, check: { .noContents }, end: { end(location, $0) })
                }
            }
        }
        return false
    }

    /// Gives `chunk`, the decoded stream's bytes at `offset`, to the entries needing them, and ends each it completes.
    /// Returns `true` if a body stopped.
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` for a header that isn't the location's, or locations whose entries
    ///   overlap.
    mutating func give(
        _ chunk: RawSpan, at offset: Int, verified: Bool, begin: Begin, piece: Piece, end: End
    ) throws(AEAError) -> Bool {
        if advance(begin: begin, end: end) { return true }
        let chunkEnd = offset + chunk.byteCount
        while next < reads.count {
            let low = reads[next].position
            guard low < chunkEnd else { return false }
            guard low >= offset else { throw AEAError.invalidArchive("locations whose entries overlap, at offset \(low)") }
            if reads[next].phase == .header {
                if try takeHeader(chunk, at: offset, begin: begin, end: end) { return true }
                if advance(begin: begin, end: end) { return true }
                continue
            }
            let high = min(reads[next].needed.upperBound, chunkEnd)
            if !verified { reads[next].allVerified = false }
            let outcome = reads[next].window.give(chunk.extracting((low - offset)..<(high - offset)), to: piece)
            reads[next].position = high
            switch outcome {
            case .stop: return true
            case .rangeEnd where chunkEnd >= reads[next].location.dataOffset + reads[next].location.dataSize:
                // The range ended, but the block decoded holds the entry's end: decoding reached it, as a walk's does.
                if finish(.continue, end: end) { return true }
            case .skipEntry, .rangeEnd:
                if finish(outcome, end: end) { return true }
            case .continue:
                if high < reads[next].needed.upperBound { return false }
                if finish(.continue, end: end) { return true }
            }
            if advance(begin: begin, end: end) { return true }
        }
        return false
    }
}

/// What the reads by location share: ordering, planning, the units to decode, and the driver.
enum LocatedReads {
    /// `locations` in archive order (by header offset, then data), each distinct one once.
    static func ordered(_ locations: some Collection<StreamEntryLocation>) -> [StreamEntryLocation] {
        var sorted = Array(locations)
        sorted.sort { ($0.headerOffset, $0.dataOffset, $0.dataSize) < ($1.headerOffset, $1.dataOffset, $1.dataSize) }
        var unique: [StreamEntryLocation] = []
        unique.reserveCapacity(sorted.count)
        for location in sorted where unique.last != location {
            unique.append(location)
        }
        return unique
    }

    /// Checks a location's offsets: a header before its data, within a stream of `streamSize` bytes (`nil`: not
    /// known yet).
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` for a location that can't be one of the stream's.
    /// `mayContinue`: a data size of -1 is a file's whose size its walk doesn't say (``AAEntryHeader/mayContinue``).
    static func validate(_ location: StreamEntryLocation, streamSize: Int?, mayContinue: Bool = false) throws(AEAError) {
        guard location.headerOffset >= 0 else {
            throw AEAError.invalidArchive(
                "a location without its header's offset: a cpio hard link's name whose data another name carries (read that name)"
            )
        }
        let (end, overflow) = location.dataOffset.addingReportingOverflow(location.dataSize)
        guard location.dataOffset > location.headerOffset, location.dataSize >= (mayContinue ? -1 : 0), !overflow, end <= streamSize ?? .max else {
            throw AEAError.invalidArchive(
                "no entry's data at offset \(location.dataOffset) (\(location.dataSize) bytes, its header at \(location.headerOffset))"
            )
        }
    }

    /// The reads of `locations`, in archive order, each distinct one once, each checked against a decoded stream of
    /// `streamSize` bytes (`nil`: checked once the stream's blocks are known).
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` for a location outside the stream (one from another archive's walk).
    static func plan(
        _ locations: some Collection<StreamEntryLocation>, range: Range<Int>?, streamSize: Int?
    ) throws(AEAError) -> [LocatedRead] {
        let ordered = ordered(locations)
        var reads: [LocatedRead] = []
        reads.reserveCapacity(ordered.count)
        for location in ordered {
            try validate(location, streamSize: streamSize)
            var window = ContentWindow(range: range, size: location.dataSize)
            // The window's range is within the entry when it wants bytes (it's clamped to the size).
            let wanted = window.wantsBytes ? window.range : 0..<0
            window.skip(to: window.firstWantedOffset)
            let needed = (location.dataOffset + wanted.lowerBound)..<(location.dataOffset + wanted.upperBound)
            let span = location.headerOffset..<max(location.dataOffset, needed.upperBound)
            reads.append(LocatedRead(location: location, window: window, needed: needed, span: span, position: location.headerOffset))
        }
        return reads
    }

    /// The units among `count` (their decoded ranges increasing: `start(i)..<start(i) + size(i)`) that overlap any
    /// read's span, in order, each once.
    static func units(of reads: [LocatedRead], count: Int, start: (Int) -> Int, size: (Int) -> Int) -> [Int] {
        var chosen: [Int] = []
        for read in reads {
            let these = overlapping(read.span, count: count, start: start, size: size)
            for unit in these where unit > (chosen.last ?? -1) {
                chosen.append(unit)
            }
        }
        return chosen
    }

    /// The units among `count` that overlap `range`, found by binary search.
    static func overlapping(_ range: Range<Int>, count: Int, start: (Int) -> Int, size: (Int) -> Int) -> Range<Int> {
        // The first unit ending past the range's start.
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            if start(middle) + size(middle) > range.lowerBound { high = middle } else { low = middle + 1 }
        }
        let first = low
        high = count
        while low < high {
            let middle = (low + high) / 2
            if start(middle) >= range.upperBound { high = middle } else { low = middle + 1 }
        }
        return first..<max(first, low)
    }

    /// Decodes `source`'s blocks (not yet running) into `feed`'s entries; `assured` says whether every block is
    /// checked (`nil`: by each block's ``DecodedBlock/check``). Decoding stops once the entries have ended.
    ///
    /// - Returns: `true` if a body stopped.
    nonisolated(nonsending) static func decode<Stage: BlockStage>(
        _ source: ParallelBlockDecoder<Stage>, into feed: inout LocatedFeed, assured: Bool?, counter: ContentReadCounter?,
        begin: LocatedFeed.Begin, piece: LocatedFeed.Piece, end: LocatedFeed.End
    ) async throws(AEAError) -> Bool where Stage.Failure == AEAError {
        let pool = source.pool
        let outcome: Result<Bool, AEAError> = await source.withDecoding { _ in
            do throws(AEAError) {
                if feed.advance(begin: begin, end: end) { return .success(true) }
                while !feed.isDone, let block = try await source.nextBlock() {
                    counter?.blocksTaken.add(1, ordering: .relaxed)
                    let verified = assured ?? (block.check == .verified)
                    let bytes = pool.bytes(block.buffer.index, at: 0, count: block.rawSize)
                    if try feed.give(bytes, at: block.rawOffset, verified: verified, begin: begin, piece: piece, end: end) {
                        return .success(true)
                    }
                }
                // Blocks ended before the entries did: a location past what the blocks hold.
                if !feed.isDone { throw AEAError.truncated }
                return .success(false)
            } catch {
                return .failure(error)
            }
        }
        return try outcome.get()
    }
}

/// An indexed stage's chosen blocks as an indexed stream of their own: block `i` is the base's `chosen[i]` (the
/// engine orders blocks by their jobs' indices; the base sees its own).
struct ChosenBlocksStage<Base: IndexedBlockStage & BlockReadingStage>: IndexedBlockStage, BlockReadingStage {
    typealias Failure = Base.Failure

    let base: Base
    let chosen: [Int]

    func block(_ index: Int) -> BlockJob {
        var job = base.block(chosen[index])
        job.index = index
        return job
    }

    private func based(_ job: BlockJob) -> BlockJob {
        var job = job
        job.index = chosen[job.index]
        return job
    }

    @unsafe
    func read(at offset: Int, into destination: UnsafeMutableRawBufferPointer) throws(Failure) {
        try unsafe base.read(at: offset, into: destination) // The engine's promise, passed on: safe.
    }

    @unsafe
    func storedBytes(of job: BlockJob) -> UnsafeRawBufferPointer? {
        unsafe base.storedBytes(of: based(job)) // The base's, valid while the stage lives: safe.
    }

    @unsafe
    func prepare(_ job: BlockJob, stored: UnsafeRawBufferPointer, into destination: UnsafeMutableRawBufferPointer) throws(Failure) -> Bool {
        try unsafe base.prepare(based(job), stored: stored, into: destination) // The engine's promise, passed on: safe.
    }

    func verify(_ job: BlockJob, raw: RawSpan) throws(Failure) {
        try base.verify(based(job), raw: raw)
    }
}

/// A read by location done as a walk: the entries whose headers are at the locations' header offsets, read as the walk
/// meets them (archive order, each once), the walk stopped after the last. The format's walk-based `readContents` takes
/// ``decide(_:)``, and its bodies call ``begin(_:_:)`` and ``end(_:_:_:)``; ``finish(walkStopped:)`` gives the result.
/// `base` is added to the walk's offsets (a walk that starts at a header in the middle of a file).
final class WalkedLocations {
    private let byHeader: [Int: StreamEntryLocation]
    private let lastHeader: Int
    private let base: Int
    private var found = 0
    /// Whether a body (not the walk's own stop after the last entry) stopped the read, as far as `begin` and `end` tell.
    private var stopped = false
    /// Whether ``decide(_:)`` stopped the walk after the last entry.
    private var passedLast = false
    /// A header at a location whose data isn't the location's.
    private var mismatch: Int?

    /// - Throws: ``AEAError/invalidArchive(_:)`` for a location that can't be one of a stream's.
    init(_ locations: some Collection<StreamEntryLocation>, base: Int = 0) throws(AEAError) {
        var byHeader: [Int: StreamEntryLocation] = [:]
        byHeader.reserveCapacity(locations.count)
        for location in locations {
            try LocatedReads.validate(location, streamSize: nil, mayContinue: true)
            if let other = byHeader[location.headerOffset], other != location {
                throw AEAError.invalidArchive("two locations with the header at offset \(location.headerOffset)")
            }
            byHeader[location.headerOffset] = location
        }
        self.byHeader = byHeader
        self.base = base
        lastHeader = byHeader.keys.max() ?? -1
    }

    /// Whether there's nothing to read.
    var isEmpty: Bool { byHeader.isEmpty }

    func decide(_ header: StreamEntryHeader) -> EntryDecision {
        let offset = header.location.headerOffset + base
        if offset > lastHeader {
            passedLast = true
            return .stopWalk
        }
        guard let wanted = byHeader[offset] else { return .skip }
        let walked = header.location
        guard walked.dataOffset + base == wanted.dataOffset, walked.dataSize == wanted.dataSize else {
            mismatch = offset
            return .stopWalk
        }
        return .read
    }

    func begin(_ header: StreamEntryHeader, _ begin: LocatedFeed.Begin) -> ContentFlow {
        found += 1
        let flow = begin(byHeader[header.location.headerOffset + base]!)
        if flow == .stop { stopped = true }
        return flow
    }

    func end(_ header: StreamEntryHeader, _ check: ContentCheck<AEAError>, _ end: LocatedFeed.End) -> ContentFlow {
        let flow = end(byHeader[header.location.headerOffset + base]!, check)
        if flow == .stop { stopped = true }
        return flow
    }

    /// The read's result after the walk, which returned `walkStopped`: `true` if a body stopped it.
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` when a location names no entry's header, or one whose data isn't the
    ///   location's.
    func finish(walkStopped: Bool) throws(AEAError) -> Bool {
        if let mismatch { throw AEAError.invalidArchive("the entry at offset \(mismatch) has other data than its location says") }
        // A stop the walk reports that `decide` didn't make came from a body (`piece` among them).
        if stopped || (walkStopped && !passedLast) { return true }
        guard found == byHeader.count else {
            throw AEAError.invalidArchive("\(byHeader.count - found) locations name no entry's header")
        }
        return false
    }
}

public extension AEAArchive {
    /// Reads the entries at `locations` (recorded by a walk of this archive: ``StreamEntryHeader/location``) without
    /// walking: only the segments overlapping each entry (its header, and its data within `range`) are read,
    /// authenticated, decrypted, and decoded, each once in a call, by one set of decoders. The segment table was
    /// authenticated when the archive opened.
    ///
    /// The entries come in archive order, each distinct location once, whatever the order of `locations`. For each:
    /// its header is read at the location's header offset, and must have the location's data offset and size; then
    /// `begin`, `piece` with the entry's bytes within `range` (spans of decoded segments, valid only during the call),
    /// and `end` with its check, as ``readContents(options:selecting:range:verifies:begin:piece:end:)`` gives them:
    /// `.checked` when every segment given was authenticated (its MAC, or a checksum other than none), for any range;
    /// `.noContents` for a directory, a link, or a special file.
    ///
    /// When the segments hold a `pbz` stream (locations are then offsets in the blocks' decoded stream), the entries
    /// are read by a walk again, stopped after the last one asked for. Telling the two apart needs the first segment,
    /// unless a walk of this archive already decided it.
    ///
    /// - Parameters:
    ///   - locations: Where the entries are, as a walk recorded them.
    ///   - options: How segments are decoded and checked (``AEAReadOptions/verifyChecksums`` is off when `verifies` is).
    ///   - range: The bytes of each entry to give (`nil`: all), clamped to the entry.
    ///   - verifies: Whether checks are reported (and segment checksums checked).
    /// - Returns: `true` if a body stopped the read.
    /// - Throws: ``AEAError``: a segment's MAC or checksum; ``AEAError/invalidArchive(_:)`` for a location outside the
    ///   archive's stream or whose header isn't an entry with the location's data; ``AEAError/cancelled`` when the task
    ///   is cancelled.
    func readContents(
        at locations: some Collection<StreamEntryLocation>, options: AEAReadOptions = .init(), range: Range<Int>? = nil,
        verifies: Bool = true,
        begin: (StreamEntryLocation) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryLocation, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        try await readContents(at: locations, options: options, counter: nil, range: range, verifies: verifies, begin: begin, piece: piece, end: end)
    }

    /// ``readContents(at:options:range:verifies:begin:piece:end:)``, counting the segments (or blocks) taken in
    /// `counter`.
    package func readContents(
        at locations: some Collection<StreamEntryLocation>, options: AEAReadOptions, counter: ContentReadCounter?,
        range: Range<Int>?, verifies: Bool,
        begin: (StreamEntryLocation) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryLocation, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        // One copy of the caller's collection (an array's is its buffer): its elements are then read without the generic
        // witnesses, which allocate per element when this isn't specialized for the caller's collection.
        let locations = Array(locations)
        // Checked before anything is decoded (against the stream once it's known which).
        for location in locations {
            try LocatedReads.validate(location, streamSize: nil)
        }
        if locations.isEmpty { return false }
        if try await holdsPBZ(options, counter: counter) {
            let walked = try WalkedLocations(locations)
            let walkStopped = try await readContents(
                options: options, counter: counter, selecting: { header, _ in walked.decide(header) }, range: range, verifies: verifies,
                begin: { walked.begin($0, begin) }, piece: piece, end: { walked.end($0, $1, end) }
            )
            return try walked.finish(walkStopped: walkStopped)
        }
        let reads = try LocatedReads.plan(locations, range: range, streamSize: rootHeader.rawSize)
        var options = options
        options.verifyChecksums = options.verifyChecksums && verifies
        let assured = options.verifyMACs || (options.verifyChecksums && rootHeader.checksum != .none)
        let segments = segments
        let chosen = LocatedReads.units(of: reads, count: segments.count, start: { segments[$0].rawOffset }, size: { segments[$0].rawSize })
        var feed = LocatedFeed(reads, format: .appleArchive, assurance: assured ? .authenticated : .none, verifies: verifies)
        let stream = try segmentStream(options, segments: 0..<chosen.count, carryCapacity: 0) { ChosenBlocksStage(base: $0, chosen: chosen) }
        return try await LocatedReads.decode(stream, into: &feed, assured: assured, counter: counter, begin: begin, piece: piece, end: end)
    }

    /// Whether the segments hold a `pbz` stream: as a walk of the archive recorded it, or from the first segment
    /// (decoded alone, counted in `counter`).
    private func holdsPBZ(_ options: AEAReadOptions, counter: ContentReadCounter?) async throws(AEAError) -> Bool {
        switch payloadKind.load(ordering: .relaxed) {
        case PayloadKind.archive: return false
        case PayloadKind.pbz: return true
        default: break
        }
        guard !segments.isEmpty else { return false }
        let stream = try segmentStream(options, segments: 0..<1, carryCapacity: 0)
        let pool = stream.pool
        let outcome: Result<Bool, AEAError> = await stream.withDecoding { _ in
            do throws(AEAError) {
                guard let first = try await stream.nextBlock() else { return .success(false) }
                counter?.blocksTaken.add(1, ordering: .relaxed)
                let head = pool.bytes(first.buffer.index, at: 0, count: min(first.rawSize, PBZ.headerSize))
                let header = try rethrowing(as: { AEAError(.framing($0)) }) { () throws(PBZError) in try PBZ.header(head) }
                return .success(header != nil)
            } catch {
                return .failure(error)
            }
        }
        let holds = try outcome.get()
        payloadKind.store(holds ? PayloadKind.pbz : PayloadKind.archive, ordering: .relaxed)
        return holds
    }
}

/// What an ``AEAArchive``'s segments hold, as ``AEAArchive/payloadKind`` records it.
enum PayloadKind {
    static let unknown: UInt8 = 0
    static let archive: UInt8 = 1
    static let pbz: UInt8 = 2
}

/// Reads by location in a plain stream in a file: each entry walked from its header (a walk of that entry only), so
/// its header, kind, ranges, and checks are a walk's.
enum PlainLocations {
    nonisolated(nonsending) static func read(
        _ locations: some Collection<StreamEntryLocation>, file: InputFile, stream: Range<Int>, format: StreamFormat, options: AEAReadOptions,
        counter: ContentReadCounter?, range: Range<Int>?, verifies: Bool,
        begin: LocatedFeed.Begin, piece: LocatedFeed.Piece, end: LocatedFeed.End, damaged: DamagedEntries? = nil
    ) async throws(AEAError) -> Bool {
        let ordered = LocatedReads.ordered(locations)
        for location in ordered {
            try LocatedReads.validate(location, streamSize: stream.count)
        }
        for location in ordered {
            if Task.isCancelled { throw AEAError.cancelled }
            // Slices from the header on, as large as the entry needs (up to 1 MiB): the walk stops at the next header.
            let slice = min(1 << 20, max(64 << 10, location.dataOffset + location.dataSize - location.headerOffset + 1_024))
            let source = FileBlocks(
                stage: ArchiveFileStage(file: file), slices: slice, file: (stream.lowerBound + location.headerOffset)..<stream.upperBound, extraBuffers: 1, consumerBuffers: 1,
                carryCapacity: AppleArchive.headerCarryCapacity, budget: options.resolvedBufferBudget(held: 0)
            )
            let walked = try WalkedLocations(CollectionOfOne(location), base: location.headerOffset)
            let walkStopped = try await ContentWalk.read(
                source, format: format, assurance: .none, counter: counter, decide: { header, _ in walked.decide(header) }, range: range,
                verifies: verifies, begin: { walked.begin($0, begin) }, piece: piece, end: { walked.end($0, $1, end) }, damaged: damaged, damagedBase: location.headerOffset
            )
            if try walked.finish(walkStopped: walkStopped) { return true }
        }
        return false
    }
}

public extension AppleArchiveFile {
    /// Reads the entries at `locations` (recorded by a walk of this archive) without walking the archive, as
    /// ``AEAArchive``'s `readContents(at:options:range:verifies:begin:piece:end:)` does (archive order, each distinct
    /// location once; each header checked against its location): a plain archive's entries each walked from its header
    /// in the file, a `pbz` stream's only from the blocks overlapping them (block headers read up to the last entry,
    /// a read each). Apple Archive streams have no checks: entries read to their end are `.noChecksum`, `.partialRange`
    /// when decoding stopped before (`.disabled` when `verifies` is `false`).
    ///
    /// - Throws: ``AEAError``: a block that doesn't decode; ``AEAError/invalidArchive(_:)`` for a location outside the
    ///   stream or whose header isn't an entry with the location's data; ``AEAError/cancelled``.
    func readContents(
        at locations: some Collection<StreamEntryLocation>, options: AEAReadOptions = .init(), range: Range<Int>? = nil,
        verifies: Bool = true,
        begin: (StreamEntryLocation) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryLocation, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        try await readContents(at: locations, options: options, counter: nil, range: range, verifies: verifies, begin: begin, piece: piece, end: end)
    }

    package func readContents(
        at locations: some Collection<StreamEntryLocation>, options: AEAReadOptions, counter: ContentReadCounter?,
        range: Range<Int>?, verifies: Bool,
        begin: (StreamEntryLocation) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryLocation, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        // One copy of the caller's collection (an array's is its buffer): its elements are then read without the generic
        // witnesses, which allocate per element when this isn't specialized for the caller's collection.
        let locations = Array(locations)
        guard let compression else {
            return try await PlainLocations.read(
                locations, file: file, stream: 0..<size, format: .appleArchive, options: options, counter: counter, range: range, verifies: verifies,
                begin: begin, piece: piece, end: end
            )
        }
        return try await PBZLocations.read(
            locations, file: file, stream: 0..<size, compression: compression, blockSize: blockSize, format: .appleArchive, assurance: .none,
            options: options, counter: counter, range: range, verifies: verifies, begin: begin, piece: piece, end: end
        )
    }
}

/// Reads by location in a `pbz` stream in a file: only the blocks overlapping the entries.
enum PBZLocations {
    nonisolated(nonsending) static func read(
        _ locations: some Collection<StreamEntryLocation>, file: InputFile, stream: Range<Int>, compression: AppleArchiveCompression,
        blockSize: Int, format: LocatedHeaderFormat, assurance: ContentAssurance, options: AEAReadOptions, counter: ContentReadCounter?,
        range: Range<Int>?, verifies: Bool, begin: LocatedFeed.Begin, piece: LocatedFeed.Piece, end: LocatedFeed.End
    ) async throws(AEAError) -> Bool {
        // Locations checked, and nothing read, before the block table: it's read only as far as the last one needs.
        let reads = try LocatedReads.plan(locations, range: range, streamSize: nil)
        guard let last = reads.map(\.span.upperBound).max() else { return false }
        let stage = ArchiveFileStage(file: file)
        let blocks = try FileBlocks.pbzBlocks(stage: stage, file: stream, blockSize: blockSize, through: last)
        let streamSize = blocks.last.map { $0.rawOffset + $0.rawSize } ?? 0
        guard last <= streamSize else {
            throw AEAError.invalidArchive("a location past the stream's \(streamSize) bytes (its blocks end there)")
        }
        let chosen = LocatedReads.units(of: reads, count: blocks.count, start: { blocks[$0].rawOffset }, size: { blocks[$0].rawSize })
        var feed = LocatedFeed(reads, format: format, assurance: assurance, verifies: verifies)
        let decoders = options.decoders(for: DecompressionFormat(pbzBlock: compression), into: .memory)
        let source = FileBlocks(
            stage: stage, pbz: compression, blockSize: blockSize, blocks: blocks, chosen: chosen, decoders: decoders,
            extraBuffers: options.resolvedExtraBuffers(held: 0, decoders: decoders), budget: options.resolvedBufferBudget(held: 0)
        )
        return try await LocatedReads.decode(
            source, into: &feed, assured: assurance == .blocks ? nil : false, counter: counter, begin: begin, piece: piece, end: end
        )
    }
}

public extension StreamArchive {
    /// Reads the entries at `locations` (recorded by a walk of this archive), as ``AEAArchive``'s
    /// `readContents(at:options:range:verifies:begin:piece:end:)` does (archive order, each distinct location once;
    /// each header checked against its location). A plain tar or cpio's entries are each walked from its header in the
    /// file. A compressed one's are walked again, stopped after the last entry asked for: going to the xz blocks or
    /// lzip members holding an entry isn't done yet, and gzip, bzip2, one-block xz, and Zstandard can't be entered in
    /// the middle. Checks as the walk's: `.noChecksum` read to the end, `.partialRange` when decoding stopped before
    /// (`.disabled` when `verifies` is `false`). A newc cpio hard link's names whose data its last name carries have no
    /// location of their own (header offset -1): they're refused, and the name carrying the data is read instead.
    ///
    /// - Throws: ``AEAError``: a stream that doesn't decode; ``AEAError/invalidArchive(_:)`` for a location outside the
    ///   stream, without a header offset, or naming no entry with its data; ``AEAError/cancelled``.
    func readContents(
        at locations: some Collection<StreamEntryLocation>, options: AEAReadOptions = .init(), range: Range<Int>? = nil,
        verifies: Bool = true,
        begin: (StreamEntryLocation) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryLocation, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        try await readContents(at: locations, options: options, counter: nil, range: range, verifies: verifies, begin: begin, piece: piece, end: end)
    }

    package func readContents(
        at locations: some Collection<StreamEntryLocation>, options: AEAReadOptions, counter: ContentReadCounter?,
        range: Range<Int>?, verifies: Bool,
        begin: (StreamEntryLocation) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryLocation, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        // One copy of the caller's collection (an array's is its buffer): its elements are then read without the generic
        // witnesses, which allocate per element when this isn't specialized for the caller's collection.
        let locations = Array(locations)
        // An `ar` member's long name is in a table its walk must pass, and a stripped RPM payload's hard links count
        // down from its start: those are walked again from the beginning.
        let goesOn = locations.contains { $0.dataSize < 0 }
        if let blocks, !goesOn {
            return try await PBZLocations.read(
                locations, file: file, stream: self.range, compression: blocks.compression, blockSize: blocks.blockSize, format: .cpio,
                assurance: .blocks, options: options, counter: counter, range: range, verifies: verifies, begin: begin, piece: piece, end: end
            )
        }
        if compression == nil, blocks == nil, kind != .ar, rpm == nil, !goesOn {
            return try await PlainLocations.read(
                locations, file: file, stream: self.range, format: streamFormat, options: options, counter: counter, range: range, verifies: verifies,
                begin: begin, piece: piece, end: end, damaged: damaged
            )
        }
        let walked = try WalkedLocations(locations)
        if walked.isEmpty { return false }
        let walkStopped = try await readContents(
            options: options, counter: counter, selecting: { header, _ in walked.decide(header) }, range: range, verifies: verifies,
            begin: { walked.begin($0, begin) }, piece: piece, end: { walked.end($0, $1, end) }
        )
        return try walked.finish(walkStopped: walkStopped)
    }
}

public extension XIPArchive {
    /// Reads the entries at `locations` (recorded by a walk of this `.xip`) without walking: only the pbzx blocks
    /// overlapping each entry are decoded (the blocks' headers read up to the last entry, a read each), in archive
    /// order, each distinct location once, each cpio header checked against its location. Checks as the walk's
    /// (``readContents(options:selecting:range:verifies:begin:piece:end:)``), per block given; the content's signed
    /// SHA-1 covers the whole content and isn't checked here. Entries other than files end `.noContents`.
    ///
    /// - Throws: ``AEAError``: a block that doesn't decode or fails its check; ``AEAError/invalidArchive(_:)`` for a
    ///   location outside the stream or whose header isn't an entry with the location's data; ``AEAError/cancelled``.
    func readContents(
        at locations: some Collection<StreamEntryLocation>, options: AEAReadOptions = .init(), range: Range<Int>? = nil,
        verifies: Bool = true,
        begin: (StreamEntryLocation) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryLocation, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        try await readContents(at: locations, options: options, counter: nil, range: range, verifies: verifies, begin: begin, piece: piece, end: end)
    }

    package func readContents(
        at locations: some Collection<StreamEntryLocation>, options: AEAReadOptions, counter: ContentReadCounter?,
        range: Range<Int>?, verifies: Bool,
        begin: (StreamEntryLocation) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryLocation, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        // One copy of the caller's collection (an array's is its buffer): its elements are then read without the generic
        // witnesses, which allocate per element when this isn't specialized for the caller's collection.
        let locations = Array(locations)
        return try await PBZLocations.read(
            locations, file: file, stream: contentStart..<(contentStart + contentSize), compression: .lzma, blockSize: blockSize,
            format: .cpio, assurance: .blocks, options: options, counter: counter, range: range, verifies: verifies,
            begin: begin, piece: piece, end: end
        )
    }
}
