import Bytes
import BytesAsync
import BytesCompression
import BytesCompressionAsync
import BytesCrypto
import Disk
import Foundation
import Synchronization

// An archive's segments are decoded by BytesCompressionAsync's `ParallelBlockDecoder` (ARCHITECTURE.md §4): decoder
// tasks, the buffer pool, order, failure, and cancellation are the engine's, shared with `pbz` blocks; what's AEA's is
// this stage's hooks around the engine's reading and decoding: a segment's description, its MAC, decryption, and its
// checksum (and the mapping, when the archive is mapped).

/// How segments' stored bytes are read from the archive.
public enum SegmentInput: String, Sendable, CaseIterable {
    /// Positioned reads into one buffer per decoder: memory bounded by the decoders.
    case read
    /// The whole archive mapped, decoders reading the mapping: no copy, the kernel pages it in. If another process
    /// truncates the file while it's read, on FAT, exFAT, and network volumes the process gets SIGBUS (positioned reads
    /// would get an error instead; APFS and HFS+ keep the mapping's bytes), and so it does wherever the volume goes away
    /// under the mapping (an ejected external disk, a disk image). The default where neither can happen: internal
    /// volumes (``AEAReadOptions/resolvedInput(encrypted:mappingCanFault:)``).
    case mapped
}

/// The decoded chunks NativeAEA's walkers and writers read: an AEA archive's segments, or a `pbz` stream's blocks,
/// each in a pool buffer, in order, failing with ``AEAError``.
public typealias ChunkSource = OrderedBlockSource<AEAError>

/// An archive's segments, decoded in parallel and handed out in order.
public typealias SegmentStream = ParallelBlockDecoder<AEASegmentStage>

extension AEAArchive {
    /// The archive's segments as a source (not yet running), decoded into a pool the engine sizes within the options'
    /// ``AEAReadOptions/bufferBudget``: a buffer per decoder, the options' extra ones, `heldBuffers` (writers'
    /// references), and one more; all of them, or `range` (a partial decryption's).
    ///
    /// - Parameters:
    ///   - consumerBuffers: What the consumer holds while it waits for its next segment (``ExtractionSink/walkBuffers(held:blockCapacity:)``).
    ///   - heldUntilActivated: What the consumer's side holds, beyond one buffer, until the pool's `activateAll()`, if
    ///     not `heldBuffers` and `consumerBuffers` from the start (``AEAPayload``).
    ///   - carryCapacity: The room before each segment's bytes for a header that starts in the segment before:
    ///     ``AppleArchive/headerCarryCapacity`` for the segments a walker reads, 0 for others.
    func segmentStream(
        _ options: AEAReadOptions, heldBuffers: Int = 0, consumerBuffers: Int = 1, heldUntilActivated: Int? = nil, segments range: Range<Int>? = nil,
        carryCapacity: Int
    ) throws(AEAError) -> SegmentStream {
        try segmentStream(
            options, heldBuffers: heldBuffers, consumerBuffers: consumerBuffers, heldUntilActivated: heldUntilActivated, segments: range,
            carryCapacity: carryCapacity
        ) { $0 }
    }

    /// The archive's segments as ``segmentStream(_:heldBuffers:consumerBuffers:heldUntilActivated:segments:carryCapacity:)``
    /// makes them, through a stage made from the segments' own (``AEASegmentStage``): one that adds work on the decoders'
    /// tasks (decrypting to a file writes each segment there).
    func segmentStream<Stage: IndexedBlockStage & BlockReadingStage>(
        _ options: AEAReadOptions, heldBuffers: Int = 0, consumerBuffers: Int = 1, heldUntilActivated: Int? = nil, segments range: Range<Int>? = nil,
        carryCapacity: Int, stage makeStage: (AEASegmentStage) -> Stage
    ) throws(AEAError) -> ParallelBlockDecoder<Stage> {
        let input = segmentInput(options)
        let stage = try makeStage(
            AEASegmentStage(
                archive: self, verifyMACs: options.verifyMACs, verifyChecksums: options.verifyChecksums, input: input, counter: options.decodeCounter
            )
        )
        // A decoder's read buffer: for positioned reads, and for decrypting (mapped input too). Only compressed segments
        // use it (a stored one is read, and decrypted, in its output buffer).
        let scratch = input == .read || isEncrypted ? largestCompressedSegment + 64 : nil
        let format = DecompressionFormat(aeaSegment: rootHeader.compression)
        // Decrypting to a file holds no buffers: its decoders write, every core one.
        let decoders = options.decoders(for: format, into: heldBuffers > 0 ? .files : .memory, checked: true)
        return ParallelBlockDecoder(
            stage: stage, blocks: range ?? 0..<segments.count, format: format, blockCapacity: rootHeader.segmentSize, decoders: decoders,
            extraBuffers: options.resolvedExtraBuffers(held: heldBuffers, decoders: decoders), heldBuffers: heldBuffers,
            consumerBuffers: consumerBuffers, heldUntilActivated: heldUntilActivated, scratchCapacity: scratch,
            carryCapacity: carryCapacity, budget: options.resolvedBufferBudget(held: heldBuffers)
        )
    }

