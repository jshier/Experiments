internal import Bytes

/// A decoder for the LZ4 frame format (lz4's `doc/lz4_Frame_format.md`): the `lz4` tool's `.lz4` files, one frame or
/// several, skippable frames among them, and the legacy frame (`lz4 -l`, Linux kernels).
///
/// ```swift
/// var decoder = LZ4FrameDecoder()
/// let progress = try decoder.decompress(input, into: &output)   // a piece at a time
/// ```
///
/// A frame is its magic (`04 22 4D 18`), a descriptor (flags, the largest block: 64 KiB, 256 KiB, 1 MiB, or 4 MiB, the
/// content size if stated, and a checksum byte), blocks (a 4-byte size, its top bit set for stored bytes, then the
/// block, and its XXH32 if the frame says so), a zero size ending them, and the content's XXH32 if the frame says so.
/// Blocks are independent, or reach back 64 KiB into the frame's earlier ones (`-BD`; never into an earlier frame, as
/// libLZ4 reads them). Skippable frames (`5x 2A 4D 18` and a size)
/// are skipped. The legacy frame (`02 21 4C 18`) is independent blocks of up to 8 MiB, each a 4-byte compressed size
/// and a raw block, until the input ends or a size too large for one is the next frame's magic.
///
/// Blocks decode straight into the caller's buffer when one fits, or into a window and out (`FramedBlocks.swift`);
/// partial blocks are collected, so every call consumes all its input. Every checksum is checked: the descriptor's
/// byte, blocks', and the content's, and the content size. Frames with a dictionary ID are refused
/// (``BytesError/unsupported``: the dictionary isn't known here).
@safe
struct LZ4FrameDecoder: ~Copyable {
    /// The most unconsumed input a call needs to make progress: 1, since partial units are collected.
    static var maximumUnitByteCount: Int { 1 }
    /// How far back a dependent block's matches reach.
    static var historySize: Int { 64 << 10 }
    /// The largest block a frame's descriptor allows: 4 MiB. (The input a call ideally has, so blocks decode in place.)
    static var maximumBlockSize: Int { 4 << 20 }

    static var magic: UInt32 { 0x184D_2204 }
    static var legacyMagic: UInt32 { 0x184C_2102 }
    /// Skippable frames' magics, less their low 4 bits (shared with Zstandard).
    static var skippableMagic: UInt32 { 0x184D_2A50 }
    /// A legacy block's decoded size, at most.
    static var legacyBlockSize: Int { 8 << 20 }
    /// A legacy block's compressed size, at most (`LZ4_COMPRESSBOUND(8 MiB)`): a larger size is the next frame's magic.
    static var legacyBlockBound: Int { (8 << 20) &+ (8 << 20) / 255 &+ 16 }

    private enum Stage {
        /// Between frames: a magic next.
        case frameStart
        /// A block's size next (or the end mark).
        case blockHeader
        /// Stored bytes still to copy.
        case stored(Int)
        /// A stored block's checksum next.
        case storedChecksum
        /// The content's checksum next.
        case contentChecksum
        /// A skippable frame's bytes still to skip.
        case skippable(Int)
        /// A legacy frame's block size next (or another frame's magic, or the input's end).
        case legacyBlock
    }

    private var stage = Stage.frameStart
    /// The current frame's descriptor.
    private var independent = true
    private var blockChecksums = false
    private var contentChecksums = false
    private var contentSize: Int?
    private var blockMaximum = 64 << 10
    /// Bytes decoded in the current frame, for its content size.
    private var decodedInFrame = 0
    private var contentHash = XXHash32()
    private var blockHash = XXHash32()
    /// Frames read whole (and a legacy frame once started): the stream may end between them.
    private var frames = 0
    private var carry = InputCarry()
    private var window = BlockWindow()
    /// The block waiting in the window goes into the content checksum as it's delivered.
    private var windowHashed = false
    private var history = HistoryBuffer()
    private var historyFull = false
    /// The last call left its next block for an emptier buffer (``BlockPlacement/later``): this one places it.
    private var deferred = false
    /// Contents are hashed by the caller (``LZ4FrameStream``): their checksums are read, not compared, and a call returns at
    /// every frame's end.
    private let leavesContentChecksums: Bool

    /// Creates a decoder. Its memory is made as streams need it, and kept.
    init(leavingContentChecksums: Bool = false) {
        leavesContentChecksums = leavingContentChecksums
    }

