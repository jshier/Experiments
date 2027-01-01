public import Bytes

/// An `.xz` decoder that streams: ZIP's method 95, `.xz` files of any size in bounded memory.
///
/// ```swift
/// var decoder = XZDecoder()
/// let progress = try decoder.decompress(compressed, into: &output)   // as much as fits; call again for more
/// decoder.reset()                                                     // the next file
/// ```
///
/// Checks everything ``LZMA2Decoder/decompressAll(_:into:)`` does: stream headers, footers, block headers, and
/// indexes (their CRC-32s, each block's sizes against its header and the index, the footer against the
/// header), and each block's CRC-32 or CRC-64 of its content (SHA-256 checks are read, not verified). A file may
/// hold several streams, with stream padding between them. Blocks must use the LZMA2 filter alone.
///
/// The decoder works a unit at a time: a header, an LZMA2 chunk, a block's check, an index record. A unit is
/// decoded once all of it is in the input; until then, ``decompress(_:into:)`` consumes nothing more and asks
/// for input. The largest unit is an LZMA2 chunk, 65,542 bytes (``maximumUnitByteCount``), so a caller that
/// passes back what wasn't consumed, followed by more, needs that much room; passing the whole rest of the
/// file every time works as well. Chunks decode into a dictionary window the decoder owns, allocated when a block
/// starts at the block's dictionary (or its size, when its header states that, or the file's size hint from
/// ``reset(sizeHint:)``, whichever is smallest) plus room (as large as the dictionary up to `windowRoomLimit`,
/// and at least a chunk's 2 MiB), and kept across resets; only the pages the output reaches become resident.
///
/// The decode loops are ``LZMA2Decoder``'s, unchanged; decoding streams costs under 1% more instructions than
/// ``LZMA2Decoder/decompressAll(_:into:)``, which decodes into the caller's whole output.
@safe
public struct XZDecoder: ~Copyable {
    /// The default ``maximumDictionarySize``: 4 GiB, as `LZMADecoder`'s (an LZMA2 dictionary is at most 4 GiB less 1).
    public static var defaultMaximumDictionarySize: Int { LZMADecoder.defaultMaximumDictionarySize }

    /// The most dictionary the window keeps. A block whose dictionary is larger decodes until its output
    /// outgrows this plus the window's room (2 MiB or more), then throws ``BytesError/limitExceeded``.
    public let maximumDictionarySize: Int

    /// As `LZMADecoder.windowRoomLimit`: the most room the window keeps beyond the dictionary (it keeps at least
    /// a chunk's 2 MiB whatever this is).
    package var windowRoomLimit = LZMAWindow.defaultRoomLimit

    /// The file's decompressed size, if known: no window is larger.
    private var sizeHint: Int?
    /// For raw LZMA2 (``reset(rawDictionarySize:sizeHint:)``): the dictionary size. `nil` for xz files.
    private var rawDictionarySize: Int?
    /// For one block of a file on its own (``reset(block:)``): what the file's index says of it. `nil` for xz files.
    private var record: XZBlockLocation?

    private var workspace = LZMAWorkspace(count: LZMAProbabilities.count(lc: 4, lp: 0))
    var window = LZMAWindow()
    private var registers = LZMARegisters()
    private var model = LZMAModel(lc: 0, literalPositionMask: 0, positionMask: 0, dictionarySize: 0)
    private var stage = Stage.streamHeader
    private var failure: BytesError?

    // The stream.
    private var check = XZCheck.none
    private var blocks = XZIndexSummary()
    // The block.
    private var block = Block()
    // The index.
    private var listed = XZIndexSummary()
    private var indexRemaining = 0
    private var indexSize = 0
    private var indexCRC = CRC32()

    private enum Stage {
        case streamHeader
        /// A block header, or the index's indicator.
        case blockStart
        case chunk
        /// A block's padding and check.
        case blockEnd
        case indexCount
        case indexRecords
        /// The index's padding and CRC-32.
        case indexEnd
        case footer
        /// After a stream: padding, another stream, or the end.
        case streamPadding
        /// After raw LZMA2's end marker, or a block decoded on its own: the end (bytes after it are left alone).
        case ended
    }

