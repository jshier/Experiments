internal import Bytes
internal import BytesAsync
internal import BytesCompression
internal import BytesCompressionAsync
internal import Disk

// A large folder whose compressor is Deflate or bzip2, neither of which can be cut into runs up front, decoded by several tasks (BytesCompressionAsync's
// `ParallelStreamSource.makeShare`), as far as the other folders leave cores idle (BytesAsync's `DecodingShares`). The rest of the folder's coders (a filter, BCJ2 with its
// small streams) run in the worker that has the folder, over the blocks as they come.
//
// Blocks are handed out up to about a megabyte before damage, and what's wrong isn't said as one decoder would. So a folder that fails this way is decoded again by its
// worker alone, which gives what it always gave.

/// A coder's output that comes from elsewhere, for the coders after it: a staged folder's runs, or a compressor's blocks.
protocol CoderFeed: ByteStream {
    /// Waits for what the coders read to put out `count` more bytes, at most ``RunFeed/slice``.
    nonisolated(nonsending) func prepare(_ count: Int) async
}

/// The engine's failure: only whether there was one matters.
struct LaneFailure: BlockDecodingFailure {
    let isCancellation: Bool

    init(_ error: BlockDecodingError) {
        isCancellation = if case .cancelled = error { true } else { false }
    }
}

/// How a folder is decoded by several tasks.
struct LaneCoder: Sendable {
    /// The compressor, by its place in the folder.
    var coder: Int
    var format: DecompressionFormat
    /// Its pack stream, in the archive.
    var packed: Range<Int>
    /// What it decodes to.
    var size: Int

    /// The folder's largest coder that several tasks can decode, reading a pack stream; `nil` without one that's worth it.
    init?(_ folder: Folder, in database: Database) {
        var found: LaneCoder?
        for position in 0..<folder.coders.count {
            let coder = database.coders[folder.coders.lowerBound + position]
            let format: DecompressionFormat
            switch coder.method {
            case Coder.Method.deflate: format = .deflate(.raw)
            case Coder.Method.bzip2: format = .bzip2
            default: continue
            }
            let size = database.unpackSizes[folder.unpackSizes.lowerBound + position]
            guard UInt64(size) >= DecodingShares.leastByteCount, size > found?.size ?? 0,
                  let packed = folder.packedInputs.firstIndex(where: { database.packedInputs[$0] == Int32(coder.firstInput) }) else { continue }
            let stream = folder.firstPackStream + (packed - folder.packedInputs.lowerBound)
            found = LaneCoder(coder: position, format: format, packed: database.packOffsets[stream]..<database.packOffsets[stream + 1], size: size)
        }
        guard let found else { return nil }
        self = found
    }

    private init(coder: Int, format: DecompressionFormat, packed: Range<Int>, size: Int) {
        (self.coder, self.format, self.packed, self.size) = (coder, format, packed, size)
    }

    /// The folder's share of the machine is `lanes`: its compressor's blocks, or `nil` where there's nothing to split (or a set's volumes cut it).
    func source(_ archive: ArchiveStorage, lanes: Int, options: SevenZipExtractionOptions, into output: DecodedOutput, readsWhole: Bool) -> any StreamingBlockSource<LaneFailure>? {
        guard lanes >= 2 else { return nil }
        let part = archive.parts.run(at: packed)
        guard part.range.count == packed.count else { return nil }
        let file = part.file
        // Unsafe: the mapping's bytes. Safe: the stage keeps the mapping.
        let stage = unsafe MappedBlockStage<LaneFailure>(file.buffer(0..<file.count), keeping: file) { file.readAhead(at: $0, within: readsWhole ? 0..<file.count : $1) }
        return ParallelStreamSource.makeShare(
            of: part.range, in: stage, format: format, lanes: lanes, on: options.resources, into: output, expectedSize: size, budget: options.decoderMemory / 2,
            heldBlocks: LaneFeed.heldBlocks
        )
    }
}

/// A compressor's blocks as the coders after it read them, in order: only what ``prepare(_:)`` waited for.
final class LaneFeed: CoderFeed {
    /// The most blocks (of a megabyte) held while waiting for the next: what ``RunFeed/slice`` and ``RunFeed/readAhead`` reach over.
    static let heldBlocks = 3

    private let source: any StreamingBlockSource<LaneFailure>
    /// Blocks waited for and not read to their end; the first's bytes before `start` are read.
    private var held: [Held] = []
    private var start = 0
    /// Bytes to read in `held`.
    private var available = 0
    /// Output still to come, the held blocks' included.
    private var remaining: Int
    private var isOver = false
    private var failure: SevenZipError?

    /// A block, given back when this goes.
    private final class Held {
        let block: DecodedBlock

        init(_ block: consuming DecodedBlock) { self.block = block }
    }

    init(_ source: any StreamingBlockSource<LaneFailure>, size: Int) {
        self.source = source
        remaining = size
    }

    nonisolated(nonsending) func prepare(_ count: Int) async {
        // (One byte more than there should be: whether there's more is for ``read(into:)`` to know.)
        while !isOver, available < min(count + RunFeed.readAhead, remaining + 1) {
            do throws(LaneFailure) {
                guard let block = try await source.nextBlock() else {
                    isOver = true
                    return
                }
                available += block.rawSize
                held.append(Held(block))
            } catch {
                isOver = true
                failure = error.isCancellation ? .cancelled : .decoding(.invalidValue, "")
            }
        }
    }

    func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool {
        guard remaining > 0 else { return false }
        guard output.freeCapacity > 0 else { return true }
        guard let first = held.first else { throw failure ?? .decoding(.insufficientData, "") }
        // More than the coder is said to put out stays unread if only so much is asked for. Who has room for more has one decoder fail: it's asked then.
        guard available <= remaining || output.freeCapacity <= remaining else { throw .sizeMismatch("", expected: UInt64(remaining), actual: UInt64(available)) }
        let count = min(first.block.rawSize - start, output.freeCapacity, remaining)
        output.append(copying: source.pool.bytes(first.block.buffer.index, at: start, count: count))
        start += count
        available -= count
        remaining -= count
        if start == first.block.rawSize {
            held.removeFirst()
            start = 0
        }
        return true
    }
}