    /// Leaving content checksums: whether the frame that the last call decoded in has one, so its bytes are to be hashed.
    var hashesContent: Bool { contentChecksums }
    /// Leaving content checksums: whether the last call returned at a frame's end, and the checksum read there, if the frame
    /// has one.
    private(set) var endedFrame = false
    private(set) var contentChecksum: UInt32?

    /// Starts a new stream, keeping the memory.
    mutating func reset() {
        stage = .frameStart
        frames = 0
        deferred = false
        carry.reset()
        window.reset()
        history.reset()
        historyFull = false
    }

    /// Frees the memory a stream made (the carry, the window, the history buffer).
    mutating func releaseMemory() {
        reset()
        carry.free()
        window.free()
        history.free()
    }

    /// Whether a frame ended with everything delivered and nothing of another begun: the stream may end here.
    var isFinished: Bool {
        guard frames > 0, carry.isEmpty, window.pending == 0, history.pending == 0 else { return false }
        switch stage {
        case .frameStart, .legacyBlock: return true
        default: return false
        }
    }

    /// Decodes as much of `input` as it can into `buffer`, after its first `historyCount` bytes: the latest output (at
    /// least its last 64 KiB, or all of it if less), then what this stream wrote there before.
    ///
    /// - Returns: What was consumed (all of `input`, unless the buffer filled first) and produced (after
    ///   `historyCount`): ``TransformStatus/needsOutput`` when the buffer is full or the next block waits for an empty
    ///   one; ``TransformStatus/finished`` when all the input is consumed at a frame's end (more input may be another
    ///   frame).
    /// - Throws: ``BytesError/invalidValue`` for an unknown magic, a block larger than its frame allows, or a corrupt
    ///   block; ``BytesError/checksumMismatch`` for a checksum that fails; ``BytesError/mismatch`` for content other
    ///   than its stated size; ``BytesError/unsupported`` for a frame version, reserved bit, or block size the format
    ///   doesn't define, or a dictionary ID.
    mutating func decompress(_ input: RawSpan, into buffer: inout MutableRawSpan, historyCount: Int) throws(BytesError) -> TransformProgress {
        try input.withUnsafeBytes { inputBuffer throws(BytesError) -> TransformProgress in
            try buffer.withUnsafeMutableBytes { outputBuffer throws(BytesError) -> TransformProgress in
                // Unsafe: the buffers' addresses (placeholders for empty ones, never read: their counts are 0). Safe:
                // valid for the call.
                try unsafe decode(
                    inputBuffer.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!, count: inputBuffer.count,
                    buffer: outputBuffer.baseAddress ?? UnsafeMutableRawPointer(bitPattern: 1)!, capacity: outputBuffer.count,
                    end: historyCount, whole: false
                )
            }
        }
    }

