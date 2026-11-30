internal import Bytes

/// Apple's framed LZFSE (`bvx2`, `bvx1`, `bvxn`, `bvx-`, `bvx$`) and LZ4 (`bv41`, `bv4-`, `bv4$`) streams, decoded a
/// block at a time: what `compression_tool` and Compression's stream API write, of any length, in bounded memory.
///
/// Every block's header states its decoded size, so a block goes straight into the caller's buffer, after the history
/// there, when it fits the room left; otherwise into a window, after a copy of that history, and out from there (see
/// `FramedBlocks.swift`). A compressed block's bytes are decoded from the input when they're all there, or collected
/// first. Stored blocks are copied as they come. Matches may reach into earlier blocks: 262,139 bytes back in LZFSE,
/// 65,535 in LZVN and LZ4, so the history kept is 256 KiB or 64 KiB.
///
/// Streams end at their end block (`bvx$`, `bv4$`), as Compression's decoder ends: what follows is left unconsumed.
///
/// Limits apart from whole-buffer decoding (``LZFSEDecoder``, ``LZ4Decoder``), so a header can't make a stream hold more
/// than it decodes: an LZ4 or LZVN block of more than 256 KiB compressed or 24 MiB decoded is refused
/// (``BytesError/limitExceeded``; Compression writes 64 KiB LZ4 blocks and LZVN blocks for inputs under 4 KiB); an LZFSE
/// block can't be larger than its counts allow (``BytesError/invalidValue``), at most 118 KB compressed and 23.6 MB
/// decoded.
@safe
struct AppleFrameStream: ~Copyable {
    enum Family {
        /// `bvx` blocks, `.lzfse`.
        case lzfse
        /// `bv4` blocks, Compression's `COMPRESSION_LZ4`.
        case lz4
    }

    /// The largest LZ4 or LZVN block streaming takes, compressed and decoded.
    static var maximumEncodedBlock: Int { 256 << 10 }
    static var maximumDecodedBlock: Int { 24 << 20 }
    /// The largest LZFSE block (`bvx1`, the larger header) a stream can hold: its header, then 40,000 literals of at most
    /// 10 bits each, and 10,000 matches of at most 54 bits (an L, M, and D symbol's state and extra bits), each payload
    /// with up to 8 bytes of flushing.
    static var maximumLZFSEBlock: Int { 772 &+ 50_008 &+ 67_508 }

    /// How far back matches reach.
    static func historySize(_ family: Family) -> Int {
        switch family {
        case .lzfse: 256 << 10
        case .lz4: 64 << 10
        }
    }

    private enum Stage {
        case block
        case stored(Int)
        case finished
    }

    let family: Family
    private var stage = Stage.block
    private var carry = InputCarry()
    private var window = BlockWindow()
    private var history = HistoryBuffer()
    /// The last call into ``history`` asked for room.
    private var historyFull = false
    /// The last call left its next block for an emptier buffer (``BlockPlacement/later``): this one places it.
    private var deferred = false
    /// LZFSE's tables and literal buffer (LZFSE streams only).
    private let workspace: LZFSEWorkspace?

    init(family: Family) {
        self.family = family
        workspace = family == .lzfse ? LZFSEWorkspace() : nil
    }

    /// Starts a new stream, keeping the memory.
    mutating func reset() {
        stage = .block
        carry.reset()
        window.reset()
        history.reset()
        historyFull = false
        deferred = false
    }

    /// Whether the stream ended and everything was delivered.
    var isFinished: Bool {
        guard case .finished = stage else { return false }
        return window.pending == 0 && history.pending == 0
    }

