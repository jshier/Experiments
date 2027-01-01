public import Bytes

/// An LZ4 decoder for Apple's two LZ4 forms: raw blocks (Compression's `COMPRESSION_LZ4_RAW`, Apple Archive's
/// `pbz4` blocks) and Compression's framed stream (`COMPRESSION_LZ4`).
///
/// ```swift
/// let decoder = LZ4Decoder()
/// try decoder.decompressRaw(block, into: &output, decodedSize: size)    // one raw block, exactly `size` bytes
/// let consumed = try decoder.decompressFramed(stream, into: &output)  // `bv41` … `bv4$`
/// ```
///
/// A raw block is LZ4's block format with nothing around it: sequences of a token, literals, and a match, the
/// last with literals only. Compression's framed stream is a series of blocks, each with a 4-byte magic and
/// little-endian sizes: `bv41`, the decoded size, the encoded size, and a raw block (whose matches may reach
/// back into earlier blocks); `bv4-`, a size, and that many stored bytes; and `bv4$`, the end.
///
/// The decoder keeps no state and allocates nothing. Its loop copies literals and matches in moves of 16 bytes
/// while there's room past them in both buffers, and exactly near their ends. Malformed input throws; it never
/// reads or writes outside the buffers.
@safe
public struct LZ4Decoder: Sendable {
    /// Creates a decoder.
    public init() {}

    /// Decodes one raw LZ4 block, all of `input`, into exactly `decodedSize` bytes of `output`'s free capacity.
    ///
    /// The block may end with a literal run, as LZ4's format requires, or with a match that fills the output.
    ///
    /// - Parameters:
    ///   - input: The block, and nothing else.
    ///   - output: Where to append the decoded bytes; it needs room for `decodedSize` of them. Bytes of its free
    ///     capacity past those may be overwritten.
    ///   - decodedSize: The decoded size, which the container states (raw blocks don't).
    /// - Throws: ``BytesError/insufficientCapacity`` if `output` has room for fewer than `decodedSize` bytes, or
    ///   the block decodes to more; ``BytesError/insufficientData`` if the input ends early (inside a sequence,
    ///   or before `decodedSize` bytes); ``BytesError/invalidValue`` for a match offset of 0 or one reaching
    ///   before the output's start, or a negative `decodedSize`.
    public func decompressRaw(_ input: RawSpan, into output: inout OutputRawSpan, decodedSize: Int) throws(BytesError) {
        guard decodedSize >= 0 else { throw .invalidValue }
        guard decodedSize <= output.freeCapacity else { throw .insufficientCapacity }
        try unsafe LZBuffers.with(input, &output) { input, count, output, capacity throws(BytesError) -> ((), Int) in
            // Unsafe: pointers to the ends of the buffers. Safe: `count` and `capacity` are their sizes, and
            // `decodedSize <= capacity`.
            let blockEnd = unsafe output + decodedSize
            let end = try unsafe Self.decodeBlock(
                input, inputEnd: input + count, inputLimit: input + count,
                base: output, output: output, outputEnd: blockEnd, outputLimit: output + capacity
            )
            guard unsafe end == blockEnd else { throw .insufficientData }
            return ((), decodedSize)
        }
    }

