public import Bytes

// The .xz container (the xz file format, version 1.2.1): streams of a header, blocks, an index, and a footer,
// optionally separated by stream padding. Each block has a header (its sizes and filter chain), compressed
// data, padding to 4 bytes, and a check of its uncompressed data. Only the LZMA2 filter alone is supported.

/// A stream footer (12 bytes): the CRC-32 of the next 6, the backward size (the index's size / 4 − 1, u32 LE), the
/// stream flags (a reserved zero byte, then the check type), and "YZ". The streaming decoder checks it against the
/// index and header, the block finder reads it to find an index, and the size estimate to find the last stream's.
struct XZStreamFooter {
    /// The index's size in bytes.
    let indexSize: Int
    /// The check type the flags name, to compare with the header's.
    let checkType: Int

    /// Reads and checks the footer at the start of `footer` (12 bytes or more).
    ///
    /// - Throws: ``BytesError/invalidValue`` for the wrong magic; ``BytesError/checksumMismatch`` for a wrong CRC;
    ///   ``BytesError/mismatch`` for a nonzero reserved flags byte.
    init(_ footer: RawSpan) throws(BytesError) {
        guard UInt16(littleEndian: footer.load(fromByteOffset: 10, as: UInt16.self)) == 0x5A59 else { throw .invalidValue } // "YZ"
        guard CRC32.checksum(footer.extracting(4..<10)) == UInt32(littleEndian: footer.load(fromByteOffset: 0, as: UInt32.self)) else {
            throw .checksumMismatch
        }
        guard footer.load(fromByteOffset: 8, as: UInt8.self) == 0 else { throw .mismatch }
        indexSize = (Int(UInt32(littleEndian: footer.load(fromByteOffset: 4, as: UInt32.self))) &+ 1) &* 4
        checkType = Int(footer.load(fromByteOffset: 9, as: UInt8.self))
    }
}

/// The `.xz` format's constants.
enum XZ {
    /// A stream header's magic bytes, FD 37 7A 58 5A 00, as a little-endian integer of six bytes.
    static var headerMagic: UInt64 { 0x5A_587A_37FD }
    /// A stream header's or footer's size.
    static var headerSize: Int { 12 }
    /// The LZMA2 filter's ID.
    static var lzma2Filter: UInt64 { 0x21 }

    /// The size of a check of type `type` (the stream flags' low 4 bits).
    static func checkSize(_ type: Int) -> Int {
        type == 0 ? 0 : 4 &<< ((type &- 1) / 3)
    }

    /// The dictionary size an LZMA2 filter's properties byte gives.
    ///
    /// - Throws: ``BytesError/unsupported`` for bits 6–7 set (reserved for future use, xz 5.3.1);
    ///   ``BytesError/invalidValue`` for a size code above 40.
    static func dictionarySize(_ byte: UInt8) throws(BytesError) -> Int {
        guard byte & 0xC0 == 0 else { throw .unsupported }
        guard byte <= 40 else { throw .invalidValue }
        if byte == 40 { return 0xFFFF_FFFF }
        return (2 | Int(byte) & 1) &<< (Int(byte) / 2 &+ 11)
    }

    /// Checks the stream header at the start of `header` (`headerSize` bytes or more): magic, flags, and the flags'
    /// CRC-32.
    ///
    /// - Returns: The check type.
    /// - Throws: ``BytesError/invalidValue`` for the wrong magic; ``BytesError/checksumMismatch`` for a wrong CRC;
    ///   ``BytesError/unsupported`` for reserved flags or a reserved check type (the format reserves them for later
    ///   versions: liblzma reports them as unsupported options too).
    static func streamHeader(_ header: RawSpan) throws(BytesError) -> Int {
        let magic = UInt64(UInt32(littleEndian: header.load(fromByteOffset: 0, as: UInt32.self)))
            | UInt64(UInt16(littleEndian: header.load(fromByteOffset: 4, as: UInt16.self))) &<< 32
        guard magic == headerMagic else { throw .invalidValue }
        let flags = header.extracting(6..<8)
        let checkType = Int(flags.load(fromByteOffset: 1, as: UInt8.self))
        // The CRC first: reserved bits in a damaged header are damage, not a later version.
        guard CRC32.checksum(flags) == UInt32(littleEndian: header.load(fromByteOffset: 8, as: UInt32.self)) else {
            throw .checksumMismatch
        }
        guard flags.load(fromByteOffset: 0, as: UInt8.self) == 0, checkType & 0xF0 == 0 else { throw .unsupported }
        switch checkType {
        case 0, 1, 4, 10: return checkType
        default: throw .unsupported // Reserved check types.
        }
    }

