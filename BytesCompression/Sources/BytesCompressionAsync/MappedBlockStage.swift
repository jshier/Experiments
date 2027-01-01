internal import Bytes
public import BytesAsync
public import BytesCompression

/// An archive in memory (a mapping), as the engine reads one item's compressed stream in it: for a large item that several tasks decode
/// (``ParallelStreamSource/makeShare(of:in:format:lanes:on:into:expectedSize:budget:heldBlocks:)``).
@safe
public struct MappedBlockStage<Failure: BlockDecodingFailure>: BlockReadingStage, @unchecked Sendable {
    // Unchecked: the pointer, to bytes that nobody writes.
    private let bytes: UnsafeRawBufferPointer
    private let owner: any AnyObject & Sendable
    private let readAhead: @Sendable (_ position: Int, _ range: Range<Int>) -> Int

    /// - Parameters:
    ///   - bytes: The archive's. Unsafe: they must stay as they are for as long as `owner` lives.
    ///   - owner: Kept while the engine runs.
    ///   - readAhead: Has the disk read on from a position within a range, and says from where to ask again (Disk's `MappedFile.readAhead(at:within:)`).
    @unsafe
    public init(_ bytes: UnsafeRawBufferPointer, keeping owner: any AnyObject & Sendable, readAhead: @escaping @Sendable (_ position: Int, _ range: Range<Int>) -> Int) {
        unsafe self.bytes = bytes
        self.owner = owner
        self.readAhead = readAhead
    }

    @unsafe
    public func read(at offset: Int, into destination: UnsafeMutableRawBufferPointer) throws(Failure) {
        guard offset >= 0, unsafe offset <= bytes.count - destination.count else { throw Failure(.decoding(.insufficientData, block: 0, kind: .stream)) }
        // Unsafe: a copy between buffers. Safe: both are `destination.count` bytes, checked above.
        unsafe destination.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + destination.count)]))
    }

    @unsafe
    public func storedBytes(of job: BlockJob) -> UnsafeRawBufferPointer? {
        guard job.fileOffset >= 0, job.storedSize >= 0, unsafe job.fileOffset <= bytes.count - job.storedSize else { return nil }
        // Unsafe: part of the bytes. Safe: within them, and the engine keeps this stage, which keeps their owner, while it reads.
        return unsafe UnsafeRawBufferPointer(rebasing: bytes[job.fileOffset..<(job.fileOffset + job.storedSize)])
    }

    public func willRead(from offset: Int, to end: Int) -> Int { offset < end ? readAhead(offset, offset..<end) : end }
}

public extension ParallelStreamSource {
    /// A source for a large item of an archive, decoded by several tasks: DEFLATE wherever its blocks begin, bzip2 by block, Zstandard by frame, xz by block. `nil` where its
    /// format, its size, or how it was compressed leaves nothing to split: one task decodes it then, as any other item.
    ///
    /// - Parameters:
    ///   - range: The item's stream in the archive.
    ///   - lanes: The tasks for it (``/BytesAsync/DecodingShares/Part/lanes``).
    ///   - expectedSize: What it says it decodes to: a guess.
    ///   - budget: The memory for all that's decoded at once: the item's part of it is its part of the cores.
    ///   - heldBlocks: How many blocks of a megabyte the consumer holds while it waits for the next.
    static func makeShare<Failure: BlockDecodingFailure>(
        of range: Range<Int>, in stage: Stage, format: DecompressionFormat, lanes: Int, on system: SystemResources, into output: DecodedOutput, expectedSize: Int?, budget: Int,
        heldBlocks: Int = 1
    ) -> any StreamingBlockSource<Failure>? where Stage == MappedBlockStage<Failure> {
        switch format {
        case .deflate, .bzip2, .zstd, .xz: break
        default: return nil
        }
        guard lanes >= 2 else { return nil }
        // (A megabyte is what a writer writes at once.)
        return makeParallel(
            stage: stage, format: format, file: range, blockSize: 1 << 20, decoders: min(lanes, system.decoders(decodingAt: format.decodingRate, into: output)), chosenFor: system,
            expectedSize: expectedSize, extraBuffers: 2, consumerBuffers: heldBlocks, budget: budget / max(1, system.cores) * min(lanes, system.cores)
        )
    }
}