    /// Decodes as much of `input` as it can, appending to `output`, through a history buffer of its own.
    ///
    /// - Returns: As ``decompress(_:into:historyCount:)``.
    mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        var consumed = 0
        var produced = history.deliver(into: &output)
        while true {
            if history.pending > 0 { return TransformProgress(consumed: consumed, produced: produced, status: .needsOutput) }
            // Unsafe: a span over the history buffer, which this decoder owns and doesn't resize during the call.
            let (memory, historyCount) = unsafe history.prepare(historySize: Self.historySize, full: historyFull)
            var span = unsafe MutableRawSpan(_unsafeBytes: memory)
            let step = try decompress(input.extracting(droppingFirst: consumed), into: &span, historyCount: historyCount)
            consumed &+= step.consumed
            history.decoded(step.produced)
            historyFull = step.status == .needsOutput
            produced &+= history.deliver(into: &output)
            if step.status != .needsOutput, history.pending == 0 {
                return TransformProgress(consumed: consumed, produced: produced, status: step.status)
            }
        }
    }

    /// Decodes a whole stream (every frame in `input`) straight into `output`'s free capacity: no window.
    ///
    /// - Returns: The input consumed: all of it.
    /// - Throws: As ``decompress(_:into:historyCount:)``; ``BytesError/insufficientCapacity`` if `output` has too
    ///   little room; ``BytesError/insufficientData`` if the input ends inside a frame (or holds none).
    mutating func decompressAll(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> Int {
        reset()
        return try unsafe LZBuffers.with(input, &output) { input, count, output, capacity throws(BytesError) -> (Int, Int) in
            let progress = try unsafe decode(input, count: count, buffer: output, capacity: capacity, end: 0, whole: true)
            switch progress.status {
            case .finished: return (progress.consumed, progress.produced)
            case .needsOutput: throw .insufficientCapacity
            case .needsInput: throw .insufficientData
            }
        }
    }

    /// The size the frame at `input`'s start states (its descriptor's content size), if it does: an estimate for
    /// reserving, not a check.
    static func statedSize(_ input: RawSpan) -> Int? {
        guard input.byteCount >= 14, UInt32(littleEndian: input.load(fromByteOffset: 0, as: UInt32.self)) == magic else { return nil }
        let flags = input.byte(at: 4)
        guard flags & 0x08 != 0 else { return nil }
        let size = UInt64(littleEndian: input.load(fromByteOffset: 6, as: UInt64.self))
        return size > UInt64(Int.max) ? Int.max : Int(size)
    }

    /// The frame loop over raw buffers. `whole`: the input is all there, and the output has room for everything (no
    /// window; a block that overflows it throws ``BytesError/insufficientCapacity``).
    @unsafe
    private mutating func decode(
        _ input: UnsafeRawPointer, count: Int, buffer: UnsafeMutableRawPointer, capacity: Int, end start: Int, whole: Bool
    ) throws(BytesError) -> TransformProgress {
        // Unsafe: header loads, copies, and pointers into the buffers. Safe: units come from `carry`, whole, with their
        // readable end; stored bytes are copied within what the input holds and the buffer's room; blocks are decoded
        // within the room given to them (the buffer's, or a window made for the block's largest size).
        var position = 0
        var end = start
        endedFrame = false
        contentChecksum = nil
        while true {
            if window.pending > 0 {
                // Hashed as it's copied out (once through the block, not twice), before anything after it.
                end &+= windowHashed
                    ? unsafe window.deliver(to: buffer + end, room: capacity &- end, hashing: &contentHash)
                    : unsafe window.deliver(to: buffer + end, room: capacity &- end)
                if window.pending > 0 { return TransformProgress(consumed: position, produced: end &- start, status: .needsOutput) }
            }
            switch stage {
            case .frameStart:
                if position == count, carry.isEmpty {
                    // Between frames with nothing more: the stream's end, if a frame came.
                    return TransformProgress(consumed: position, produced: end &- start, status: frames > 0 ? .finished : .needsInput)
                }
                guard let (head, _) = unsafe carry.unit(4, input: input, count: count, position: &position) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                }
                let magic = UInt32(littleEndian: unsafe head.loadUnaligned(as: UInt32.self))
                if magic == Self.magic {
                    guard try unsafe readDescriptor(input: input, count: count, position: &position) else {
                        return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                    }
                    stage = .blockHeader
                } else if magic == Self.legacyMagic {
                    carry.consume(position: &position)
                    // A legacy frame states no size and has no checksum, whatever the frame before it had.
                    contentSize = nil
                    contentChecksums = false
                    decodedInFrame = 0
                    frames &+= 1
                    stage = .legacyBlock
                } else if magic & 0xFFFF_FFF0 == Self.skippableMagic {
                    guard let (unit, _) = unsafe carry.unit(8, input: input, count: count, position: &position) else {
                        return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                    }
                    let size = Int(UInt32(littleEndian: unsafe unit.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
                    carry.consume(position: &position)
                    stage = .skippable(size)
                } else {
                    throw .invalidValue
                }
            case let .skippable(remaining):
                let skipped = min(remaining, count &- position)
                position &+= skipped
                if skipped < remaining {
                    stage = .skippable(remaining &- skipped)
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                }
                frames &+= 1
                stage = .frameStart
            case .blockHeader:
                guard let (head, _) = unsafe carry.unit(4, input: input, count: count, position: &position) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                }
                let value = UInt32(littleEndian: unsafe head.loadUnaligned(as: UInt32.self))
                if value == 0 {
                    carry.consume(position: &position)
                    if contentChecksums {
                        stage = .contentChecksum
                    } else {
                        try endFrame()
                        if endedFrame { return TransformProgress(consumed: position, produced: end &- start, status: .finished) }
                    }
                    continue
                }
                let size = Int(value & 0x7FFF_FFFF)
                guard size <= blockMaximum else { throw .invalidValue }
                if value & 0x8000_0000 != 0 {
                    carry.consume(position: &position)
                    if blockChecksums { blockHash = XXHash32() }
                    stage = .stored(size)
                    continue
                }
                let unitSize = 4 &+ size &+ (blockChecksums ? 4 : 0)
                guard let (block, limit) = unsafe carry.unit(unitSize, input: input, count: count, position: &position) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                }
                if blockChecksums {
                    // Unsafe: the block's bytes and its checksum, within the unit.
                    let stored = UInt32(littleEndian: unsafe block.loadUnaligned(fromByteOffset: 4 &+ size, as: UInt32.self))
                    let span = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: block + 4, count: size))
                    guard XXHash32.hash(span) == stored else { throw .checksumMismatch }
                }
                let bound = if let contentSize { min(blockMaximum, max(0, contentSize &- decodedInFrame)) } else { blockMaximum }
                guard try unsafe decodeBlock(
                    block + 4, size: size, limit: limit, bound: bound, isIndependent: independent,
                    buffer: buffer, end: &end, capacity: capacity, whole: whole
                ) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsOutput)
                }
                carry.consume(position: &position)
            case let .stored(remaining):
                let copied = min(remaining, min(capacity &- end, count &- position))
                unsafe LZCopy.exact(buffer + end, input + position, copied)
                if contentChecksums, !leavesContentChecksums { unsafe contentHash.update(input + position, count: copied) }
                if blockChecksums { unsafe blockHash.update(input + position, count: copied) }
                position &+= copied
                end &+= copied
                decodedInFrame &+= copied
                if copied < remaining {
                    stage = .stored(remaining &- copied)
                    return TransformProgress(consumed: position, produced: end &- start, status: end == capacity ? .needsOutput : .needsInput)
                }
                try checkContentSize()
                stage = blockChecksums ? .storedChecksum : .blockHeader
            case .storedChecksum:
                guard let (unit, _) = unsafe carry.unit(4, input: input, count: count, position: &position) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                }
                guard UInt32(littleEndian: unsafe unit.loadUnaligned(as: UInt32.self)) == blockHash.digest else { throw .checksumMismatch }
                carry.consume(position: &position)
                stage = .blockHeader
            case .contentChecksum:
                guard let (unit, _) = unsafe carry.unit(4, input: input, count: count, position: &position) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                }
                // The size first, as lz4 has it, and as a caller that compares the checksum itself needs it: then both name the same error.
                try checkWholeContentSize()
                let stored = UInt32(littleEndian: unsafe unit.loadUnaligned(as: UInt32.self))
                if leavesContentChecksums {
                    contentChecksum = stored
                } else {
                    guard stored == contentHash.digest else { throw .checksumMismatch }
                }
                carry.consume(position: &position)
                try endFrame()
                if endedFrame { return TransformProgress(consumed: position, produced: end &- start, status: .finished) }
            case .legacyBlock:
                if position == count, carry.isEmpty {
                    // Any block's end may be the frame's.
                    return TransformProgress(consumed: position, produced: end &- start, status: .finished)
                }
                guard let (head, _) = unsafe carry.unit(4, input: input, count: count, position: &position) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                }
                let size = Int(UInt32(littleEndian: unsafe head.loadUnaligned(as: UInt32.self)))
                if size > Self.legacyBlockBound {
                    // Too large for a block: the next frame's magic, read again there (from the input or the carry).
                    stage = .frameStart
                    if leavesContentChecksums {
                        endedFrame = true
                        return TransformProgress(consumed: position, produced: end &- start, status: .finished)
                    }
                    continue
                }
                guard size > 0 else { throw .invalidValue }
                guard let (block, limit) = unsafe carry.unit(4 &+ size, input: input, count: count, position: &position) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsInput)
                }
                guard try unsafe decodeBlock(
                    block + 4, size: size, limit: limit, bound: Self.legacyBlockSize, isIndependent: true,
                    buffer: buffer, end: &end, capacity: capacity, whole: whole
                ) else {
                    return TransformProgress(consumed: position, produced: end &- start, status: .needsOutput)
                }
                carry.consume(position: &position)
            }
        }
    }

    /// Reads a frame's descriptor (the magic at the unit's start was read): sets the frame's properties.
    ///
    /// - Returns: `false` if the input ran out first.
    @unsafe
    private mutating func readDescriptor(input: UnsafeRawPointer, count: Int, position: inout Int) throws(BytesError) -> Bool {
        // Unsafe: loads within the units asked for.
        guard let (head, _) = unsafe carry.unit(6, input: input, count: count, position: &position) else { return false }
        let size = LZ4FrameDescriptor.size(flags: unsafe head.load(fromByteOffset: 4, as: UInt8.self))
        guard let (unit, _) = unsafe carry.unit(size, input: input, count: count, position: &position) else { return false }
        // The checksum byte first, then the version, the reserved bits, and the block size (the parallel source's walk
        // reads headers through the same parser); a dictionary isn't known here.
        let descriptor = try unsafe LZ4FrameDescriptor(parsing: RawSpan(_unsafeStart: unit, byteCount: size))
        guard !descriptor.hasDictionary else { throw .unsupported }
        independent = descriptor.independentBlocks
        blockChecksums = descriptor.blockChecksums
        contentChecksums = descriptor.contentChecksum
        blockMaximum = descriptor.blockMaximum
        contentSize = descriptor.contentSize
        decodedInFrame = 0
        if contentChecksums { contentHash = XXHash32() }
        carry.consume(position: &position)
        return true
    }

    /// Decodes a compressed block of `size` bytes, at most `bound` decoded, into the buffer at `end` (moved past it) or
    /// the window.
    ///
    /// - Returns: `false` if the block waits for an empty buffer (nothing was done).
    @unsafe
    private mutating func decodeBlock(
        _ data: UnsafeRawPointer, size: Int, limit: UnsafeRawPointer, bound: Int, isIndependent: Bool,
        buffer: UnsafeMutableRawPointer, end: inout Int, capacity: Int, whole: Bool
    ) throws(BytesError) -> Bool {
        // Unsafe: pointers into the caller's buffer and the window, and the block decoder over them. Safe: each output
        // range is within its memory (`end <= capacity`; the window is made for the history and `bound`), and the
        // decoder stops at `outputEnd` and reads below `limit`.
        let placement: BlockPlacement = whole
            ? .direct
            : .choose(size: bound, end: end, capacity: capacity, historySize: Self.historySize, deferred: deferred)
        deferred = placement == .later
        // What a dependent block may reach: the frame's output before it in the buffer (at its end, all delivered: the
        // window is empty here). A frame starts with no history, as libLZ4's do: not the previous frame's output.
        let frameHistory = min(end, decodedInFrame)
        let base: UnsafeMutableRawPointer
        let target: UnsafeMutableRawPointer
        let outputLimit: UnsafeMutableRawPointer
        switch placement {
        case .later:
            return false
        case .direct:
            unsafe target = buffer + end
            unsafe base = isIndependent ? target : target - frameHistory
            unsafe outputLimit = buffer + capacity
        case .window:
            let kept = isIndependent ? 0 : min(Self.historySize, frameHistory)
            let window = unsafe window.begin(history: buffer + (end &- kept), historyCount: kept, blockSize: bound)
            unsafe target = window.block
            unsafe base = isIndependent ? target : window.base
            unsafe outputLimit = window.limit
        }
        let room = unsafe min(bound, outputLimit - target)
        let produced: Int
        do throws(BytesError) {
            let reached = try unsafe LZ4Decoder.decodeBlock(
                data, inputEnd: data + size, inputLimit: limit,
                base: base, output: target, outputEnd: target + room, outputLimit: outputLimit
            )
            produced = unsafe reached - target
        } catch .insufficientCapacity {
            if room < bound { throw .insufficientCapacity } // Whole: the caller's output is too small.
            // Past the content's stated size, or past the frame's largest block.
            if bound < blockMaximum, contentSize != nil { throw .mismatch }
            throw .invalidValue
        } catch {
            throw .invalidValue
        }
        decodedInFrame &+= produced
        try checkContentSize()
        if case .direct = placement {
            if contentChecksums, !leavesContentChecksums { unsafe contentHash.update(target, count: produced) }
            end &+= produced
        } else {
            window.decoded(produced)
            windowHashed = contentChecksums && !leavesContentChecksums
        }
        return true
    }

    /// The frame's content can't pass its stated size.
    private func checkContentSize() throws(BytesError) {
        if let contentSize, decodedInFrame > contentSize { throw .mismatch }
    }

    /// A frame's end: its content is its stated size.
    private func checkWholeContentSize() throws(BytesError) {
        if let contentSize, decodedInFrame != contentSize { throw .mismatch }
    }

    private mutating func endFrame() throws(BytesError) {
        try checkWholeContentSize()
        frames &+= 1
        stage = .frameStart
        endedFrame = leavesContentChecksums
    }
}

extension LZ4FrameDecoder: ByteTransform, ResettableByteTransform {
    typealias Failure = BytesError

    /// Decodes as ``decompress(_:into:)`` does: at `.finish`, input that ends inside a frame (or holds none) throws
    /// ``BytesError/insufficientData``; before it, a frame's end reads as ``TransformStatus/needsInput``.
    mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        var progress = try decompress(input, into: &output)
        if flush == .finish {
            if progress.status == .needsInput { throw .insufficientData }
        } else if progress.status == .finished {
            progress.status = .needsInput
        }
        return progress
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension LZ4FrameDecoder: @unchecked Sendable {}