    /// Decodes as much of `input` as it can into `buffer`, after its first `historyCount` bytes: the latest output (at
    /// least the last ``historySize(_:)`` bytes, or all of it if less), then what this stream wrote there before.
    ///
    /// - Returns: What was consumed and produced (after `historyCount`): ``TransformStatus/needsOutput`` when the buffer
    ///   is full or the next block waits for an empty one; ``TransformStatus/finished`` at the end block.
    /// - Throws: ``BytesError/invalidValue`` for an unknown block or a corrupt one; ``BytesError/limitExceeded`` for an
    ///   LZ4 or LZVN block over the limits.
    mutating func decompress(_ input: RawSpan, into buffer: inout MutableRawSpan, historyCount: Int) throws(BytesError) -> TransformProgress {
        try input.withUnsafeBytes { inputBuffer throws(BytesError) -> TransformProgress in
            try buffer.withUnsafeMutableBytes { outputBuffer throws(BytesError) -> TransformProgress in
                // Unsafe: the buffers' addresses (a placeholder for an empty input, never read: its count is 0). Safe:
                // valid for the call.
                try unsafe decode(
                    inputBuffer.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!, count: inputBuffer.count,
                    buffer: outputBuffer.baseAddress ?? UnsafeMutableRawPointer(bitPattern: 1)!, capacity: outputBuffer.count,
                    end: historyCount
                )
            }
        }
    }