    /// Throws ``BytesError/invalidValue`` if `bytes`, fewer than a stream header's, already show they don't start
    /// one.
    static func checkHeaderPrefix(_ bytes: RawSpan) throws(BytesError) {
        for index in 0..<min(bytes.byteCount, 6)
            where bytes.load(fromByteOffset: index, as: UInt8.self) != UInt8(truncatingIfNeeded: headerMagic &>> UInt64(8 &* index)) {
            throw .invalidValue
        }
    }

    /// Checks the stream footer at the start of `footer` (`headerSize` bytes or more): its CRC-32, the backward size
    /// against the index's `indexSize`, the flags against the header's `checkType`, and "YZ".
    ///
    /// - Throws: ``BytesError/invalidValue`` for the wrong magic; ``BytesError/checksumMismatch`` for a wrong CRC;
    ///   ``BytesError/mismatch`` for a backward size or flags that differ from the index's and the header's.
    static func checkFooter(_ footer: RawSpan, indexSize: Int, checkType: Int) throws(BytesError) {
        let parsed = try XZStreamFooter(footer)
        guard parsed.indexSize == indexSize, parsed.checkType == checkType else { throw .mismatch }
    }

    /// The uncompressed size the last stream in `input` (a whole `.xz` file) records in its index, read back from the
    /// end: past stream padding, the footer's backward size to the index, and its records' uncompressed sizes summed
    /// (saturating). `nil` for anything that doesn't read as an index: an estimate for reserving, not a check (the
    /// decoder checks the index against the blocks).
    static func lastStreamSize(_ input: RawSpan) -> Int? {
        var end = input.byteCount
        while end >= 4 && input.load(fromByteOffset: end &- 4, as: UInt32.self) == 0 {
            end &-= 4
        }
        guard end >= 2 &* headerSize, let footer = try? XZStreamFooter(input.extracting((end &- headerSize)..<end)) else { return nil }
        let backwardSize = footer.indexSize
        guard backwardSize <= end &- 2 &* headerSize else { return nil }
        let indexStart = end &- headerSize &- backwardSize
        guard input.load(fromByteOffset: indexStart, as: UInt8.self) == 0 else { return nil }
        var cursor = XZCursor(input.extracting(indexStart..<(end &- headerSize)), position: 1)
        guard let records = try? cursor.integer(), records <= UInt64(backwardSize) else { return nil }
        var total: UInt64 = 0
        for _ in 0..<records {
            guard (try? cursor.integer()) != nil, let uncompressed = try? cursor.integer() else { return nil }
            total = total &+ uncompressed < total ? .max : total &+ uncompressed
        }
        return total > UInt64(Int.max) ? Int.max : Int(total)
    }

    /// What a block header says.
    struct BlockHeader {
        var compressedSize: Int?
        var uncompressedSize: Int?
        /// The LZMA2 filter's dictionary size.
        var dictionarySize: Int
    }

