public import Bytes

// PKZIP 1's compression methods, which ZIP archives of 1989 to 1993 use: Shrink (method 1, LZW), Reduce (2–5, LZ77 and
// follower sets), and Implode (6, LZ77 and Huffman codes). All are read least significant bit first, and none marks its
// end: the entry's stated size does.
//
// Written from PKWARE's APPNOTE.TXT (5.1–5.3) and Hans Wennborg's article (https://www.hanshq.net/zip2.html) with its
// hwzip 2.4, which is in the public domain (Unlicense). Each method's file says what its format is.

/// How a ZIP entry of methods 1 through 6 is compressed.
public enum PKZIPCoding: Hashable, Sendable {
    /// Method 1: LZW with codes of 9 to 13 bits, whose table is cleared in part when it's full.
    case shrink
    /// Methods 2 through 5: LZ77, its bytes then coded by the byte before. `level` is 1 through 4 (the method less 1): the
    /// higher, the farther matches reach (256 bytes to 4 KiB, doubling) and the shorter their first length byte.
    case reduce(level: Int)
    /// Method 6: LZ77 over 4 KiB, or 8 KiB (`has8KWindow`, general-purpose flag bit 1), with Huffman codes for the matches,
    /// and one for the literals if `hasLiteralTree` (bit 2).
    ///
    /// The shortest match is 3 bytes with a literal code, else 2; but `hasPKZIP101Lengths`, 3 with an 8 KiB window, else 2, as PKZIP
    /// 1.01 and 1.02 had it. Nothing in an archive says so, and a short stream can decode whole either way: only the entry's
    /// checksum tells (NativeZip tries both). It matters only where the first two differ.
    case implode(has8KWindow: Bool, hasLiteralTree: Bool, hasPKZIP101Lengths: Bool = false)

    /// The coding of a ZIP entry; `nil` for a method that isn't one of these.
    ///
    /// - Parameters:
    ///   - method: The entry's compression method.
    ///   - flags: Its general-purpose bit flags.
    public init?(zipMethod method: UInt16, flags: UInt16) {
        switch method {
        case 1: self = .shrink
        case 2...5: self = .reduce(level: Int(method) - 1)
        case 6: self = .implode(has8KWindow: flags & 2 != 0, hasLiteralTree: flags & 4 != 0)
        default: return nil
        }
    }

    /// The most output matches reach back; 0 for Shrink, whose strings are in its table.
    var historySize: Int {
        switch self {
        case .shrink: 0
        case let .reduce(level): 256 &<< level
        case let .implode(has8KWindow, _, _): has8KWindow ? 8192 : 4096
        }
    }

    /// The most one symbol decodes to.
    var longestSymbol: Int {
        switch self {
        case .shrink: PKZIPDecoder.longestString
        case let .reduce(level): (1 &<< (8 &- level)) &- 1 &+ 255 &+ 3
        case .implode: 3 + 63 + 255
        }
    }
}

/// The decoder of PKZIP 1's methods (Shrink, Reduce, and Implode), for one entry's compressed data at a time.
///
/// Start each entry with ``reset(_:decodedSize:)``, then push its compressed bytes through ``transform(_:into:flush:)``. The
/// stream ends at the stated size, which is exact: a match or string that goes on past it throws ``BytesError/mismatch``.
///
/// **Hostile input.** A code no encoder makes throws ``BytesError/invalidValue``: a Shrink code that isn't in the table, a
/// follower past its set, Huffman lengths that don't make a full code. Matches reaching before the start read zeros, as the
/// format has it.
///
/// Made once and reused: its memory (400 KiB, a method's tables touched only when it's used) is allocated at creation, and
/// decoding allocates nothing.
public struct PKZIPDecoder: ~Copyable {
    static var windowCapacity: Int { 1 << 16 }
    /// The input a fast loop's iteration needs from the next byte to load: two refills, a step of 7 bytes and a load.
    static var fastInput: Int { 16 }