    /// How this archive's segments are read under `options` (``AEAReadOptions/resolvedInput(encrypted:mappingCanFault:)``).
    func segmentInput(_ options: AEAReadOptions) -> SegmentInput {
        // The volume is asked only when the options leave it to the archive.
        // A split archive is read, whatever they say: its parts can't be mapped as one.
        if let input = options.input { return file.isSplit ? .read : input }
        return options.resolvedInput(encrypted: isEncrypted, mappingCanFault: !isEncrypted && file.mappingCanFault)
    }
}

/// One segment's work on its decoder's task, as hooks around the engine's reading and decoding
/// (`BlockReadingStage`'s default `decode`): the engine reads the segment (a stored one straight into its output,
/// others into the read buffer) or takes it from the mapping; ``prepare(_:stored:into:)`` checks its MAC and decrypts
/// it (in place where it was read; from the mapping into the output or the read buffer); the engine decodes it (or
/// copies a stored one from the mapping); ``verify(_:raw:)`` checks its checksum.
public struct AEASegmentStage: IndexedBlockStage, BlockReadingStage {
    public typealias Failure = AEAError

    let archive: AEAArchive
    let verifyMACs: Bool
    let verifyChecksums: Bool
    /// The archive mapped read-only (Disk's `MappedFile`, read front to back), for ``SegmentInput/mapped``.
    let mapping: MappedFile?
    /// Tests' count of segments decoded (``AEAReadOptions/decodeCounter``).
    let counter: ContentReadCounter?

    init(archive: AEAArchive, verifyMACs: Bool, verifyChecksums: Bool, input: SegmentInput, counter: ContentReadCounter? = nil) throws(AEAError) {
        self.archive = archive
        self.verifyMACs = verifyMACs
        self.verifyChecksums = verifyChecksums
        self.counter = counter
        if input == .mapped {
            // The whole file: its size is the container's (checked when the archive opened).
            mapping = try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in try archive.file.map(access: .sequential) }
        } else {
            mapping = nil
        }
    }

    public func block(_ index: Int) -> BlockJob {
        let segment = archive.segments[index]
        return BlockJob(
            index: index, rawOffset: segment.rawOffset, rawSize: segment.rawSize, storedSize: segment.compressedSize,
            fileOffset: segment.fileOffset
        )
    }

    @unsafe
    public func read(at offset: Int, into destination: UnsafeMutableRawBufferPointer) throws(AEAError) {
        try unsafe AEAArchive.readFully(archive.file, at: offset, into: destination)
    }

    @unsafe
    public func storedBytes(of job: BlockJob) -> UnsafeRawBufferPointer? {
        guard let mapping else { return nil }
        // The segment asked for as a whole before it's read: without it, 32 decoders faulting through the mapping a page
        // at a time made Xcode's `.aea` extraction 8.5% slower than positioned reads (4 s more CPU); with it, the same
        // speed (NativeAEA/RESULTS.md, 2026-12-19).
        mapping.willNeed(job.fileOffset..<(job.fileOffset + job.storedSize))
        // Unsafe: a buffer into the mapping. Safe: within it (segment offsets are checked against the file's size when
        // the archive opens, and `buffer` checks again); the stage keeps the mapping while decoders run.
        return unsafe mapping.buffer(job.fileOffset..<(job.fileOffset + job.storedSize))
    }

    /// The segment's MAC over its stored bytes; then, for encrypted profiles, AES-CTR decryption into `destination`
    /// (in place when the engine read the segment there).
    @unsafe
    public func prepare(_ job: BlockJob, stored: UnsafeRawBufferPointer, into destination: UnsafeMutableRawBufferPointer) throws(AEAError) -> Bool {
        if verifyMACs {
            try unsafe SegmentChecks.verifyMAC(archive, segment: job.index, stored: RawSpan(_unsafeBytes: stored)) // Valid for the call: safe.
        }
        guard archive.isEncrypted else { return false }
        // The engine gives the read buffer for compressed segments: `segmentStream` makes one whenever the archive is
        // encrypted.
        precondition(destination.count == stored.count, "an encrypted segment with nowhere to decrypt it")
        var key = archive.segmentSecrets[job.index].key
        defer { secureZero(&key) }
        // The output or the read buffer, this decoder's own, `storedSize` bytes: safe.
        var target = unsafe MutableRawSpan(_unsafeBytes: destination)
        if unsafe stored.baseAddress == UnsafeRawPointer(destination.baseAddress) {
            key.crypt(&target)
        } else {
            unsafe key.crypt(RawSpan(_unsafeBytes: stored), into: &target) // The mapping, valid for the call: safe.
        }
        return true
    }

    public func verify(_ job: BlockJob, raw: RawSpan) throws(AEAError) {
        counter?.segmentsDecoded.add(1, ordering: .relaxed)
        if verifyChecksums { try SegmentChecks.verifyChecksum(archive, segment: job.index, raw: raw) }
    }
}