    /// Parses the block header of `headerSize` bytes at the start of `block`: its CRC-32, flags, sizes, and filter
    /// chain, which must be LZMA2 alone.
    ///
    /// - Throws: ``BytesError/checksumMismatch`` for a wrong CRC; ``BytesError/unsupported`` for reserved flags or a
    ///   filter chain other than LZMA2 alone (BCJ, delta, several filters: valid xz this decoder doesn't do);
    ///   ``BytesError/invalidValue`` for LZMA2's properties of another size, a bad size field, or nonzero padding;
    ///   ``BytesError/insufficientData`` for fields running past the header.
    static func blockHeader(_ block: RawSpan, headerSize: Int) throws(BytesError) -> BlockHeader {
        let fields = block.extracting(0..<(headerSize &- 4))
        let headerCRC = UInt32(littleEndian: block.load(fromByteOffset: headerSize &- 4, as: UInt32.self))
        guard CRC32.checksum(fields) == headerCRC else { throw .checksumMismatch }
        var cursor = XZCursor(fields, position: 1)
        let flags = try cursor.byte()
        guard flags & 0x3C == 0 else { throw .unsupported }
        var compressedSize: Int?
        var uncompressedSize: Int?
        if flags & 0x40 != 0 {
            let size = try cursor.integer()
            guard size > 0, size <= UInt64(Int.max) else { throw .invalidValue }
            compressedSize = Int(size)
        }
        if flags & 0x80 != 0 {
            let size = try cursor.integer()
            guard size <= UInt64(Int.max) else { throw .invalidValue }
            uncompressedSize = Int(size)
        }
        // One filter, LZMA2, whose one property byte is the dictionary size.
        guard flags & 3 == 0, try cursor.integer() == lzma2Filter else { throw .unsupported }
        guard try cursor.integer() == 1 else { throw .invalidValue }
        let dictionarySize = try dictionarySize(cursor.byte())
        while cursor.position < cursor.end {
            guard try cursor.byte() == 0 else { throw .invalidValue }
        }
        return BlockHeader(compressedSize: compressedSize, uncompressedSize: uncompressedSize, dictionarySize: dictionarySize)
    }
}

/// What a stream's blocks were, summarized as they're decoded and again as its index lists them, to compare
/// without keeping a list: the count, both sums, and a CRC of the records (as liblzma's `index_hash`).
struct XZIndexSummary: Equatable {
    var count = 0
    var unpaddedSum: UInt64 = 0
    var uncompressedSum: UInt64 = 0
    var crc = CRC32()

    mutating func add(unpadded: UInt64, uncompressed: UInt64) {
        count &+= 1
        unpaddedSum &+= unpadded
        uncompressedSum &+= uncompressed
        let record: InlineArray<2, UInt64> = [unpadded.littleEndian, uncompressed.littleEndian]
        crc.update(record.span.bytes)
    }
}

/// Reads the fields of a header or index: bytes and xz's variable-length integers, each checked against the end.
/// A failed read consumes nothing.
struct XZCursor: ~Copyable, ~Escapable {
    var reader: AlignedBytesReader

    /// A cursor over `bytes`, at `position` (at most `bytes.byteCount`).
    @_lifetime(copy bytes)
    init(_ bytes: RawSpan, position: Int = 0) {
        // Can't throw: every caller's position is inside the span it passes (the byte after an index indicator or
        // a header size, which it has just read).
        reader = try! AlignedBytesReader(bytes, atByteOffset: position)
    }

    /// The offset of the next field.
    var position: Int { reader.byteOffset }

    /// Where the fields end: the span's end.
    var end: Int { reader.byteOffset &+ reader.remainingByteCount }

    /// The next byte.
    @_lifetime(self: copy self)
    mutating func byte() throws(BytesError) -> UInt8 {
        try reader.read(UInt8.self)
    }

    /// A variable-length integer: up to 9 bytes, 7 bits each, least significant first, and minimal (no trailing
    /// zero byte): xz's multibyte integer, which is LEB128 with those limits.
    @_lifetime(self: copy self)
    mutating func integer() throws(BytesError) -> UInt64 {
        try reader.read(LEB128.self, maxByteCount: 9, requiringMinimal: true)
    }

    /// A little-endian 32-bit integer.
    @_lifetime(self: copy self)
    mutating func uint32() throws(BytesError) -> UInt32 {
        try reader.read(UInt32.self, as: Byte4.self, .littleEndian)
    }
}

