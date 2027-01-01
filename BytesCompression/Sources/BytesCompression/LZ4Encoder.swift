public import Bytes

/// An LZ4 encoder: one fast level, in LZ4's three forms: Compression's framed stream (`COMPRESSION_LZ4`), a raw block
/// (`COMPRESSION_LZ4_RAW`), and the `lz4` tool's frame (`.lz4`).
///
/// ```swift
/// var encoder = LZ4Encoder()                                          // allocates its 32 KB table, once
/// try encoder.compressAll(chunk, into: &output, framing: .apple)     // `bv41` … `bv4$`: an APFS chunk
/// ```
///
/// Its streams are its own, not Compression's or liblz4's: smaller than Compression's on most data, about the size of liblz4's default level (RESULTS.md, 2027-01-01).
/// What it writes depends on the input alone, not on the output's room or on what was encoded before.
///
/// The parse is greedy. Four positions at a time are looked up in a table of the latest position for each hash of 5 bytes, without a branch for each: one for the
/// four, which is what's mispredicted. A table's entry is a position's low 16 bits, which are all a distance can need, and 16 bits of the hash, which say almost
/// always whether the bytes there match, without reading them.
///
/// Encoding allocates nothing after initialization; the table is cleared for each input, as much of it as the input's size calls for. Matches are found in the input, and
/// every length is bounded by positions, never by what the bytes say: an input that changes while it's encoded (a mapped file) gives a useless stream, no access
/// out of bounds, and no trace in the next call.
@safe
public struct LZ4Encoder: ~Copyable {
    /// What's around the blocks.
    public enum Framing: Sendable, Hashable {
        /// Nothing: one raw block of any size (Compression's `COMPRESSION_LZ4_RAW`, liblz4's block functions). Its decoded size isn't recorded.
        case raw
        /// Compression's stream (`COMPRESSION_LZ4`), which APFS's compressed files hold (`decmpfs` types 15 and 16): blocks of 64 KiB of the input that reach back into
        /// the ones before, each `bv41`, its decoded and its encoded size, and a raw block, or `bv4-`, its size, and its bytes where that's smaller; then `bv4$`.
        case apple
        /// The `lz4` tool's frame: independent blocks of up to 4 MiB, the content's size and its XXH32.
        case frame
    }

    /// The table, a group of 64 bytes at a time: ``LZ4Encoding/maximumHashBits`` bits' entries.
    private let table = StrideTable<SIMD16<UInt32>>(uninitializedGroups: StrideTable<SIMD16<UInt32>>.groups(1 &<< LZ4Encoding.maximumHashBits))

    /// Creates an encoder, allocating its table (32 KB).
    public init() {}

    /// An upper bound on the encoded size of `byteCount` bytes: output with this much room always takes the whole stream.
    ///
    /// - Parameters:
    ///   - byteCount: The input's size, 0 or more.
    ///   - framing: What's around the blocks: ``Framing/apple``'s bound for 64 KiB is 65,548.
    public static func maximumCompressedSize(forByteCount byteCount: Int, framing: Framing) -> Int {
        switch framing {
        // Literals only: a token and a byte per 255.
        case .raw: byteCount &+ byteCount / 255 &+ 16
        // Every block stored.
        case .apple: byteCount &+ (byteCount &+ LZ4Encoding.appleBlockSize &- 1) / LZ4Encoding.appleBlockSize &* 8 &+ 4
        case .frame: byteCount &+ (byteCount &+ LZ4FrameDecoder.maximumBlockSize &- 1) / LZ4FrameDecoder.maximumBlockSize &* 4 &+ LZ4FrameDescriptor.sizeWithContentSize &+ 8
        }
    }