    /// The current block's header and progress.
    private struct Block {
        var headerSize = 0
        var compressedSize: Int?
        var uncompressedSize: Int?
        /// The most it may decode to: its stated size; for a block on its own, at most its record's.
        var limit = Int.max
        var dictionarySize = 0
        /// LZMA2 bytes so far.
        var compressed = 0
        var uncompressed = 0
        var needsDictionaryReset = true
        var needsProperties = true
        var crc32 = CRC32()
        var crc64 = CRC64()
    }

    /// Creates a decoder, allocating its probability model.
    ///
    /// - Parameters:
    ///   - maximumDictionarySize: The most dictionary the window may keep.
    ///   - minimumWindowSize: The least window a block with a known size starts with (`LZMAWindow.minimumSize`).
    public init(maximumDictionarySize: Int = XZDecoder.defaultMaximumDictionarySize, minimumWindowSize: Int = 0) {
        precondition(maximumDictionarySize >= 0, "a negative dictionary limit")
        self.maximumDictionarySize = maximumDictionarySize
        window.minimumSize = max(minimumWindowSize, 0)
    }

    /// Prepares to decode a new file, discarding output not yet delivered. Keeps the allocations, and the last
    /// ``reset(sizeHint:)``'s hint.
    public mutating func reset() {
        stage = .streamHeader
        failure = nil
        registers.position = 0
        window.restart()
        if let rawDictionarySize {
            check = .none
            startBlock(headerSize: 0, compressedSize: nil, uncompressedSize: nil, dictionarySize: rawDictionarySize)
        } else if let record {
            check = record.check
            blocks = XZIndexSummary()
            stage = .blockStart
        }
    }

    /// Prepares to decode a new file whose decompressed size the container records (zip does), discarding output
    /// not yet delivered.
    ///
    /// - Parameter sizeHint: The file's decompressed size, or `nil` if unknown. No block's window is made larger at first
    ///   (one an earlier file made larger stays), so a small file with a large dictionary costs only its size. It only
    ///   sizes memory: a file that outgrows it grows the window, up to its size with no hint.
    public mutating func reset(sizeHint: Int?) {
        self.sizeHint = sizeHint.map { max($0, 0) }
        rawDictionarySize = nil
        record = nil
        reset()
    }

    /// Prepares to decode one block of an `.xz` file on its own, as ``XZBlockIndex/locate(fileSize:maximumIndexSize:read:)`` located it: its bytes from its header through
    /// its check, discarding output not yet delivered. ``reset()`` then starts the same block again.
    ///
    /// Its check is verified, and its sizes against `block`'s, as ``LZMA2Decoder/decodeXZBlock(_:unpaddedSize:check:into:)`` does, but only once its output has been
    /// delivered. What's damaged fails in both, and nearly always with the same error: they look at a chunk's data, its sizes, and the input's end in another order. Its window is its dictionary and room, or its size where that's less.
    package mutating func reset(block: XZBlockLocation) {
        sizeHint = block.uncompressedSize
        rawDictionarySize = nil
        record = block
        reset()
    }

    /// Prepares to decode raw LZMA2 chunks (7z's LZMA2 coder: no xz framing), from the first chunk through the end
    /// marker (a 0 control byte), discarding output not yet delivered. ``reset()`` then starts another such stream.
    ///
    /// - Parameters:
    ///   - rawDictionarySize: The dictionary size the stream was made with (the coder's property byte says): matches
    ///     reaching farther are rejected. At most `UInt32.max`.
    ///   - sizeHint: As ``reset(sizeHint:)``'s.
    public mutating func reset(rawDictionarySize: Int, sizeHint: Int?) {
        precondition((0...Int(UInt32.max)).contains(rawDictionarySize), "an LZMA2 dictionary size out of range")
        self.sizeHint = sizeHint.map { max($0, 0) }
        self.rawDictionarySize = rawDictionarySize
        record = nil
        reset()
    }

