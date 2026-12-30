import Bytes
import BytesCompression
import BytesCompressionAsync
import Disk

/// A `pbz` stream in a file (`pbzx`, `pbze`, any letter), whatever it holds: an Apple Archive (`.aar`), or a cpio (a `.xip`'s
/// content, a package's payload). Its header read; ``source(file:range:options:heldBeyondDecoding:)`` decodes it.
struct PBZStream: Sendable {
    let compression: AppleArchiveCompression
    /// The largest block.
    let blockSize: Int

    init(compression: AppleArchiveCompression, blockSize: Int) {
        self.compression = compression
        self.blockSize = blockSize
    }

    /// The stream `head` (its first ``PBZ/headerSize`` bytes, or more) starts; `nil` when it starts something else.
    ///
    /// - Throws: ``AEAError`` for a `pbz` header with a letter or a block size this doesn't read.
    init?(_ head: RawSpan) throws(AEAError) {
        let header = try rethrowing(as: { AEAError(.framing($0)) }) { () throws(PBZError) in try PBZ.header(head) }
        guard let header else { return nil }
        self.init(compression: header.compression, blockSize: header.blockSize)
    }

    /// The decoded stream at `range` of `file` as a chunk source (not yet running). The walker reads the blocks: they carry its
    /// headers and names.
    func source(file: InputFile, range: Range<Int>, options: AEAReadOptions, heldBeyondDecoding held: Int) -> FileBlocks {
        let decoders = options.decoders(for: DecompressionFormat(pbzBlock: compression), into: held > 0 ? .files : .memory)
        let stage = ArchiveFileStage(file: file, blocks: options)
        return FileBlocks(
            stage: stage, pbz: compression, blockSize: blockSize, file: range, decoders: decoders,
            extraBuffers: options.resolvedExtraBuffers(held: held, decoders: decoders), heldBuffers: held,
            consumerBuffers: ExtractionSink.walkBuffers(held: held, blockCapacity: blockSize), readsInPlace: stage.readsInPlace,
            carryCapacity: AppleArchive.headerCarryCapacity, budget: options.resolvedBufferBudget(held: held)
        )
    }
}