    enum Layout {
        static let window = 0
        static let strings = window + PKZIPDecoder.windowCapacity
        static let queue = strings + 16 * (PKZIPDecoder.codeCount + 1)
        static let codeBits = (queue + 2 * (PKZIPDecoder.codeCount + 1) + 63) & ~63
        static let extensions = codeBits + 4 * 8 * PKZIPDecoder.bitWords
        static let followers = extensions + 2 * PKZIPDecoder.codeCount
        static let literals = followers + 4 * PKZIPDecoder.followerEntries
        static let lengths = literals + 4 * PKZIPDecoder.literalEntries
        static let distances = lengths + 4 * PKZIPDecoder.matchEntries
        static let codeLengths = distances + 4 * PKZIPDecoder.matchEntries
        static let size = codeLengths + 256
    }

    let workspace = CodecWorkspace(byteCount: Layout.size, zeroed: false)
    let maximumWindowSize: Int
    public private(set) var coding = PKZIPCoding.shrink
    var output = SlidingOutput(history: 0, windowCapacity: PKZIPDecoder.windowCapacity, longestMatch: PKZIPDecoder.longestString)
    /// Bits of the first byte not yet consumed that were read.
    var bitOffset = 0
    /// Reduce's follower sets, or Implode's codes, still to read.
    var headerLeft = 0
    /// Reduce: the last byte decoded, which picks the next one's followers.
    var previousByte = 0
    var strings = StringTable()
    /// The most input a call goes on through for no output, about (tests make it less).
    package var silentInput = 1 << 20
    /// Everything is decoded and delivered.
    public private(set) var isFinished = true

    /// Creates a decoder, allocating its memory.
    ///
    /// - Parameter maximumWindowSize: The most history a stream may need; every method's fits the default, 8 KiB.
    /// - Precondition: `maximumWindowSize` isn't negative.
    public init(maximumWindowSize: Int = 8192) {
        precondition(maximumWindowSize >= 0, "A negative window size")
        self.maximumWindowSize = maximumWindowSize
    }

    /// Starts a new stream (an entry) of `decodedSize` bytes.
    ///
    /// - Parameters:
    ///   - coding: How it's compressed.
    ///   - decodedSize: Its size, as its header states it.
    /// - Throws: ``BytesError/invalidValue`` for a Reduce level other than 1 through 4; ``BytesError/limitExceeded`` for a
    ///   history larger than the decoder's maximum.
    /// - Precondition: `decodedSize` isn't negative.
    public mutating func reset(_ coding: PKZIPCoding, decodedSize: Int) throws(BytesError) {
        precondition(decodedSize >= 0, "A negative size")
        if case let .reduce(level) = coding, !(1...4).contains(level) { throw .invalidValue }
        guard coding.historySize <= maximumWindowSize else { throw .limitExceeded }
        self.coding = coding
        output = SlidingOutput(history: coding.historySize, windowCapacity: Self.windowCapacity, longestMatch: coding.longestSymbol)
        output.decodedSize = decodedSize
        reset()
    }

    /// Starts a new stream with the last one's coding and size, allocating nothing.
    public mutating func reset() {
        output.reset()
        bitOffset = 0
        isFinished = output.decodedSize == 0
        previousByte = 0
        // Unsafe: zeros in the window's start, what's before the stream. Safe: the history is within it.
        unsafe workspace.pointer(Layout.window).initializeMemory(as: UInt8.self, repeating: 0, count: output.history)
        switch coding {
        case .shrink: resetStrings()
        case .reduce: headerLeft = 256
        case let .implode(_, hasLiteralTree, _): headerLeft = hasLiteralTree ? 3 : 2
        }
    }

    // MARK: Decoding