    /// Decodes as much of `input` as it can, appending to `output`, through a history buffer of its own.
    ///
    /// - Returns: What was consumed and produced; ``TransformStatus/finished`` once the end block's output is delivered.
    mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        var consumed = 0
        var produced = history.deliver(into: &output)
        while true {
            if history.pending > 0 { return TransformProgress(consumed: consumed, produced: produced, status: .needsOutput) }
            if case .finished = stage { return TransformProgress(consumed: consumed, produced: produced, status: .finished) }
            // Unsafe: a span over the history buffer, which this stream owns and doesn't resize during the call.
            let (memory, historyCount) = unsafe history.prepare(historySize: Self.historySize(family), full: historyFull)
            var span = unsafe MutableRawSpan(_unsafeBytes: memory)
            let step = try decompress(input.extracting(droppingFirst: consumed), into: &span, historyCount: historyCount)
            consumed &+= step.consumed
            history.decoded(step.produced)
            historyFull = step.status == .needsOutput
            produced &+= history.deliver(into: &output)
            if step.status == .needsInput, history.pending == 0 {
                return TransformProgress(consumed: consumed, produced: produced, status: .needsInput)
            }
        }
    }

    /// The block loop over raw buffers.
    @unsafe
    private mutating func decode(
        _ input: UnsafeRawPointer, count: Int, buffer: UnsafeMutableRawPointer, capacity: Int, end start: Int
    ) throws(BytesError) -> TransformProgress {
        // Unsafe: header loads, copies, and pointers into the buffers. Safe: units come from `carry`, whole, with their
        // readable end; stored bytes are copied within what the input holds and the buffer's room; blocks are decoded
        // where their stated size fits (the buffer's room, or a window made for it).
        var position = 0
        var end = start
        // (A nested function making the progress would capture `position` and `end`, boxing them.)
        let historySize = Self.historySize(family)
        while true {
            if window.pending > 0 {
                end &+= unsafe window.deliver(to: buffer + end, room: capacity &- end)
                if window.pending > 0 { return TransformProgress(consumed: position, produced: end &- start, status: .needsOutput) }
            }
            switch stage {
            case .finished:
                return TransformProgress(consumed: position, produced: end &- start, status: .finished)
            case let .stored(remaining):
                let copied = min(remaining, min(capacity &- end, count &- position))
                unsafe LZCopy.exact(buffer + end, input + position, copied)
                position &+= copied
                end &+= copied
                if copied == remaining {
                    stage = .block
                    continue
                }
                stage = .stored(remaining &- copied)
                return TransformProgress(consumed: position, produced: end &- start, status: end == capacity ? .needsOutput : .needsInput)
            case .block:
                break
            }
            guard let (head, _) = unsafe carry.unit(4, input: input, count: count, position: &position) else {
                return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
            }
            let magic = UInt32(littleEndian: unsafe head.loadUnaligned(as: UInt32.self))
            let kind = try Self.kind(magic, family)
            switch kind {
            case .end:
                carry.consume(4, position: &position)
                stage = .finished
                return TransformProgress(consumed: position, produced: end &- start, status: .finished)
            case .stored:
                guard let (unit, _) = unsafe carry.unit(8, input: input, count: count, position: &position) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                }
                let size = Int(UInt32(littleEndian: unsafe unit.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
                carry.consume(8, position: &position)
                stage = .stored(size)
            case .lz4, .lzvn:
                guard let (unit, _) = unsafe carry.unit(12, input: input, count: count, position: &position) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                }
                let decoded = Int(UInt32(littleEndian: unsafe unit.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
                let encoded = Int(UInt32(littleEndian: unsafe unit.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
                guard encoded <= Self.maximumEncodedBlock, decoded <= Self.maximumDecodedBlock else { throw .limitExceeded }
                let size = 12 &+ encoded
                guard let (block, limit) = unsafe carry.unit(size, input: input, count: count, position: &position) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                }
                let placement = BlockPlacement.choose(size: decoded, end: end, capacity: capacity, historySize: historySize, deferred: deferred)
                deferred = placement == .later
                if case .later = placement { return TransformProgress(consumed: position, produced: end &- start, status: .needsOutput) }
                let target = unsafe self.target(placement, decoded, buffer: buffer, end: end, capacity: capacity, historySize: historySize)
                let inputEnd = unsafe block + size
                let outputEnd = unsafe target.output + decoded
                do throws(BytesError) {
                    if kind == .lz4 {
                        let reached = try unsafe LZ4Decoder.decodeBlock(
                            block + 12, inputEnd: inputEnd, inputLimit: limit,
                            base: target.base, output: target.output, outputEnd: outputEnd, outputLimit: target.limit
                        )
                        guard unsafe reached == outputEnd else { throw BytesError.invalidValue }
                    } else {
                        let (reachedInput, reachedOutput) = try unsafe LZVNDecoder.decode(
                            block + 12, inputEnd: inputEnd, inputLimit: limit,
                            base: target.base, output: target.output, outputEnd: outputEnd, outputLimit: target.limit
                        )
                        guard unsafe reachedInput == inputEnd && reachedOutput == outputEnd else { throw BytesError.invalidValue }
                    }
                } catch {
                    throw .invalidValue // The block disagrees with its header.
                }
                carry.consume(size, position: &position)
                if case .direct = placement { end &+= decoded } else { window.decoded(decoded) }
            case .lzfseV1, .lzfseV2:
                let headerSize = kind == .lzfseV2 ? 32 : 772
                guard let (head, _) = unsafe carry.unit(headerSize, input: input, count: count, position: &position) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                }
                let size = try unsafe Self.lzfseBlockSize(head, isV2: kind == .lzfseV2)
                guard let (block, _) = unsafe carry.unit(size, input: input, count: count, position: &position) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                }
                // Borrowed with `switch` (`workspace!.base` would consume the optional). LZFSE streams have one.
                let workspace: UnsafeMutableRawPointer
                switch self.workspace {
                case let .some(memory): unsafe workspace = memory.base
                case .none: preconditionFailure("An LZFSE stream has a workspace")
                }
                let header = try unsafe LZFSEBlockHeader(
                    block, available: size, isV2: kind == .lzfseV2, frequencies: workspace + LZFSEWorkspace.frequencies
                )
                let placement = BlockPlacement.choose(
                    size: header.decodedSize, end: end, capacity: capacity, historySize: historySize, deferred: deferred
                )
                deferred = placement == .later
                if case .later = placement { return TransformProgress(consumed: position, produced: end &- start, status: .needsOutput) }
                let target = unsafe self.target(placement, header.decodedSize, buffer: buffer, end: end, capacity: capacity, historySize: historySize)
                try unsafe LZFSEDecoder.decodeBlock(
                    header, at: block, base: target.base, output: target.output, outputLimit: target.limit, workspace: workspace
                )
                carry.consume(size, position: &position)
                if case .direct = placement { end &+= header.decodedSize } else { window.decoded(header.decodedSize) }
            }
        }
    }

    /// Where a block of `size` decoded bytes goes: the caller's buffer at `end`, or the window after the history there.
    @unsafe
    private mutating func target(
        _ placement: BlockPlacement, _ size: Int, buffer: UnsafeMutableRawPointer, end: Int, capacity: Int, historySize: Int
    ) -> (base: UnsafeMutableRawPointer, output: UnsafeMutableRawPointer, limit: UnsafeMutableRawPointer) {
        // Unsafe: pointers into the caller's buffer and the window. Safe: `end <= capacity`; the window is made for
        // the history and `size`.
        if case .direct = placement { return unsafe (buffer, buffer + end, buffer + capacity) }
        let kept = min(historySize, end)
        let window = unsafe window.begin(history: buffer + (end &- kept), historyCount: kept, blockSize: size)
        return unsafe (window.base, window.block, window.limit)
    }

    private enum Kind: Equatable {
        case end, stored, lz4, lzvn, lzfseV1, lzfseV2
    }

    /// The block a magic starts, in `family`'s streams.
    private static func kind(_ magic: UInt32, _ family: Family) throws(BytesError) -> Kind {
        switch family {
        case .lzfse:
            switch magic {
            case LZFSEDecoder.Magic.end: .end
            case LZFSEDecoder.Magic.stored: .stored
            case LZFSEDecoder.Magic.lzvn: .lzvn
            case LZFSEDecoder.Magic.lzfseV1: .lzfseV1
            case LZFSEDecoder.Magic.lzfseV2: .lzfseV2
            default: throw .invalidValue
            }
        case .lz4:
            switch magic {
            case LZ4Decoder.Magic.end: .end
            case LZ4Decoder.Magic.stored: .stored
            case LZ4Decoder.Magic.compressed: .lz4
            default: throw .invalidValue
            }
        }
    }

    /// An LZFSE block's whole size (header and payloads), from its fixed header fields (the first 32 bytes of a `bvx2`
    /// block, or 772 of a `bvx1`).
    ///
    /// - Throws: ``BytesError/invalidValue`` for a `bvx2` header shorter than its fixed part, or a block larger than its
    ///   counts can fill (``maximumLZFSEBlock``).
    @unsafe
    private static func lzfseBlockSize(_ head: UnsafeRawPointer, isV2: Bool) throws(BytesError) -> Int {
        // Unsafe: loads within the header's fixed part, which the caller has.
        let size: Int
        if isV2 {
            let v0 = UInt64(littleEndian: unsafe head.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            let v1 = UInt64(littleEndian: unsafe head.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
            let v2 = UInt64(littleEndian: unsafe head.loadUnaligned(fromByteOffset: 24, as: UInt64.self))
            let headerSize = Int(truncatingIfNeeded: v2 & 0xFFFF_FFFF)
            guard headerSize >= 32, headerSize <= 772 else { throw .invalidValue }
            size = headerSize &+ Int(truncatingIfNeeded: (v0 &>> 20) & 0xF_FFFF) &+ Int(truncatingIfNeeded: (v1 &>> 40) & 0xF_FFFF)
        } else {
            let literals = Int(UInt32(littleEndian: unsafe head.loadUnaligned(fromByteOffset: 20, as: UInt32.self)))
            let lmd = Int(UInt32(littleEndian: unsafe head.loadUnaligned(fromByteOffset: 24, as: UInt32.self)))
            guard literals <= Self.maximumLZFSEBlock, lmd <= Self.maximumLZFSEBlock else { throw .invalidValue }
            size = 772 &+ literals &+ lmd
        }
        guard size <= Self.maximumLZFSEBlock else { throw .invalidValue }
        return size
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension AppleFrameStream: @unchecked Sendable {}