extension LZMA2Decoder {
    // MARK: .xz

    /// Decodes a complete `.xz` file into `output`'s free capacity: one or more streams (with stream padding
    /// between them), each of any number of blocks.
    ///
    /// Stream headers, footers, block headers, and indexes are checked: their CRC-32s, each block's sizes
    /// against its header and the index, and the footer against the header. Blocks must use the LZMA2 filter
    /// alone. Checks of the uncompressed data are verified for CRC-32 and CRC-64; SHA-256 checks are skipped
    /// (read but not verified).
    ///
    /// - Parameters:
    ///   - input: The whole file, and nothing else.
    ///   - output: Where to append the decompressed bytes; it needs room for all of them.
    /// - Returns: The number of input bytes decoded: all of them.
    /// - Throws: ``BytesError/insufficientData`` for a truncated file; ``BytesError/insufficientCapacity`` if
    ///   the output doesn't fit; ``BytesError/checksumMismatch`` for a wrong CRC or check;
    ///   ``BytesError/mismatch`` for a size or index that disagrees with the blocks; ``BytesError/invalidValue`` for
    ///   corrupt data or trailing bytes that aren't a stream; ``BytesError/unsupported`` for a filter other than
    ///   LZMA2 alone (BCJ, delta, several), a reserved check type (any but none, CRC-32, CRC-64, SHA-256), or
    ///   reserved flags.
    package mutating func decompressAll(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> Int {
        guard input.byteCount > 0 else { throw .insufficientData }
        return try output.withFreeCapacity { span, written throws(BytesError) -> Int in
            try span.withUnsafeMutableBytes { outputBuffer throws(BytesError) -> Int in
                // Unsafe: the output's base address (a placeholder for an empty output, never written).
                written = try unsafe decodeXZ(
                    input,
                    output: (outputBuffer.baseAddress ?? UnsafeMutableRawPointer(bitPattern: 1)!).assumingMemoryBound(to: UInt8.self),
                    capacity: outputBuffer.count
                )
                return input.byteCount
            }
        }
    }

    /// Decodes every stream in `input` into `output`.
    ///
    /// - Returns: The bytes written.
    private mutating func decodeXZ(
        _ input: RawSpan, output: UnsafeMutablePointer<UInt8>, capacity: Int
    ) throws(BytesError) -> Int {
        var position = 0
        var end = 0
        let count = input.byteCount
        repeat {
            // Stream header: magic, flags, and the flags' CRC-32.
            guard count &- position >= XZ.headerSize else {
                // Too short for a header: a truncated one, or (as soon as its bytes show it) not one at all.
                try XZ.checkHeaderPrefix(input.extracting(droppingFirst: position))
                throw .insufficientData
            }
            let checkType = try XZ.streamHeader(input.extracting(droppingFirst: position))
            let checkSize = XZ.checkSize(checkType)
            position &+= XZ.headerSize

            // Blocks, up to the index's indicator (a 0 where a block header's size would be).
            var blocks = XZIndexSummary()
            while true {
                guard position < count else { throw .insufficientData }
                let sizeByte = Int(input.load(fromByteOffset: position, as: UInt8.self))
                if sizeByte == 0 { break }
                // Unsafe: the output's pointer, passed on to the block's decoder.
                let block = try unsafe decodeBlock(
                    input.extracting(droppingFirst: position), headerSize: (sizeByte &+ 1) &* 4, checkType: checkType,
                    checkSize: checkSize, output: output, start: end, capacity: capacity
                )
                position &+= block.consumed
                blocks.add(unpadded: UInt64(block.unpadded), uncompressed: UInt64(block.end &- end))
                end = block.end
            }

            // Index: the indicator, the record count, the records, padding to 4 bytes, and a CRC-32.
            let indexStart = position
            var cursor = XZCursor(input, position: position &+ 1)
            var listed = XZIndexSummary()
            let records = try cursor.integer()
            guard records == UInt64(blocks.count) else { throw .mismatch }
            for _ in 0..<blocks.count {
                let unpadded = try cursor.integer()
                let uncompressed = try cursor.integer()
                listed.add(unpadded: unpadded, uncompressed: uncompressed)
            }
            guard listed == blocks else { throw .mismatch }
            while (cursor.position &- indexStart) & 3 != 0 {
                guard try cursor.byte() == 0 else { throw .invalidValue }
            }
            let indexCRC = CRC32.checksum(input.extracting(indexStart..<cursor.position))
            guard try cursor.uint32() == indexCRC else { throw .checksumMismatch }
            let indexSize = cursor.position &- indexStart
            position = cursor.position

            // Stream footer: a CRC-32 of the backward size and flags, the backward size (the index's), the
            // flags (the header's), and "YZ".
            guard count &- position >= XZ.headerSize else { throw .insufficientData }
            try XZ.checkFooter(input.extracting(droppingFirst: position), indexSize: indexSize, checkType: checkType)
            position &+= XZ.headerSize

            // Stream padding: zeros, a multiple of 4 bytes.
            while count &- position >= 4, input.load(fromByteOffset: position, as: UInt32.self) == 0 {
                position &+= 4
            }
            if position < count && count &- position < 4 {
                throw .invalidValue // Padding that isn't a multiple of 4, or garbage.
            }
        } while position < count
        return end
    }

    /// Decodes the block at the start of `block` (the input to its end) into `output` from `start`.
    ///
    /// - Returns: The block's size in the input (header to check), its unpadded size, and the output's end.
    mutating func decodeBlock(
        _ block: RawSpan, headerSize: Int, checkType: Int, checkSize: Int,
        output: UnsafeMutablePointer<UInt8>, start: Int, capacity: Int
    ) throws(BytesError) -> (consumed: Int, unpadded: Int, end: Int) {
        let count = block.byteCount
        guard headerSize <= count else { throw .insufficientData }
        let header = try XZ.blockHeader(block, headerSize: headerSize)
        let compressedSize = header.compressedSize
        let uncompressedSize = header.uncompressedSize
        let dictionarySize = header.dictionarySize

        // The data.
        let dataStart = headerSize
        var available = count &- dataStart
        if let compressedSize {
            guard compressedSize <= available else { throw .insufficientData }
            available = compressedSize
        }
        if let uncompressedSize, uncompressedSize > capacity &- start { throw .insufficientCapacity }
        // Unsafe: the output's pointer, passed on to the decoder.
        let (compressed, end) = try unsafe decodeLZMA2(
            block.extracting(dataStart..<(dataStart &+ available)), output: output, start: start, capacity: capacity,
            dictionarySize: dictionarySize
        )
        if let compressedSize, compressed != compressedSize { throw .mismatch }
        if let uncompressedSize, end &- start != uncompressedSize { throw .mismatch }

        // Padding to 4 bytes, then the check.
        var position = dataStart &+ compressed
        while position & 3 != 0 {
            guard position < count else { throw .insufficientData }
            guard block.load(fromByteOffset: position, as: UInt8.self) == 0 else { throw .invalidValue }
            position &+= 1
        }
        guard checkSize <= count &- position else { throw .insufficientData }
        // Unsafe: a span over the block's output. Safe: the decoder wrote `start..<end`, within the output.
        let content = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: output + start, count: end &- start))
        switch checkType {
        case 1:
            let expected = UInt32(littleEndian: block.load(fromByteOffset: position, as: UInt32.self))
            guard CRC32.checksum(content) == expected else { throw .checksumMismatch }
        case 4:
            let expected = UInt64(littleEndian: block.load(fromByteOffset: position, as: UInt64.self))
            guard CRC64.checksum(content) == expected else { throw .checksumMismatch }
        default:
            break // None, or SHA-256: not verified.
        }
        return (position &+ checkSize, dataStart &+ compressed &+ checkSize, end)
    }
}