    /// Decodes Compression's framed LZ4 stream (`COMPRESSION_LZ4`), from its first block through its `bv4$` end
    /// marker, into `output`'s free capacity.
    ///
    /// - Parameters:
    ///   - input: The stream, at its start. Bytes after its end marker are left alone.
    ///   - output: Where to append the decoded bytes; it needs room for all of them. Bytes of its free capacity
    ///     past them may be overwritten.
    /// - Returns: The number of input bytes decoded, through the end marker.
    /// - Throws: ``BytesError/insufficientData`` if the input ends early; ``BytesError/insufficientCapacity`` if
    ///   the output doesn't fit; ``BytesError/invalidValue`` for an unknown block magic or a corrupt block,
    ///   including one that doesn't decode to its stated size.
    public func decompressFramed(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> Int {
        try unsafe LZBuffers.with(input, &output) { input, count, output, capacity throws(BytesError) -> (Int, Int) in
            try unsafe Self.decodeFramed(input, count: count, output: output, capacity: capacity)
        }
    }

    /// The size Compression's framed stream at `input`'s start records: its blocks' decoded sizes summed, through the
    /// end marker (saturating), from their headers alone. `nil` if the headers don't read as a stream: an estimate for
    /// reserving, not a check.
    static func framedSize(_ input: RawSpan) -> Int? {
        let count = input.byteCount
        var position = 0
        var total = 0
        while true {
            guard let header = try? AppleBlockHeader(input.extracting(droppingFirst: position), family: .lz4) else { return nil }
            if header.kind == .end { return total }
            guard header.size <= count &- position else { return nil }
            position &+= header.size
            total = total.addingSaturating(header.decodedSize)
        }
    }

    /// Block magics, as little-endian integers.
    enum Magic {
        static var compressed: UInt32 { 0x3134_7662 } // "bv41"
        static var stored: UInt32 { 0x2D34_7662 } // "bv4-"
        static var end: UInt32 { 0x2434_7662 } // "bv4$"
    }

    /// Decodes framed blocks from `input` into `output`.
    ///
    /// - Returns: The input consumed and the bytes written.
    static func decodeFramed(
        _ input: UnsafeRawPointer, count: Int, output: UnsafeMutableRawPointer, capacity: Int
    ) throws(BytesError) -> (Int, Int) {
        var position = 0
        var end = 0
        // Unsafe: a span over the input, a copy, and pointers into the buffers. Safe: the span is the input after
        // `position <= count`; the copy and each pointer are preceded by a check that the input holds the bytes read and
        // the output has room for the bytes written.
        while true {
            let header = try AppleBlockHeader(unsafe RawSpan(_unsafeStart: input + position, byteCount: count &- position), family: .lz4)
            if header.kind == .end {
                return (position &+ 4, end)
            } else if header.kind == .lz4 {
                let decoded = header.decodedSize
                let encoded = header.payloadSize
                position &+= 12
                guard encoded <= count &- position else { throw .insufficientData }
                guard decoded <= capacity &- end else { throw .insufficientCapacity }
                let blockEnd = unsafe output + (end &+ decoded)
                do throws(BytesError) {
                    let reached = try unsafe decodeBlock(
                        input + position, inputEnd: input + (position &+ encoded), inputLimit: input + count,
                        base: output, output: output + end, outputEnd: blockEnd, outputLimit: output + capacity
                    )
                    guard unsafe reached == blockEnd else { throw BytesError.invalidValue }
                } catch {
                    throw .invalidValue // The block disagrees with its header.
                }
                position &+= encoded
                end &+= decoded
            } else { // Stored.
                let size = header.decodedSize
                position &+= 8
                guard size <= count &- position else { throw .insufficientData }
                guard size <= capacity &- end else { throw .insufficientCapacity }
                unsafe LZCopy.exact(output + end, input + position, size)
                position &+= size
                end &+= size
            }
        }
    }

    /// Decodes one block's sequences, from `input` until `inputEnd`, into `output`, which must not pass
    /// `outputEnd`.
    ///
    /// The block ends where the input does, after a sequence's literals or its match. Literals and matches are
    /// copied up to 64 bytes at a time while `inputLimit` and `outputLimit` (the ends of the buffers, at or past the
    /// block's) leave room for the overrun.
    ///
    /// - Parameters:
    ///   - base: The first byte matches may reach back to.
    /// - Returns: Where the output ended.
    /// - Throws: ``BytesError/insufficientData`` if the input ends inside a sequence;
    ///   ``BytesError/insufficientCapacity`` if the output would pass `outputEnd`; ``BytesError/invalidValue``
    ///   for an offset of 0 or one reaching before `base`.
    @inline(never)
    static func decodeBlock(
        _ input: UnsafeRawPointer, inputEnd: UnsafeRawPointer, inputLimit: UnsafeRawPointer,
        base: UnsafeMutableRawPointer, output: UnsafeMutableRawPointer, outputEnd: UnsafeMutableRawPointer,
        outputLimit: UnsafeMutableRawPointer
    ) throws(BytesError) -> UnsafeMutableRawPointer {
        // Unsafe: loads from the input, and copies into the output. Safe: in the first loop as said there; in the second,
        // each load is preceded by a check that it's before `inputEnd`, and each copy by one that it fits before
        // `outputEnd`; wild copies run only while `inputWild` and `outputWild` (at most the limits less the overrun) leave
        // room for what they write and read past the bytes copied. Matches start at `base` or later (checked).
        var ip = unsafe input
        var op = unsafe output

        // Sequences with room for their copies' overruns, whatever their lengths. Each starts before `inputFast`, 17 bytes
        // before the input's end (a token, 14 literals and an offset; or the 16 bytes that the literals' move reads), and
        // before `outputFast`: 32 bytes before `outputEnd` (14 literals and a match of 18), and `fastRoom`, 80, before
        // `outputLimit`, for what the moves write past them. That's at most 38 bytes with short lengths (14, and
        // `copyShortMatch`'s 24). A length with continuation bytes is checked first: its bytes must end before `outputFast`
        // too, past which `copyLong` writes up to 63, and literals 66 bytes before the input's end (the 63 that `copyLong`
        // reads past them, and an offset). A sequence that doesn't fit is left whole to the loop below, which finds the end
        // or what's wrong with it. (With less room than that in a buffer, `inputFast` or `outputFast` is its start, and no
        // sequence comes here.)
        //
        // Made for the branches it mispredicts, which cost more than its copies (CPU Counters: 36% of the cycles on mozilla
        // before, 21% in liblz4): a short match's three moves whatever its length and offset, from 8 on, and long copies in
        // steps of 64 bytes, which most need one of.
        let inputFast = unsafe input + max(0, inputEnd - input - 17)
        let outputFast = unsafe output + max(0, min(outputEnd - output - 32, outputLimit - output - Self.fastRoom))
        while unsafe ip < inputFast && op < outputFast {
            let token = Int(unsafe ip.load(as: UInt8.self))
            var at = unsafe ip + 1
            var target = unsafe op
            var literalLength = token &>> 4
            if likely(literalLength != 15) {
                unsafe LZCopy.copy16(target, at)
            } else {
                try unsafe readLength(&literalLength, &at, inputEnd)
                guard unsafe literalLength &+ 66 <= inputEnd - at && literalLength < outputFast - target else { break }
                unsafe copyLong(target, at, literalLength)
            }
            // Past the literals and the offset. The next token's load waits for this one's through the literals' count alone:
            // it's added last, to an address that didn't wait (a cycle less a sequence: 9% on dickens). Hidden from LLVM, which
            // would add the constant after the count.
            // Unsafe: the address of `at + 2`, within the input or its end (checked above), through an integer.
            unsafe at = UnsafeRawPointer(bitPattern: optimizerBarrier(Int(bitPattern: at) &+ 2)).unsafelyUnwrapped + literalLength
            unsafe target += literalLength
            let offset = Int(UInt16(littleEndian: unsafe (at - 2).loadUnaligned(as: UInt16.self)))
            // 1 through the bytes written: one unsigned comparison.
            guard unsafe UInt(bitPattern: offset &- 1) < UInt(bitPattern: target - base) else { throw .invalidValue }
            var matchLength = token & 15
            if likely(matchLength != 15) {
                matchLength &+= 4
                unsafe copyShortMatch(target, offset: offset, count: matchLength)
            } else {
                try unsafe readLength(&matchLength, &at, inputEnd)
                matchLength &+= 4
                guard unsafe matchLength < outputFast - target else { break }
                if likely(offset >= 16) {
                    unsafe copyLong(target, UnsafeRawPointer(target - offset), matchLength)
                } else {
                    unsafe LZCopy.repeating(target, offset: offset, count: matchLength)
                }
            }
            unsafe ip = at
            unsafe op = target + matchLength
        }

        // The rest, every length checked: the last sequences, near the buffers' ends.
        //
        // Where the 16-byte copies may run: literals ending before `inputWild` and `outputWild`, matches before
        // `outputWild`. Both are within the block, and leave room for the overrun in the buffers; with less room
        // than the overrun they're the buffer's start. The comparisons against them are strict, so that then no
        // copy (not even an empty one, which still moves 16 bytes) is a wild one: `ip` is never before the
        // start. (With `<=`, empty literals near the end copied 16 bytes, past the output.)
        let inputWild = unsafe min(inputEnd, inputLimit - min(LZCopy.overrun, inputLimit - input))
        let outputWild = unsafe min(outputEnd, outputLimit - min(LZCopy.overrun, outputLimit - output))
        while true {
            guard unsafe ip < inputEnd else { return unsafe op } // The block ends after a match.
            let token = Int(unsafe ip.load(as: UInt8.self))
            unsafe ip += 1
            // Literals.
            var literalLength = token &>> 4
            if unlikely(literalLength == 15) {
                try unsafe readLength(&literalLength, &ip, inputEnd)
            }
            if likely(unsafe literalLength < inputWild - ip && literalLength < outputWild - op) {
                unsafe LZCopy.wild(op, ip, literalLength)
            } else {
                guard unsafe literalLength <= inputEnd - ip else { throw .insufficientData }
                guard unsafe literalLength <= outputEnd - op else { throw .insufficientCapacity }
                unsafe LZCopy.exact(op, ip, literalLength)
            }
            unsafe ip += literalLength
            unsafe op += literalLength

            // The match: an offset, unless the block ends here.
            let left = unsafe inputEnd - ip
            if unlikely(left < 2) {
                if left == 0 { return unsafe op }
                throw .insufficientData
            }
            let offset = Int(UInt16(littleEndian: unsafe ip.loadUnaligned(as: UInt16.self)))
            unsafe ip += 2
            var matchLength = token & 15
            if unlikely(matchLength == 15) {
                try unsafe readLength(&matchLength, &ip, inputEnd)
            }
            matchLength &+= 4
            // 1 through the bytes written: one unsigned comparison.
            guard unsafe UInt(bitPattern: offset &- 1) < UInt(bitPattern: op - base) else { throw .invalidValue }
            if likely(unsafe matchLength < outputWild - op) {
                unsafe LZCopy.match(op, offset: offset, count: matchLength)
            } else {
                guard unsafe matchLength <= outputEnd - op else { throw .insufficientCapacity }
                unsafe LZCopy.exactMatch(op, offset: offset, count: matchLength)
            }
            unsafe op += matchLength
        }
    }

    /// The room the fast loop leaves before the output's limit for what a sequence's copies write past its bytes: 64 less one
    /// (``copyLong(_:_:_:)``) and 17 to spare. Its own, not ``LZCopy/overrun``, which other decoders and the callers' slack
    /// rely on.
    static var fastRoom: Int { 80 }

    /// Copies `count` bytes 64 at a time: at least 64, and up to 63 past `count` (both reading and writing). The source is in
    /// another buffer, or starts 16 or more bytes before the destination: each 16 bytes are stored before the next are
    /// loaded, which may be among them.
    @inline(__always)
    static func copyLong(_ destination: UnsafeMutableRawPointer, _ source: UnsafeRawPointer, _ count: Int) {
        // Unsafe: 16-byte moves. Safe: the fast loop leaves 63 bytes of room past both.
        var index = 0
        repeat {
            unsafe LZCopy.copy16(destination + index, source + index)
            unsafe LZCopy.copy16(destination + (index &+ 16), source + (index &+ 16))
            unsafe LZCopy.copy16(destination + (index &+ 32), source + (index &+ 32))
            unsafe LZCopy.copy16(destination + (index &+ 48), source + (index &+ 48))
            index &+= 64
        } while index < count
    }

    /// Copies a match of 4 to 18 bytes, from 1 or more back: up to 24 bytes written.
    @inline(__always)
    static func copyShortMatch(_ destination: UnsafeMutableRawPointer, offset: Int, count: Int) {
        // Unsafe: moves within the output. Safe: the match starts in the output (checked), each move reads only bytes
        // already written, and the fast loop leaves room for 24 bytes.
        if likely(offset >= 8) {
            let source = unsafe destination - offset
            unsafe ZstdCopy.copy8(destination, source)
            unsafe ZstdCopy.copy8(destination + 8, source + 8)
            unsafe (destination + 16).storeBytes(of: (source + 16).loadUnaligned(as: UInt16.self), as: UInt16.self)
        } else {
            unsafe ZstdCopy.overlapping(destination, offset: offset, count: 24)
        }
    }

    /// Adds a length's continuation bytes to `length`: each is added, and a 255 means another follows.
    ///
    /// `@inline(always)`: with `@inline(__always)` it stayed a call, which kept the input position in memory for
    /// the whole loop.
    @inline(always)
    static func readLength(_ length: inout Int, _ ip: inout UnsafeRawPointer, _ end: UnsafeRawPointer) throws(BytesError) {
        // Unsafe: byte loads. Safe: each is checked to be before `end`.
        var byte: Int
        repeat {
            guard unsafe ip < end else { throw .insufficientData }
            byte = Int(unsafe ip.load(as: UInt8.self))
            unsafe ip += 1
            length &+= byte
        } while byte == 255
    }
}
