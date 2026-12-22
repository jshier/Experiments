public import Bytes

// LArc's methods, which LHA kept reading: `-lzs-` (LArc 1: LZSS over 2 KiB, a flag bit before each literal or match, most
// significant bit first) and `-lz5-` (LArc 3: over 4 KiB, a byte of eight flags before eight literals or two-byte
// matches). Matches give a place in the window as LArc's own ring numbers it: writing starts 17 (`-lzs-`) or 18 (`-lz5-`)
// places before the ring's end. Nothing marks the end: the file's stated size does.
//
// `-lzs-` starts with a window of spaces, `-lz5-` with a pattern (13 of each byte, bytes rising and falling, zeros, spaces).
//
// Written from lhasa's `lzs_decoder.c` and `lz5_decoder.c` (ISC, Copyright (c) 2011-2025 Simon Howard; the notice is in
// `LHADecoder.swift`).

/// The decoder of LArc's `-lzs-` and `-lz5-`, for one file's compressed data at a time.
///
/// Start each file with ``reset(_:decodedSize:)``, then push its compressed bytes through ``transform(_:into:flush:)``. The
/// stream ends at the stated size, with or without `.finish`.
///
/// Made once and reused: its memory (a 64 KiB window) is allocated at creation, and decoding allocates nothing.
public struct LArcDecoder: ~Copyable {
    /// Which of the two.
    public enum Method: Sendable, Hashable {
        /// `-lzs-`: flag bits, a 2 KiB window, matches of 2–17 bytes.
        case lzs
        /// `-lz5-`: flag bytes, a 4 KiB window, matches of 3–18 bytes.
        case lz5
    }

    static var history: Int { 4096 }
    static var longestMatch: Int { 18 }
    static var windowCapacity: Int { 1 << 16 }

    let window = CodecWorkspace(byteCount: LArcDecoder.windowCapacity)
    public private(set) var method = Method.lz5
    var output = SlidingOutput(history: LArcDecoder.history, windowCapacity: LArcDecoder.windowCapacity, longestMatch: LArcDecoder.longestMatch)
    /// `-lzs-`: bits of the first byte not yet consumed that were read.
    var bitOffset = 0
    /// `-lz5-`: the flags not used yet, the next lowest, under a 1 that marks their end; 1 when a new byte is due.
    var flags = 1
    /// Everything is decoded and delivered.
    public private(set) var isFinished = false

    /// Creates a decoder, allocating its window.
    public init() {
        reset()
    }

    /// Starts a new stream (a file) of `decodedSize` bytes.
    ///
    /// - Parameters:
    ///   - method: Its method.
    ///   - decodedSize: Its size, as its header states it.
    /// - Precondition: `decodedSize` isn't negative.
    public mutating func reset(_ method: Method, decodedSize: Int) {
        precondition(decodedSize >= 0, "A negative size")
        self.method = method
        output.decodedSize = decodedSize
        reset()
    }

    /// Starts a new stream with the last one's method and size, allocating nothing.
    public mutating func reset() {
        output.reset()
        bitOffset = 0
        flags = 1
        isFinished = output.decodedSize == 0
        // Unsafe: filling the window's first 4 KiB, the bytes before the stream, oldest first. Safe: within it.
        let start = unsafe window.pointer(0)
        switch method {
        case .lzs:
            unsafe start.initializeMemory(as: UInt8.self, repeating: 0x20, count: Self.history)
        case .lz5:
            // The ring as LArc fills it, from where writing starts (18 before its end): the last 18 places first.
            for index in 0..<Self.history {
                unsafe start.storeBytes(of: Self.initialByte(at: (Self.history - 18 + index) % Self.history), toByteOffset: index, as: UInt8.self)
            }
        }
    }

    /// What `-lz5-`'s ring starts with at `index`.
    static func initialByte(at index: Int) -> UInt8 {
        switch index {
        case ..<3328: UInt8(index / 13)
        case ..<3584: UInt8(index - 3328)
        case ..<3840: UInt8(255 - (index - 3584))
        case ..<3968: 0
        case ..<4078: 0x20
        default: 0
        }
    }