    /// Starts a block (or a raw LZMA2 stream, with no header): its sizes, and a window for its dictionary.
    private mutating func startBlock(headerSize: Int, compressedSize: Int?, uncompressedSize: Int?, dictionarySize: Int) {
        block = Block(
            headerSize: headerSize, compressedSize: compressedSize, uncompressedSize: uncompressedSize,
            limit: min(uncompressedSize ?? .max, record?.uncompressedSize ?? .max), dictionarySize: dictionarySize
        )
        registers.position = 0
        let knownSize = switch (uncompressedSize, sizeHint) {
        case let (size?, hint?): min(size, hint)
        case let (size, hint): size ?? hint
        }
        window.start(
            dictionarySize: max(dictionarySize, LZMAModel.minimumDictionarySize), knownSize: knownSize,
            // Room for the largest chunk (2 MiB), which decodes whole, after a slide (which keeps up to 63 bytes more
            // than the dictionary).
            maximumDictionarySize: maximumDictionarySize, minimumRoom: (2 << 20) &+ 64, roomLimit: windowRoomLimit
        )
        stage = .chunk
    }

    /// Whether the decoder is after a stream's end, with all its output delivered: the file may end here, or
    /// stream padding or another stream may follow.
    package var isFinished: Bool { (stage == .streamPadding || stage == .ended) && window.delivered == registers.position }

    /// The window's size in bytes: what streaming has allocated (tests check a size hint bounds it, and that it grows).
    package var windowCapacity: Int { window.capacity }

    /// The most unconsumed input a call may need before it can make progress: the largest LZMA2 chunk, 6 bytes of
    /// header and 64 KiB of data.
    public static var maximumUnitByteCount: Int { 6 &+ 65_536 }

