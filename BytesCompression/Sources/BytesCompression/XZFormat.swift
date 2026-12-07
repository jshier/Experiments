public import Bytes

// The .xz container (the xz file format, version 1.2.1): streams of a header, blocks, an index, and a footer,
// optionally separated by stream padding. Each block has a header (its sizes and filter chain), compressed
// data, padding to 4 bytes, and a check of its uncompressed data. Only the LZMA2 filter alone is supported.
//
// Headers, indexes, and footers are read with a `LittleEndianBytesReader` and the few reads the format adds (its
// variable-length integers, index records, and zero padding), in the extension at the end.

/// A stream's check of each block's uncompressed data: the stream flags' check type, of those the format defines.
/// (The others are reserved: a stream naming one is refused as unsupported.)
package enum XZCheck: UInt8, Sendable {
    case none = 0
    case crc32 = 1
    case crc64 = 4
    case sha256 = 10

    /// The check's size in bytes, after each block's padding.
    var size: Int { self == .none ? 0 : 4 &<< ((Int(rawValue) &- 1) / 3) }
}

/// A stream footer (12 bytes): the CRC-32 of the next 6, the backward size (the index's size / 4 − 1, u32 LE), the
/// stream flags (a reserved zero byte, then the check type), and "YZ". The streaming decoder checks it against the
/// index and header, the block finder reads it to find an index, and the size estimate to find the last stream's.
struct XZStreamFooter {
    /// The index's size in bytes.
    let indexSize: Int
    /// The flags' check type byte, to compare with the header's.
    let checkType: UInt8

    /// Reads and checks the footer at the start of `footer` (12 bytes or more).
    ///
    /// - Throws: ``BytesError/invalidValue`` for the wrong magic; ``BytesError/checksumMismatch`` for a wrong CRC;
    ///   ``BytesError/mismatch`` for a nonzero reserved flags byte.
    init(_ footer: RawSpan) throws(BytesError) {
        var reader = LittleEndianBytesReader(footer)
        let crc = try reader.read(UInt32.self)
        let start = reader.position
        let backwardSize = try reader.read(UInt32.self)
        let reserved = try reader.read(Byte.self)
        checkType = try reader.read(UInt8.self)
        // The CRC precedes the bytes it covers, so it's compared by hand, after the magic.
        let covered = reader.bytes(since: start)
        try XZ.expect(XZ.footerMagic, &reader)
        guard CRC32.checksum(covered) == crc else { throw .checksumMismatch }
        guard reserved == 0 else { throw .mismatch }
        indexSize = (Int(backwardSize) &+ 1) &* 4
    }
}

/// The `.xz` format's constants.
enum XZ {
    /// A stream header's magic bytes.
    static var headerMagic: Byte6 { 0xFD_37_7A_58_5A_00 }
    /// A stream footer's magic bytes, "YZ".
    static var footerMagic: Byte2 { 0x59_5A }
    /// A stream header's or footer's size.
    static var headerSize: Int { 12 }
    /// The LZMA2 filter's ID.
    static var lzma2Filter: UInt64 { 0x21 }

    /// A stream's flags (2 bytes): a reserved zero byte, then this.
    enum StreamFlags {
        static var checkType: BitField<Int> { BitField(bits: 0...3) }
        static var reserved: BitField<Int> { BitField(bits: 4...7) }
    }

    /// A block header's flags byte.
    enum BlockFlags {
        /// The number of filters, minus one.
        static var filterCount: BitField<Int> { BitField(bits: 0...1) }
        static var reserved: BitField<Int> { BitField(bits: 2...5) }
        static var hasCompressedSize: BitFlag { BitFlag(bit: 6) }
        static var hasUncompressedSize: BitFlag { BitFlag(bit: 7) }
    }

    /// The LZMA2 filter's properties byte.
    enum LZMA2PropertiesByte {
        /// The dictionary size's code, 0 through 40.
        static var dictionarySize: BitField<Int> { BitField(bits: 0...5) }
        /// Reserved for future use (xz 5.3.1).
        static var reserved: BitField<Int> { BitField(bits: 6...7) }
    }