    /// Decodes as much of `input` as it can into `output`: ``transform(_:into:flush:)`` with `.none`.
    ///
    /// - Parameters:
    ///   - input: Compressed data, starting with any bytes not consumed last time.
    ///   - output: Receives the entry's bytes.
    /// - Returns: What was consumed and produced, and why it returned: ``TransformStatus/finished`` at the stated size, and
    ///   ``TransformStatus/needsOutput`` with room left after about 1 MiB of input that decodes to nothing (Shrink's control codes),
    ///   so that a caller can stop: the next call goes on.
    /// - Throws: ``BytesError/mismatch`` for a stream longer than its stated size; ``BytesError/invalidValue`` for invalid data.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let before = output.byteCount
        var position = bitOffset
        let window = unsafe workspace.pointer(Layout.window)
        var isDelivered = true, isPaused = false
        while true {
            isDelivered = unsafe self.output.deliver(window, into: &output)
            guard isDelivered else { break }
            if self.output.isComplete {
                isFinished = true
                position = (position &+ 7) & ~7
                break
            }
            let limit = unsafe self.output.nextLimit(window)
            let start = Run(position: position, cursor: self.output.cursor)
            let run = try input.withUnsafeBytes { input throws(BytesError) in
                // Unsafe: the input's memory (or a placeholder for none) and the window's. Safe: the buffer's own size;
                // `limit` leaves the longest symbol and a copy's overrun before the window's end.
                let base = unsafe input.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!
                return switch coding {
                case .shrink: try unsafe unshrink(base, input.count, from: start, window, limit: limit)
                case .reduce: try unsafe expand(base, input.count, from: start, window, limit: limit)
                case .implode: try unsafe explode(base, input.count, from: start, window, limit: limit)
                }
            }
            position = run.position
            self.output.cursor = run.cursor
            guard run.cursor == self.output.deliverable else { throw .mismatch }
            if run.cursor == start.cursor {
                // Out of input, or (Shrink) not, but long without output.
                isPaused = run.position &- start.position > silentInput &<< 3
                break
            }
        }
        bitOffset = position & 7
        let status: TransformStatus = isFinished ? .finished : isDelivered && !isPaused ? .needsInput : .needsOutput
        return TransformProgress(consumed: position &>> 3, produced: output.byteCount &- before, status: status)
    }

    /// Decodes the whole stream, from its start, into `output`.
    ///
    /// - Parameters:
    ///   - input: The entry's compressed data.
    ///   - output: Where to append its bytes.
    /// - Returns: The number of input bytes the stream took.
    /// - Throws: ``BytesError/insufficientCapacity`` if `output` is too small; ``BytesError/insufficientData`` for a stream
    ///   cut short; and as ``decompress(_:into:)``.
    public mutating func decompressAll(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> Int {
        reset()
        var consumed = 0
        while true {
            let progress = try decompress(input.extracting(droppingFirst: consumed), into: &output)
            consumed &+= progress.consumed
            switch progress.status {
            case .finished: return consumed
            // With room left, it only paused.
            case .needsOutput: guard output.freeCapacity > 0 else { throw .insufficientCapacity }
            case .needsInput: throw .insufficientData
            }
        }
    }

    /// Where decoding is: the next bit, from the input's start, and the next byte in the window.
    struct Run {
        var position: Int
        var cursor: Int
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension PKZIPDecoder: @unchecked Sendable {}

extension PKZIPDecoder: ByteTransform {
    /// What decoding throws.
    public typealias Failure = BytesError

    /// 264: the most a call keeps back unconsumed, one of Implode's codes (257 bytes at its longest) and a partly read byte.
    public static var maximumUnitByteCount: Int { 264 }

    /// Decodes as much of `input` as it can into `output`: ``decompress(_:into:)`` as a pipeline stage, `.finish` saying the
    /// entry's compressed data ends with `input`.
    ///
    /// - Parameters:
    ///   - input: The entry's next compressed bytes, starting with any not consumed last time.
    ///   - output: Where to append the decoded bytes.
    ///   - flush: `.finish` when `input` ends the compressed data: it then decodes to the end or throws.
    /// - Returns: What was consumed and produced, and why it returned: at `.finish`, ``TransformStatus/finished`` or
    ///   ``TransformStatus/needsOutput``, never ``TransformStatus/needsInput``.
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientData`` at `.finish` for a stream cut short.
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        let progress = try decompress(input, into: &output)
        if flush == .finish && progress.status == .needsInput { throw .insufficientData }
        return progress
    }
}

extension PKZIPDecoder: ResettableByteTransform {}