    /// Decodes as much of `input` as it can, appending to `output`, continuing the current file.
    ///
    /// Output can be split anywhere; input at unit boundaries (see ``XZDecoder``): a unit only partly in `input`
    /// isn't consumed, so pass the rest again, followed by more.
    ///
    /// - Parameters:
    ///   - input: The next compressed bytes, starting with any not consumed last time.
    ///   - output: Where to append decompressed bytes.
    /// - Returns: What was consumed and produced, and why it returned: ``TransformStatus/finished`` after a
    ///   stream's footer (and any stream padding) with all of `input` consumed and all output delivered (another
    ///   stream may follow). A file cut short keeps asking for input.
    /// - Throws: ``BytesError/checksumMismatch`` for a wrong CRC or check; ``BytesError/mismatch`` for a size or
    ///   index that disagrees with the blocks; ``BytesError/invalidValue`` for corrupt data or bytes that aren't a
    ///   stream; ``BytesError/unsupported`` for a filter other than LZMA2 alone, a reserved check type, or reserved
    ///   flags (SHA-256 checks are read but not verified); ``BytesError/insufficientData``
    ///   for a block header whose fields run past its end; ``BytesError/limitExceeded`` for a dictionary larger than
    ///   ``maximumDictionarySize`` once it's needed. After an error, every call throws it until the next ``reset()``.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        if let failure { throw failure }
        do throws(BytesError) {
            return try step(input, into: &output)
        } catch {
            failure = error
            throw error
        }
    }

    /// The streaming loop over `input`.
    private mutating func step(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        var position = 0
        var produced = 0
        let count = input.byteCount
        // Each unit is read only after checking that the input holds all of it (`available`), through checked
        // loads; the window is written after making room.
        while true {
            produced &+= window.deliver(upTo: registers.position, into: &output)
            guard window.delivered == registers.position else {
                return TransformProgress(consumed: position, produced: produced, status: .needsOutput)
            }
            let available = count &- position
            let needsInput = TransformProgress(consumed: position, produced: produced, status: .needsInput)
            // (A block on its own may end with its data: no padding, no check, and no more input to come.)
            if available == 0 && !(stage == .blockEnd && record != nil) || stage == .ended {
                let status: TransformStatus = stage == .streamPadding || stage == .ended ? .finished : .needsInput
                return TransformProgress(consumed: position, produced: produced, status: status)
            }
            let bytes = input.extracting(droppingFirst: position)
            switch stage {
            case .streamHeader:
                guard available >= XZ.headerSize else {
                    try XZ.checkHeaderPrefix(bytes)
                    return needsInput
                }
                check = try XZ.streamHeader(bytes)
                position &+= XZ.headerSize
                blocks = XZIndexSummary()
                stage = .blockStart

            case .blockStart:
                let sizeByte = Int(bytes.byte(at: 0))
                if sizeByte == 0 {
                    // The index's indicator (where a block's record says the block is).
                    guard record == nil else { throw .mismatch }
                    indexCRC = CRC32()
                    indexCRC.update(bytes.extracting(first: 1))
                    indexSize = 1
                    position &+= 1
                    stage = .indexCount
                    continue
                }
                let headerSize = (sizeByte &+ 1) &* 4
                guard available >= headerSize else { return needsInput }
                let header = try XZ.blockHeader(bytes, headerSize: headerSize)
                position &+= headerSize
                startBlock(
                    headerSize: headerSize, compressedSize: header.compressedSize, uncompressedSize: header.uncompressedSize,
                    dictionarySize: header.dictionarySize
                )

            case .chunk:
                let control = Byte(bytes.byte(at: 0))
                if control == 0 {
                    position &+= 1
                    if rawDictionarySize != nil {
                        stage = .ended
                        continue
                    }
                    block.compressed &+= 1
                    if let size = block.compressedSize, block.compressed != size { throw .mismatch }
                    if let size = block.uncompressedSize, block.uncompressed != size { throw .mismatch }
                    stage = .blockEnd
                    continue
                }
                // The control byte is checked as soon as it's here; the rest once the whole chunk is.
                let headerSize = try LZMA2ChunkHeader.headerSize(
                    control: control, needsDictionaryReset: block.needsDictionaryReset, needsProperties: block.needsProperties
                )
                guard available >= headerSize else { return needsInput }
                let chunk = try LZMA2ChunkHeader(bytes)
                let packed = chunk.packed
                let unpacked = chunk.unpacked
                guard packed <= available &- headerSize else { return needsInput }
                if let size = block.compressedSize, headerSize &+ packed > size &- block.compressed {
                    // (A block on its own is its caller's whole input, which then ends too soon.)
                    throw record == nil ? .mismatch : .insufficientData
                }
                if unpacked > block.limit &- block.uncompressed { throw .mismatch }

                // The whole chunk is here: apply its resets, then decode it.
                if chunk.resetsDictionary {
                    block.needsDictionaryReset = false
                    block.needsProperties = true
                    registers.position = 0
                    window.restart()
                }
                if chunk.setsProperties {
                    model = try LZMAModel(properties: chunk.properties(dictionarySize: block.dictionarySize))
                    block.needsProperties = false
                    // The workspace holds the probabilities for lc + lp <= 4.
                    LZMALoop.resetState(&registers, model, workspace: workspace)
                } else if chunk.resetsState {
                    LZMALoop.resetState(&registers, model, workspace: workspace)
                }
                try window.makeRoom(
                    unpacked, position: &registers.position, dictionarySize: max(block.dictionarySize, LZMAModel.minimumDictionarySize),
                    maximumDictionarySize: maximumDictionarySize
                )
                let start = registers.position
                let data = bytes.extracting(headerSize..<(headerSize &+ packed))
                if chunk.isLZMA {
                    // Unsafe and safe as `LZMALoop.decodeChunk`: the input holds `packed` bytes after the header (the
                    // span's base address, as it isn't empty), and the window `unpacked` after the position
                    // (`makeRoom`).
                    let dictionary = unsafe window.base!
                    let probabilities = unsafe workspace.base
                    try data.withUnsafeBytes { chunk throws(BytesError) in
                        try unsafe LZMALoop.decodeChunk(
                            chunk.baseAddress!.assumingMemoryBound(to: UInt8.self), packed: packed, &registers, model: model,
                            dictionary: dictionary, limit: start &+ unpacked, probabilities: probabilities
                        )
                    }
                } else {
                    // Unsafe: a copy of the `unpacked` bytes after the header, which the window has room for.
                    let destination = unsafe UnsafeMutableRawPointer(window.base! + start)
                    data.withUnsafeBytes { chunk in
                        unsafe destination.copyMemory(from: chunk.baseAddress!, byteCount: unpacked)
                    }
                    registers.position &+= unpacked
                }
                switch check {
                case .crc32: block.crc32.update(window.bytes(from: start, to: registers.position))
                case .crc64: block.crc64.update(window.bytes(from: start, to: registers.position))
                case .none, .sha256: break
                }
                block.compressed &+= headerSize &+ packed
                block.uncompressed &+= unpacked
                position &+= headerSize &+ packed

            case .blockEnd:
                let padding = (0 &- (block.headerSize &+ block.compressed)) & 3
                guard available >= padding &+ check.size else { return needsInput }
                var reader = LittleEndianBytesReader(bytes)
                try reader.readXZPadding(byteCount: padding)
                switch check {
                case .crc32:
                    guard try block.crc32.value == reader.read(UInt32.self) else { throw .checksumMismatch }
                case .crc64:
                    guard try block.crc64.value == reader.read(UInt64.self) else { throw .checksumMismatch }
                case .none, .sha256:
                    break // Not verified.
                }
                let unpadded = block.headerSize &+ block.compressed &+ check.size
                position &+= padding &+ check.size
                if let record {
                    guard unpadded == record.unpaddedSize, block.uncompressed == record.uncompressedSize else { throw .mismatch }
                    stage = .ended
                    continue
                }
                blocks.add(XZIndexRecord(unpadded: UInt64(unpadded), uncompressed: UInt64(block.uncompressed)))
                stage = .blockStart

            case .indexCount:
                var reader = LittleEndianBytesReader(bytes)
                let start = reader.position
                guard let records = try reader.ifComplete({ reader throws(BytesError) in try reader.readXZInteger() }) else {
                    return needsInput
                }
                guard records == UInt64(blocks.count) else { throw .mismatch }
                consumeIndex(reader.bytes(since: start), at: &position)
                listed = XZIndexSummary()
                indexRemaining = blocks.count
                stage = .indexRecords

            case .indexRecords:
                if indexRemaining == 0 {
                    guard listed == blocks else { throw .mismatch }
                    stage = .indexEnd
                    continue
                }
                var reader = LittleEndianBytesReader(bytes)
                let start = reader.position
                guard let record = try reader.ifComplete({ reader throws(BytesError) in try reader.readXZIndexRecord() }) else {
                    return needsInput
                }
                listed.add(record)
                consumeIndex(reader.bytes(since: start), at: &position)
                indexRemaining &-= 1

            case .indexEnd:
                let padding = (0 &- indexSize) & 3
                guard available >= padding &+ 4 else { return needsInput }
                var reader = LittleEndianBytesReader(bytes)
                try reader.readXZPadding(byteCount: padding)
                indexCRC.update(bytes.extracting(first: padding))
                guard try indexCRC.value == reader.read(UInt32.self) else { throw .checksumMismatch }
                indexSize &+= padding &+ 4
                position &+= padding &+ 4
                stage = .footer

            case .footer:
                guard available >= XZ.headerSize else { return needsInput }
                try XZ.checkFooter(bytes, indexSize: indexSize, check: check)
                position &+= XZ.headerSize
                stage = .streamPadding

            case .streamPadding:
                // Zeros, four at a time; anything else starts another stream.
                if available >= 4 {
                    if bytes.load(fromByteOffset: 0, as: UInt32.self) == 0 {
                        position &+= 4
                    } else {
                        stage = .streamHeader
                    }
                    continue
                }
                for index in 0..<available where bytes.byte(at: index) != 0 {
                    stage = .streamHeader
                    break
                }
                if stage == .streamPadding { return needsInput } // Part of a group of zeros.

            case .ended:
                preconditionFailure("returned above")
            }
        }
    }

    /// Consumes `bytes` of the index, adding them to its CRC and size.
    private mutating func consumeIndex(_ bytes: RawSpan, at position: inout Int) {
        indexCRC.update(bytes)
        indexSize &+= bytes.byteCount
        position &+= bytes.byteCount
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension XZDecoder: @unchecked Sendable {}

extension XZDecoder: ResettableByteTransform {
    public typealias Failure = BytesError

    /// Decodes as ``decompress(_:into:)`` does. At `.finish`, input that ends inside a stream throws
    /// ``BytesError/insufficientData``; otherwise the end of an xz stream reads as ``TransformStatus/needsInput``,
    /// since another may follow (raw LZMA2's end and a block's are final: ``TransformStatus/finished``).
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        var progress = try decompress(input, into: &output)
        if flush == .finish {
            if progress.status == .needsInput { throw .insufficientData } // The input ended inside a stream.
        } else if progress.status == .finished && stage != .ended {
            progress.status = .needsInput
        }
        return progress
    }
}