/// A file read in `pbz` blocks or plain slices (an `.aar`, a `.xip`'s content): the engine's default reading, through
/// Disk's `InputFile`.
public struct ArchiveFileStage: BlockReadingStage {
    public typealias Failure = AEAError

    let file: InputFile
    /// The same file, for blocks decoded where they are, and for a stream that has to be in memory as a whole to be decoded by several tasks.
    private let mapping: MappedFile?
    /// Whether what's asked for is `pbz` blocks, each read as a whole by its decoder.
    private let hasBlocks: Bool

    init(file: InputFile) {
        self.file = file
        mapping = nil
        hasBlocks = false
    }

    /// The stage for a `pbz` stream's blocks: decoded from a mapping of the file where `options` have an archive read so
    /// (``AEAReadOptions/resolvedInput(encrypted:mappingCanFault:)``), and then with no read buffers.
    init(file: InputFile, blocks options: AEAReadOptions) {
        self.file = file
        let isMapped = !file.isSplit && options.resolvedInput(encrypted: false, mappingCanFault: file.mappingCanFault) == .mapped
        mapping = isMapped ? try? file.map(access: .sequential) : nil
        hasBlocks = true
    }

    /// Whether blocks are decoded from the mapping.
    var readsInPlace: Bool { hasBlocks && mapping != nil }

    /// The stage for a compressed stream of `count` bytes: one whose format is decoded by several tasks only where it's mapped (DEFLATE) maps the file, unless that
    /// could fault (an external disk that's unplugged ends a program that reads a mapping of it).
    init(file: InputFile, for format: DecompressionFormat, count: Int, decoders: Int) {
        self.file = file
        mapping = if case .deflate = format, decoders >= 3, count >= 512 << 10, !file.mappingCanFault { try? MappedFile(readingAheadIn: file) } else { nil }
        hasBlocks = false
    }

    @unsafe
    public func read(at offset: Int, into destination: UnsafeMutableRawBufferPointer) throws(AEAError) {
        try unsafe AEAArchive.readFully(file, at: offset, into: destination)
    }

    @unsafe
    public func storedBytes(of job: BlockJob) -> UnsafeRawBufferPointer? {
        guard let mapping, job.fileOffset >= 0, job.storedSize >= 0, job.fileOffset <= mapping.count - job.storedSize else { return nil }
        // Asked for as a whole, as an AEA segment is (``AEASegmentStage``).
        if hasBlocks { mapping.willNeed(job.fileOffset..<(job.fileOffset + job.storedSize)) }
        // Unsafe: an address in the mapping. Safe: within it, and the engine keeps this stage, which keeps the mapping, while it reads.
        return unsafe mapping.buffer(job.fileOffset..<(job.fileOffset + job.storedSize))
    }

    public func willRead(from offset: Int, to end: Int) -> Int {
        guard let mapping, offset < end, end <= mapping.count else { return end }
        return mapping.readAhead(at: offset, within: offset..<end)
    }
}