    /// Consumes `magic` from `reader`, throwing ``BytesError/invalidValue`` (not reading as the format) for other bytes.
    @_lifetime(reader: copy reader)
    static func expect<T: ByteGroup>(_ magic: T, _ reader: inout LittleEndianBytesReader) throws(BytesError) {
        do throws(BytesError) {
            try reader.expect(magic)
        } catch {
            throw error == .mismatch ? .invalidValue : error
        }
    }

    /// The dictionary size an LZMA2 filter's properties byte gives.
    ///
    /// - Throws: ``BytesError/unsupported`` for bits 6–7 set (reserved for future use, xz 5.3.1);
    ///   ``BytesError/invalidValue`` for a size code above 40.
    static func dictionarySize(_ byte: Byte) throws(BytesError) -> Int {
        guard byte.isZero(LZMA2PropertiesByte.reserved) else { throw .unsupported }
        let code = byte[LZMA2PropertiesByte.dictionarySize]
        guard code <= 40 else { throw .invalidValue }
        if code == 40 { return 0xFFFF_FFFF }
        return (2 | code & 1) &<< (code / 2 &+ 11)
    }

    /// Checks the stream header at the start of `header` (`headerSize` bytes or more): magic, flags, and the flags'
    /// CRC-32.
    ///
    /// - Returns: The check.
    /// - Throws: ``BytesError/invalidValue`` for the wrong magic; ``BytesError/checksumMismatch`` for a wrong CRC;
    ///   ``BytesError/unsupported`` for reserved flags or a reserved check type (the format reserves them for later
    ///   versions: liblzma reports them as unsupported options too).
    static func streamHeader(_ header: RawSpan) throws(BytesError) -> XZCheck {
        var reader = LittleEndianBytesReader(header)
        try expect(headerMagic, &reader)
        let start = reader.position
        let reserved = try reader.read(Byte.self)
        let flags = try reader.read(Byte.self)
        // The CRC first: reserved bits in a damaged header are damage, not a later version.
        let crc = try reader.peek(UInt32.self)
        try reader.expectChecksum(CRC32.self, since: start, equals: crc)
        guard reserved == 0, flags.isZero(StreamFlags.reserved),
              let check = XZCheck(rawValue: UInt8(flags[StreamFlags.checkType]))
        else { throw .unsupported } // Reserved flags or check types.
        return check
    }

    /// Throws ``BytesError/invalidValue`` if `bytes`, fewer than a stream header's, already show they don't start
    /// one.
    static func checkHeaderPrefix(_ bytes: RawSpan) throws(BytesError) {
        var reader = LittleEndianBytesReader(bytes)
        do throws(BytesError) {
            _ = try reader.expectIfComplete(headerMagic)
        } catch {
            throw .invalidValue
        }
    }