    /// Decodes as much of `input` as it can into `output`: ``transform(_:into:flush:)`` with `.none`.
    ///
    /// - Parameters:
    ///   - input: Compressed data, starting with any bytes not consumed last time.
    ///   - output: Receives the file's bytes.
    /// - Returns: What was consumed and produced, and why it returned: ``TransformStatus/finished`` at the stated size.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let before = output.byteCount
        var position = bitOffset
        let window = unsafe window.pointer(0)
        var isDelivered = true
        while true {
            isDelivered = unsafe self.output.deliver(window, into: &output)
            guard isDelivered else { break }
            if self.output.isComplete {
                isFinished = true
                position = (position &+ 7) & ~7
                break
            }
            let limit = unsafe self.output.nextLimit(window)
            let cursor = self.output.cursor, start = position, flags = flags
            let written = self.output.base &+ self.output.history
            let state = input.withUnsafeBytes { input in
                // Unsafe: the input's memory (or a placeholder for none) and the window's. Safe: the buffer's own size; `limit`
                // leaves a match and its overrun before the window's end.
                let base = unsafe input.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!
                return switch method {
                case .lzs: unsafe Self.decodeBits(base, input.count, from: start, window, from: cursor, limit: limit, written: written)
                case .lz5: unsafe Self.decodeBytes(base, input.count, from: start, window, from: cursor, limit: limit, written: written, flags: flags)
                }
            }
            position = state.position
            self.output.cursor = state.cursor
            self.flags = state.flags
            if state.cursor == cursor { break }
        }
        bitOffset = position & 7
        let status: TransformStatus = isFinished ? .finished : isDelivered ? .needsInput : .needsOutput
        return TransformProgress(consumed: position &>> 3, produced: output.byteCount &- before, status: status)
    }

    struct Run {
        var position: Int
        var cursor: Int
        var flags = 1
    }

    /// The distance back to ring place `place` from window index `cursor`, `written` (the stream position of index 0, plus
    /// the history) making it a ring place: 1 through `size`.
    @inline(__always)
    static func distance(to place: Int, from cursor: Int, written: Int, start: Int, size: Int) -> Int {
        let here = written &+ cursor &- history &+ size &- start
        return ((here &- place &- 1) & (size &- 1)) &+ 1
    }

    /// `-lzs-` from bit `start`, until the cursor reaches `limit` or a symbol runs past the input.
    @unsafe @inline(never)
    static func decodeBits(
        _ input: UnsafeRawPointer, _ count: Int, from start: Int, _ window: UnsafeMutableRawPointer, from: Int, limit: Int, written: Int
    ) -> Run {
        // Unsafe: bounded refills; window stores. Safe: a match reaches at most 2,048 back, and 4,096 bytes are kept.
        var bits = BitRegister<MostSignificantFirst>(byteOffset: start &>> 3)
        unsafe bits.refill(from: input, byteCount: count)
        bits.consume(bitCount: start & 7)
        let end = count &<< 3
        var cursor = from
        while cursor < limit {
            let mark = bits
            if bits.bitCount < 16 { unsafe bits.refill(from: input, byteCount: count) }
            if bits.read(bitCount: 1) != 0 {
                let byte = UInt8(truncatingIfNeeded: bits.read(bitCount: 8))
                guard bits.bitPosition <= end else { return Run(position: mark.bitPosition, cursor: cursor) }
                unsafe window.storeBytes(of: byte, toByteOffset: cursor, as: UInt8.self)
                cursor &+= 1
            } else {
                let match = Int(truncatingIfNeeded: bits.read(bitCount: 15))
                guard bits.bitPosition <= end else { return Run(position: mark.bitPosition, cursor: cursor) }
                let distance = distance(to: match &>> 4, from: cursor, written: written, start: 17, size: 2048)
                let length = match & 15 &+ 2
                unsafe LZCopy.match(window + cursor, offset: distance, count: length)
                cursor &+= length
            }
        }
        return Run(position: bits.bitPosition, cursor: cursor)
    }

    /// `-lz5-` from byte `start / 8`, until the cursor reaches `limit` or the input ends.
    @unsafe @inline(never)
    static func decodeBytes(
        _ input: UnsafeRawPointer, _ count: Int, from start: Int, _ window: UnsafeMutableRawPointer, from: Int, limit: Int, written: Int, flags: Int
    ) -> Run {
        // Unsafe: loads of the input, window stores. Safe: every load is checked against `count`; a match reaches at most
        // 4,096 back, which are kept.
        var next = start &>> 3, cursor = from, flags = flags
        while cursor < limit {
            if flags == 1 {
                guard next < count else { break }
                flags = Int(unsafe input.load(fromByteOffset: next, as: UInt8.self)) | 0x100
                next &+= 1
            }
            if flags & 1 != 0 {
                guard next < count else { break }
                unsafe window.storeBytes(of: input.load(fromByteOffset: next, as: UInt8.self), toByteOffset: cursor, as: UInt8.self)
                next &+= 1
                cursor &+= 1
            } else {
                guard count &- next >= 2 else { break }
                let match = Int(UInt16(littleEndian: unsafe input.loadUnaligned(fromByteOffset: next, as: UInt16.self)))
                next &+= 2
                let distance = distance(to: match & 0xFF | match &>> 4 & 0xF00, from: cursor, written: written, start: 18, size: 4096)
                let length = match &>> 8 & 15 &+ 3
                unsafe LZCopy.match(window + cursor, offset: distance, count: length)
                cursor &+= length
            }
            flags &>>= 1
        }
        return Run(position: next &<< 3, cursor: cursor, flags: flags)
    }
}

extension LArcDecoder: @unchecked Sendable {}

extension LArcDecoder: ByteTransform {
    /// What decoding throws: a cut-short stream.
    public typealias Failure = BytesError

    /// 4: the most a call keeps back unconsumed, a symbol cut short and a partly read byte before it.
    public static var maximumUnitByteCount: Int { 4 }

    /// Decodes as much of `input` as it can into `output`: ``decompress(_:into:)`` as a pipeline stage, `.finish` saying the
    /// file's compressed data ends with `input`.
    ///
    /// - Parameters:
    ///   - input: The file's next compressed bytes, starting with any not consumed last time.
    ///   - output: Where to append the decoded bytes.
    ///   - flush: `.finish` when `input` ends the compressed data: it then decodes to the end or throws.
    /// - Returns: What was consumed and produced, and why it returned: at `.finish`, ``TransformStatus/finished`` or
    ///   ``TransformStatus/needsOutput``, never ``TransformStatus/needsInput``.
    /// - Throws: ``BytesError/insufficientData`` at `.finish` for a stream cut short.
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        let progress = try decompress(input, into: &output)
        if flush == .finish && progress.status == .needsInput { throw .insufficientData }
        return progress
    }
}

extension LArcDecoder: ResettableByteTransform {}