    /// Encodes `input` as one stream, appending it to `output`.
    ///
    /// - Parameters:
    ///   - input: All the data.
    ///   - output: Where to append the stream. Bytes of its free capacity past the stream may be overwritten.
    ///   - framing: What's around the blocks.
    /// - Throws: ``BytesError/insufficientCapacity`` if `output` has less free capacity than the stream's size (nothing is appended then).
    public mutating func compressAll(_ input: RawSpan, into output: inout OutputRawSpan, framing: Framing) throws(BytesError) {
        let count = input.byteCount
        let hashBits = LZ4Encoding.hashBits(forByteCount: framing == .frame ? min(count, LZ4FrameDecoder.maximumBlockSize) : count)
        let groups = StrideTable<SIMD16<UInt32>>.groups(1 &<< hashBits)
        table.clear(groups: groups)
        // Unsafe: the table's address. Safe: valid while the encoder, which this call has to itself, lives.
        let entries = unsafe table.base
        switch framing {
        case .raw:
            _ = try unsafe LZBuffers.with(input, &output) { input, count, output, capacity throws(BytesError) -> ((), Int) in
                // Unsafe: the buffers and the table. Safe: `block` reads below `count` and writes below `capacity`; the table has `hashBits` bits' entries.
                let size = unsafe LZ4Encoding.block(input, from: 0, to: count, of: count, into: output, limit: capacity, table: entries, hashBits: hashBits)
                guard size > 0 else { throw .insufficientCapacity }
                return ((), size)
            }
        case .apple:
            _ = try unsafe LZBuffers.with(input, &output) { input, count, output, capacity throws(BytesError) -> ((), Int) in
                // Unsafe and safe as above.
                try ((), unsafe LZ4Encoding.apple(input, count: count, into: output, capacity: capacity, table: entries, hashBits: hashBits))
            }
        case .frame:
            let checksum = XXHash32.hash(input)
            _ = try unsafe LZBuffers.with(input, &output) { input, count, output, capacity throws(BytesError) -> ((), Int) in
                let room = capacity &- LZ4FrameDescriptor.sizeWithContentSize &- 8
                guard room >= 0 else { throw .insufficientCapacity }
                // Unsafe: the header, and the end mark and the checksum after the blocks. Safe: `room` is what's left for the blocks.
                let code = LZ4FrameDescriptor.sizeCode(forByteCount: count)
                unsafe LZ4FrameDescriptor.write(contentSize: count, sizeCode: code, to: output)
                var written = LZ4FrameDescriptor.sizeWithContentSize
                let limit = capacity &- 8
                var start = 0
                while start < count {
                    let size = min(count &- start, LZ4FrameDecoder.maximumBlockSize)
                    if start > 0 { table.clear(groups: groups) }
                    guard limit &- written >= 4 else { throw .insufficientCapacity }
                    // Unsafe: the block after its size, and the size. Safe: 4 bytes are left, and `independent` writes at most what's after them.
                    let (bytes, isStored) = try unsafe LZ4Encoding.independent(
                        input + start, count: size, into: output + written + 4, limit: limit &- written &- 4, table: entries, hashBits: hashBits
                    )
                    unsafe output.storeBytes(of: (UInt32(truncatingIfNeeded: bytes) | (isStored ? 1 &<< 31 : 0)).littleEndian, toByteOffset: written, as: UInt32.self)
                    written &+= 4 &+ bytes
                    start &+= size
                }
                unsafe output.storeBytes(of: 0, toByteOffset: written, as: UInt32.self)
                unsafe output.storeBytes(of: checksum.littleEndian, toByteOffset: written &+ 4, as: UInt32.self)
                return ((), written &+ 8)
            }
        }
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension LZ4Encoder: @unchecked Sendable {}

/// The encode loops, on pointers checked by their callers.
enum LZ4Encoding {
    /// The bytes of the input in each of Compression's blocks.
    static var appleBlockSize: Int { 1 &<< 16 }
    static var maximumHashBits: Int { 13 }

    /// The table for an input of `count` bytes: clearing it takes a cycle for every 32 to 64 bytes, and a small input meets few of its entries.
    static func hashBits(forByteCount count: Int) -> Int {
        count > 1 &<< 15 ? maximumHashBits : count > 1 &<< 14 ? 12 : count > 1 &<< 12 ? 11 : 9
    }

    /// Compression's framed stream of `count` bytes.
    ///
    /// - Returns: Its size.
    static func apple(
        _ input: UnsafeRawPointer, count: Int, into output: UnsafeMutableRawPointer, capacity: Int, table: UnsafeMutablePointer<UInt32>, hashBits: Int
    ) throws(BytesError) -> Int {
        // Unsafe: writes to the output. Safe: `limit` leaves the end marker's 4 bytes, and each block's header and bytes are checked against it.
        let limit = capacity &- 4
        guard limit >= 0 else { throw .insufficientCapacity }
        var written = 0
        var start = 0
        while start < count {
            let end = min(start &+ appleBlockSize, count)
            let size = end &- start
            // As a block where that's smaller than stored: its header is 4 bytes longer.
            let encoded = unsafe block(
                input, from: start, to: end, of: count, into: output + written + 12, limit: min(size &- 5, limit &- written &- 12), table: table, hashBits: hashBits
            )
            let block = unsafe output + written
            if encoded > 0 {
                unsafe block.storeBytes(of: LZ4Decoder.Magic.compressed.littleEndian, as: UInt32.self)
                unsafe block.storeBytes(of: UInt32(truncatingIfNeeded: size).littleEndian, toByteOffset: 4, as: UInt32.self)
                unsafe block.storeBytes(of: UInt32(truncatingIfNeeded: encoded).littleEndian, toByteOffset: 8, as: UInt32.self)
                written &+= 12 &+ encoded
            } else {
                guard limit &- written >= 8 &+ size else { throw .insufficientCapacity }
                unsafe block.storeBytes(of: LZ4Decoder.Magic.stored.littleEndian, as: UInt32.self)
                unsafe block.storeBytes(of: UInt32(truncatingIfNeeded: size).littleEndian, toByteOffset: 4, as: UInt32.self)
                unsafe (block + 8).copyMemory(from: input + start, byteCount: size)
                written &+= 8 &+ size
            }
            start = end
        }
        unsafe output.storeBytes(of: LZ4Decoder.Magic.end.littleEndian, toByteOffset: written, as: UInt32.self)
        return written &+ 4
    }

    /// A block of the `lz4` tool's frame: encoded, or its bytes if that isn't smaller.
    static func independent(
        _ input: UnsafeRawPointer, count: Int, into output: UnsafeMutableRawPointer, limit: Int, table: UnsafeMutablePointer<UInt32>, hashBits: Int
    ) throws(BytesError) -> (size: Int, isStored: Bool) {
        // Unsafe: the caller's pointers passed on, and a copy. Safe: `block` keeps to its limit, and the copy is checked.
        let encoded = unsafe block(input, from: 0, to: count, of: count, into: output, limit: min(count &- 1, limit), table: table, hashBits: hashBits)
        if encoded > 0 { return (encoded, false) }
        guard limit >= count else { throw .insufficientCapacity }
        unsafe output.copyMemory(from: input, byteCount: count)
        return (count, true)
    }

    /// Encodes bytes `start..<end` of the `count` at `input` as one raw block, whose matches may reach back into the ones before `start` (as far as the table knows of them).
    ///
    /// - Returns: The block's size, or 0 if that's more than `limit` (which may be negative).
    static func block(
        _ input: UnsafeRawPointer, from start: Int, to end: Int, of count: Int, into output: UnsafeMutableRawPointer, limit: Int, table: UnsafeMutablePointer<UInt32>, hashBits: Int
    ) -> Int {
        // Unsafe: the caller's pointers passed on.
        count <= 1 &<< 16
            ? unsafe shortBlock(input, from: start, to: end, into: output, limit: limit, table: table, hashBits: hashBits)
            : unsafe longBlock(input, from: start, to: end, into: output, limit: limit, table: table, hashBits: hashBits)
    }

    @inline(never)
    static func shortBlock(
        _ input: UnsafeRawPointer, from start: Int, to end: Int, into output: UnsafeMutableRawPointer, limit: Int, table: UnsafeMutablePointer<UInt32>, hashBits: Int
    ) -> Int {
        unsafe block(isShort: true, input, from: start, to: end, into: output, limit: limit, table: table, hashBits: hashBits)
    }

    @inline(never)
    static func longBlock(
        _ input: UnsafeRawPointer, from start: Int, to end: Int, into output: UnsafeMutableRawPointer, limit: Int, table: UnsafeMutablePointer<UInt32>, hashBits: Int
    ) -> Int {
        unsafe block(isShort: false, input, from: start, to: end, into: output, limit: limit, table: table, hashBits: hashBits)
    }

    /// What LZ4 asks of a block's end: its last 5 bytes are literals. (And its last match starts 12 bytes before the end at the latest: ``searchMargin`` is more.)
    static var lastLiterals: Int { 5 }
    /// Positions are searched up to this far before a block's end: the last of four starts 26 bytes before it at the latest, the comparison after a match's 4 bytes takes in 16 more,
    /// and the block's last 5 are literals: what those 16 decide needs no check.
    static var searchMargin: Int { 28 }
    /// The output a sequence is written with, when there's as much past its literals and lengths: what a 16-byte copy writes past the literals, the token, and the offset.
    static var outputMargin: Int { 32 }

    /// A hash of a word's low 5 bytes (Fibonacci hashing, the product's top bits): the multiplier's low 24 bits are zeros, so the word's other 3 bytes don't count.
    static var multiplier: UInt64 { 889_523_592_379 &<< 24 }

    /// The loop, for an input of 64 KiB or less (`isShort`, a constant in each copy: an entry's 16 bits are then the position) or any.
    @inline(__always)
    static func block(
        isShort: Bool, _ input: UnsafeRawPointer, from blockStart: Int, to blockEnd: Int, into output: UnsafeMutableRawPointer, limit: Int,
        table: UnsafeMutablePointer<UInt32>, hashBits: Int
    ) -> Int {
        // Unsafe: loads from the input, the table's entries, and stores to the output. Safe:
        // - input: a position searched is at most `blockEnd - 26` (`searchMargin`), so the loads of 8 bytes at it and 16 from 4 past it, and the literals' 16 at a time up to it,
        //   end before `blockEnd`; longer comparisons check theirs. A candidate is an earlier position: entries are written for positions of this input alone, the table being
        //   clear at its start (an empty one reads as position 0, or the last multiple of 65,536 up to the position searched, which that one rejects), and for a longer input are taken as the distance modulo
        //   65,536, which is at most the position.
        // - table: a hash has `hashBits` bits, and the table that many bits' entries.
        // - output: each sequence is checked to fit, `outputMargin` bytes past it included, or written to the byte (`sequence`).
        var out = unsafe output
        let outputEnd = Int(bitPattern: output) &+ limit
        let fastEnd = outputEnd &- outputMargin
        let shift = UInt64(truncatingIfNeeded: 64 &- hashBits)
        let searchEnd = blockEnd &- searchMargin
        var anchor = blockStart
        var position = blockStart
        if position == 0, position < searchEnd {
            // The first position has nothing before it (and 0 stands for none below).
            let product = unsafe WordReads.load64(input, 0) &* multiplier
            unsafe table[Int(product &>> shift)] = entry(product, 0)
            position = 1
        }
        search: while position < searchEnd {
            var misses = 0
            var start = 0, candidate = 0
            while true {
                let bytes = unsafe WordReads.load64(input, position)
                let product0 = bytes &* multiplier, product1 = (bytes &>> 8) &* multiplier
                let product2 = (bytes &>> 16) &* multiplier, product3 = (bytes &>> 24) &* multiplier
                let bucket0 = Int(product0 &>> shift), bucket1 = Int(product1 &>> shift), bucket2 = Int(product2 &>> shift), bucket3 = Int(product3 &>> shift)
                let old0 = unsafe table[bucket0], old1 = unsafe table[bucket1], old2 = unsafe table[bucket2], old3 = unsafe table[bucket3]
                let new0 = entry(product0, position), new1 = entry(product1, position &+ 1)
                let new2 = entry(product2, position &+ 2), new3 = entry(product3, position &+ 3)
                unsafe table[bucket0] = new0
                unsafe table[bucket1] = new1
                unsafe table[bucket2] = new2
                unsafe table[bucket3] = new3
                // The first of the four whose entry has its tag, by selections: where it is can't be predicted.
                let is0 = (old0 ^ new0) < 1 &<< 16, is1 = (old1 ^ new1) < 1 &<< 16, is2 = (old2 ^ new2) < 1 &<< 16, is3 = (old3 ^ new3) < 1 &<< 16
                start = unpredictableSelect(is3, position &+ 3, 0)
                var found = old3
                start = unpredictableSelect(is2, position &+ 2, start)
                found = unpredictableSelect(is2, old2, found)
                start = unpredictableSelect(is1, position &+ 1, start)
                found = unpredictableSelect(is1, old1, found)
                start = unpredictableSelect(is0, position, start)
                found = unpredictableSelect(is0, old0, found)
                if start != 0 {
                    candidate = isShort ? Int(found & 0xFFFF) : start &- (start &- Int(found)) & 0xFFFF
                    // (A tag can be another word's, and an entry 65,536 bytes old reads as this position.)
                    if isShort || candidate != start, unsafe WordReads.load32(input, start) == WordReads.load32(input, candidate) { break }
                }
                // Further apart the longer nothing is found: data that doesn't compress is mostly skipped.
                misses &+= 1
                position &+= 4 &+ (misses &>> 4) &* 4
                if position >= searchEnd { break search }
            }

            // Forward to where the match ends: the first 20 bytes without a branch.
            let offset = start &- candidate
            let first = unsafe WordReads.load64(input, start &+ 4) ^ WordReads.load64(input, candidate &+ 4)
            let second = unsafe WordReads.load64(input, start &+ 12) ^ WordReads.load64(input, candidate &+ 12)
            let endsInFirst = first != 0
            let differing = unpredictableSelect(endsInFirst, Int(truncatingIfNeeded: first), Int(truncatingIfNeeded: second))
            position = start &+ differing.trailingZeroBitCount &>> 3 &+ unpredictableSelect(endsInFirst, 4, 12)
            if first | second == 0 {
                position = unsafe matchEnd(input, from: position, offset: offset, blockEnd: blockEnd)
            }
            // Back over the literals before it, up to 8.
            if candidate >= 8 {
                let before = unsafe WordReads.load64(input, start &- 8) ^ WordReads.load64(input, candidate &- 8)
                start &-= min(before.leadingZeroBitCount &>> 3, start &- anchor)
            }

            let literals = start &- anchor
            let length = position &- start &- 4
            if literals &+ (literals &+ length) &>> 7 <= fastEnd &- Int(bitPattern: out) {
                unsafe out.storeBytes(of: UInt8(truncatingIfNeeded: min(literals, 15) &<< 4 | min(length, 15)), as: UInt8.self)
                unsafe out += 1
                if literals >= 15 { unsafe out = writeLength(literals &- 15, to: out) }
                var copied = 0
                repeat {
                    unsafe LZCopy.copy16(out + copied, input + (anchor &+ copied))
                    copied &+= 16
                } while copied < literals
                unsafe out += literals
                unsafe out.storeBytes(of: UInt16(truncatingIfNeeded: offset).littleEndian, as: UInt16.self)
                unsafe out += 2
                if length >= 15 { unsafe out = writeLength(length &- 15, to: out) }
            } else {
                guard let next = unsafe sequence(input + anchor, literals: literals, offset: offset, length: length, to: out, outputEnd: outputEnd) else { return 0 }
                unsafe out = next
            }
            anchor = position
        }

        // What's left, as literals.
        let literals = blockEnd &- anchor
        guard 1 &+ lengthBytes(literals) &+ literals <= outputEnd &- Int(bitPattern: out) else { return 0 }
        unsafe out.storeBytes(of: UInt8(truncatingIfNeeded: min(literals, 15) &<< 4), as: UInt8.self)
        unsafe out += 1
        if literals >= 15 { unsafe out = writeLength(literals &- 15, to: out) }
        unsafe out.copyMemory(from: input + anchor, byteCount: literals)
        return unsafe out - output &+ literals
    }

    /// A position's entry: its low 16 bits, under 16 bits of its hash's product, below the ones that choose the bucket.
    @inline(__always)
    static func entry(_ product: UInt64, _ position: Int) -> UInt32 {
        UInt32(truncatingIfNeeded: product &>> 19) & 0xFFFF_0000 | UInt32(truncatingIfNeeded: position) & 0xFFFF
    }

    /// Where a match that holds up to `position` ends: at the first byte that differs from the one `offset` back, or where the block's last literals start.
    @inline(__always)
    static func matchEnd(_ input: UnsafeRawPointer, from start: Int, offset: Int, blockEnd: Int) -> Int {
        // Unsafe: loads from the input. Safe: each ends at `blockEnd` at the latest, checked first.
        var position = start
        while position <= blockEnd &- 8 {
            let differing = unsafe WordReads.load64(input, position) ^ WordReads.load64(input, position &- offset)
            if differing != 0 { return min(position &+ differing.trailingZeroBitCount &>> 3, blockEnd &- lastLiterals) }
            position &+= 8
        }
        let end = blockEnd &- lastLiterals
        while position < end, unsafe input.load(fromByteOffset: position, as: UInt8.self) == input.load(fromByteOffset: position &- offset, as: UInt8.self) {
            position &+= 1
        }
        return min(position, end)
    }

    /// The bytes that a length takes after the token.
    @inline(__always)
    static func lengthBytes(_ length: Int) -> Int {
        length < 15 ? 0 : (length &- 15) / 255 &+ 1
    }

    /// Writes what's left of a length after the token's 15: a 255 for each 255, and the rest.
    @inline(__always)
    static func writeLength(_ length: Int, to output: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        // Unsafe: byte stores. Safe: the callers checked the room for `lengthBytes`.
        var out = unsafe output
        var left = length
        while left >= 255 {
            unsafe out.storeBytes(of: 255, as: UInt8.self)
            unsafe out += 1
            left &-= 255
        }
        unsafe out.storeBytes(of: UInt8(truncatingIfNeeded: left), as: UInt8.self)
        return unsafe out + 1
    }

    /// Writes a sequence near the output's end, to the byte.
    ///
    /// - Returns: Where it ends, or `nil` if it doesn't fit.
    @inline(never)
    static func sequence(
        _ source: UnsafeRawPointer, literals: Int, offset: Int, length: Int, to output: UnsafeMutableRawPointer, outputEnd: Int
    ) -> UnsafeMutableRawPointer? {
        // Unsafe: stores to the output. Safe: the sequence's size is checked against what's left.
        guard 1 &+ lengthBytes(literals) &+ literals &+ 2 &+ lengthBytes(length) <= outputEnd &- Int(bitPattern: output) else { return nil }
        var out = unsafe output
        unsafe out.storeBytes(of: UInt8(truncatingIfNeeded: min(literals, 15) &<< 4 | min(length, 15)), as: UInt8.self)
        unsafe out += 1
        if literals >= 15 { unsafe out = writeLength(literals &- 15, to: out) }
        unsafe out.copyMemory(from: source, byteCount: literals)
        unsafe out += literals
        unsafe out.storeBytes(of: UInt16(truncatingIfNeeded: offset).littleEndian, as: UInt16.self)
        unsafe out += 2
        if length >= 15 { unsafe out = writeLength(length &- 15, to: out) }
        return unsafe out
    }
}