    /// Checks the stream footer at the start of `footer` (`headerSize` bytes or more): its CRC-32, the backward size
    /// against the index's `indexSize`, the flags against the header's `check`, and "YZ".
    ///
    /// - Throws: ``BytesError/invalidValue`` for the wrong magic; ``BytesError/checksumMismatch`` for a wrong CRC;
    ///   ``BytesError/mismatch`` for a backward size or flags that differ from the index's and the header's.
    static func checkFooter(_ footer: RawSpan, indexSize: Int, check: XZCheck) throws(BytesError) {
        let parsed = try XZStreamFooter(footer)
        guard parsed.indexSize == indexSize, parsed.checkType == check.rawValue else { throw .mismatch }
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
        var index = LittleEndianBytesReader(input.extracting(indexStart..<(end &- headerSize)))
        guard (try? index.expect(0 as Byte)) != nil, let records = try? index.readXZInteger(), records <= UInt64(backwardSize) else {
            return nil
        }
        var total: UInt64 = 0
        for _ in 0..<records {
            guard let record = try? index.readXZIndexRecord() else { return nil }
            total = total &+ record.uncompressed < total ? .max : total &+ record.uncompressed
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
        var reader = LittleEndianBytesReader(block)
        let start = reader.position
        // The size byte, the fields, and the padding: everything the CRC covers.
        var fields = try reader.readSection(byteCount: headerSize &- 4)
        let crc = try reader.peek(UInt32.self)
        try reader.expectChecksum(CRC32.self, since: start, equals: crc)
        try fields.skip(byteCount: 1) // The size byte.
        let flags = try fields.read(Byte.self)
        guard flags.isZero(BlockFlags.reserved) else { throw .unsupported }
        var compressedSize: Int?
        var uncompressedSize: Int?
        if flags[BlockFlags.hasCompressedSize] {
            let size = try fields.readXZInteger()
            guard size > 0, size <= UInt64(Int.max) else { throw .invalidValue }
            compressedSize = Int(size)
        }
        if flags[BlockFlags.hasUncompressedSize] {
            let size = try fields.readXZInteger()
            guard size <= UInt64(Int.max) else { throw .invalidValue }
            uncompressedSize = Int(size)
        }
        // One filter, LZMA2, whose one property byte is the dictionary size.
        guard flags[BlockFlags.filterCount] == 0, try fields.readXZInteger() == lzma2Filter else { throw .unsupported }
        guard try fields.readXZInteger() == 1 else { throw .invalidValue }
        let dictionarySize = try dictionarySize(fields.read(Byte.self))
        try fields.readXZPadding(byteCount: fields.remainingByteCount)
        return BlockHeader(compressedSize: compressedSize, uncompressedSize: uncompressedSize, dictionarySize: dictionarySize)
    }
}

/// An index record: a block's unpadded size (header, compressed data, and check) and uncompressed size.
struct XZIndexRecord: Equatable {
    var unpadded: UInt64
    var uncompressed: UInt64
}

/// What a stream's blocks were, summarized as they're decoded and again as its index lists them, to compare
/// without keeping a list: the count, both sums, and a CRC of the records (as liblzma's `index_hash`).
struct XZIndexSummary: Equatable {
    var count = 0
    var unpaddedSum: UInt64 = 0
    var uncompressedSum: UInt64 = 0
    var crc = CRC32()

    mutating func add(_ record: XZIndexRecord) {
        count &+= 1
        unpaddedSum &+= record.unpadded
        uncompressedSum &+= record.uncompressed
        let values: InlineArray<2, UInt64> = [record.unpadded.littleEndian, record.uncompressed.littleEndian]
        crc.update(values.span.bytes)
    }
}

/// The fields `.xz` adds to little-endian reading: its variable-length integers, index records, and zero padding.
/// Each read consumes nothing when it throws.
extension LittleEndianBytesReader {
    /// A variable-length integer: up to 9 bytes, 7 bits each, least significant first, and minimal (no trailing
    /// zero byte): xz's multibyte integer, which is LEB128 with those limits.
    @_lifetime(self: copy self)
    mutating func readXZInteger() throws(BytesError) -> UInt64 {
        try read(.leb128(maxByteCount: 9, requiringMinimal: true))
    }

    /// An index record: two integers, the unpadded size and the uncompressed size.
    @_lifetime(self: copy self)
    mutating func readXZIndexRecord() throws(BytesError) -> XZIndexRecord {
        try atomically { reader throws(BytesError) -> XZIndexRecord in
            try XZIndexRecord(unpadded: reader.readXZInteger(), uncompressed: reader.readXZInteger())
        }
    }

    /// `byteCount` bytes of padding, which must be zeros.
    ///
    /// - Throws: ``BytesError/invalidValue`` for a byte that isn't zero, among those there;
    ///   ``BytesError/insufficientData`` if the data ends first.
    @_lifetime(self: copy self)
    mutating func readXZPadding(byteCount: Int) throws(BytesError) {
        let padding = remainingBytes.extracting(first: min(byteCount, remainingByteCount))
        for index in 0..<padding.byteCount where padding.load(fromByteOffset: index, as: UInt8.self) != 0 {
            throw .invalidValue
        }
        try skip(byteCount: byteCount)
    }

    /// An index after its indicator (at `start`, this reader's position of the indicator byte), checked against what
    /// the blocks were: the record count, the records, zero padding to 4 bytes, and the CRC-32 of all of it.
    ///
    /// - Throws: ``BytesError/mismatch`` for records that differ from `blocks`; ``BytesError/invalidValue`` for
    ///   nonzero padding; ``BytesError/checksumMismatch`` for a wrong CRC; ``BytesError/insufficientData`` if the
    ///   index runs past the end.
    @_lifetime(self: copy self)
    mutating func readXZIndex(from start: Position, matching blocks: XZIndexSummary) throws(BytesError) {
        guard try readXZInteger() == UInt64(blocks.count) else { throw .mismatch }
        var listed = XZIndexSummary()
        for _ in 0..<blocks.count {
            try listed.add(readXZIndexRecord())
        }
        guard listed == blocks else { throw .mismatch }
        try readXZPadding(byteCount: (start.byteOffset &- byteOffset) & 3)
        let crc = try peek(UInt32.self)
        try expectChecksum(CRC32.self, since: start, equals: crc)
        try skip(byteCount: 4)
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
            let check = try XZ.streamHeader(input.extracting(droppingFirst: position))
            position &+= XZ.headerSize

            // Blocks, up to the index's indicator (a 0 where a block header's size would be).
            var blocks = XZIndexSummary()
            while true {
                guard position < count else { throw .insufficientData }
                let sizeByte = Int(input.load(fromByteOffset: position, as: UInt8.self))
                if sizeByte == 0 { break }
                // Unsafe: the output's pointer, passed on to the block's decoder.
                let block = try unsafe decodeBlock(
                    input.extracting(droppingFirst: position), headerSize: (sizeByte &+ 1) &* 4, check: check,
                    output: output, start: end, capacity: capacity
                )
                position &+= block.consumed
                blocks.add(XZIndexRecord(unpadded: UInt64(block.unpadded), uncompressed: UInt64(block.end &- end)))
                end = block.end
            }

            // Index: the indicator, the record count, the records, padding to 4 bytes, and a CRC-32.
            var index = try LittleEndianBytesReader(input, atByteOffset: position)
            let indexStart = index.position
            try index.skip(byteCount: 1) // The indicator.
            try index.readXZIndex(from: indexStart, matching: blocks)
            let indexSize = index.byteOffset &- position
            position = index.byteOffset

            // Stream footer: a CRC-32 of the backward size and flags, the backward size (the index's), the
            // flags (the header's), and "YZ".
            guard count &- position >= XZ.headerSize else { throw .insufficientData }
            try XZ.checkFooter(input.extracting(droppingFirst: position), indexSize: indexSize, check: check)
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
        _ block: RawSpan, headerSize: Int, check: XZCheck,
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
        var reader = try LittleEndianBytesReader(block, atByteOffset: dataStart &+ compressed)
        try reader.readXZPadding(byteCount: (0 &- reader.byteOffset) & 3)
        guard check.size <= reader.remainingByteCount else { throw .insufficientData }
        // Unsafe: a span over the block's output. Safe: the decoder wrote `start..<end`, within the output.
        let content = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: output + start, count: end &- start))
        switch check {
        case .crc32:
            guard try CRC32.checksum(content) == reader.peek(UInt32.self) else { throw .checksumMismatch }
        case .crc64:
            guard try CRC64.checksum(content) == reader.peek(UInt64.self) else { throw .checksumMismatch }
        case .none, .sha256:
            break // Not verified.
        }
        return (reader.byteOffset &+ check.size, dataStart &+ compressed &+ check.size, end)
    }
}
