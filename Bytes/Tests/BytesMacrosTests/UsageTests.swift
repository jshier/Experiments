import BytesMacros
import Testing

enum QualityOfService: UInt8 { case atMostOnce, atLeastOnce, exactlyOnce }

@BitFields(Byte.self, reserved: 0...0)
struct ConnectFlags: Equatable {
    @Flag(bit: 7) var userName: Bool
    @Flag(bit: 6) var password: Bool
    @Flag(bit: 5) var willRetain: Bool
    @Field(bits: 3...4) var willQoS: QualityOfService
    @Flag(bit: 2) var will: Bool
    @Flag(bit: 1) var cleanStart: Bool
}

@BitFields(UInt16.self, .littleEndian)
struct DOSDate: Equatable {
    @Field(bits: 9...15) var yearsSince1980: Int
    @Field(bits: 5...8) var month: Int
    @Field(bits: 0...4) var day: Int
}

@BitFields(Byte.self)
struct Specification: Equatable {
    @Field(bitsFromMostSignificant: 0...1) var version: Crumb
    @Flag(bitFromMostSignificant: 2) var marker: Bool
    @Field(bitsFromMostSignificant: 3...7) var length: UInt8
}

enum CompressionMethod: UInt16 { case stored = 0, deflate = 8 }

@BinaryRecord(.littleEndian)
struct Header: Equatable {
    @Field(Byte4.self, expecting: 0x0403_4B50) var signature: UInt32
    @Field(Byte2.self) var version: Int
    @Field(Byte2.self) var method: CompressionMethod
    var date: DOSDate
    @Field(Byte4.self) var offset: Int32
    @Field(Byte3.self) var length: UInt32
}

enum ColorType: UInt8 { case grayscale = 0, truecolor = 2, indexed = 3 }

/// One-byte fields, padding, and reserved bytes: a PNG `IHDR`-like record.
@BinaryRecord(.bigEndian)
struct ImageHeader: Equatable {
    @Field(Byte4.self) var width: Int
    @Field(Byte4.self) var height: Int
    @Field(Byte.self) var bitDepth: UInt8
    @Field(Byte.self) var colorType: ColorType
    @Field(Byte.self, expecting: 1) var version: Int
    @Field(Byte.self) var offset: Int16
    var unused: Padding<2>
    var reserved: Reserved<3>
}

/// Gaps longer than any byte group: a resource-fork-like header.
@BinaryRecord(.bigEndian)
struct GappedHeader: Equatable {
    @Field(Byte2.self) var first: Int
    var unused: Padding<20>
    var reserved: Reserved<12>
    @Field(Byte.self) var last: Int
}

/// Flags in the cursor's byte order.
@BitFields(UInt16.self)
struct SegmentFlags: Equatable {
    @Flag(bit: 15) var executable: Bool
    @Field(bits: 0...3) var kind: Int
}

/// A record in the cursor's byte order, with a nested one.
@BinaryRecord
struct Segment: Equatable {
    @Field(Byte4.self, expecting: 0x5345_474D) var magic: UInt32
    @Field(Byte2.self) var type: CompressionMethod
    var flags: SegmentFlags
    @Field(Byte8.self) var offset: UInt64
    @Field(Byte3.self) var delta: Int32
    @Field(Byte.self) var count: Int
}

@BinaryRecord
struct SegmentPair: Equatable {
    var first: Segment
    var second: Segment
}

/// Each spelling of a magic: ASCII with an escape, bytes, a number in the record's order, one byte.
@BinaryRecord(.littleEndian)
struct Magics: Equatable {
    @Magic(ascii: "ustar\0") var tar: Magic
    @Magic(bytes: 0x1F, 0x8B) var gzip: Magic
    @Field(Byte2.self) var size: Int
    @Magic(Byte4.self, 0x0403_4B50) var zip: Magic
    @Magic(bytes: 0x7F) var one: Magic
}

enum Variant: Int { case newc, crc }

/// One-of on each kind of property.
@BinaryRecord(.bigEndian)
struct Alternatives: Equatable {
    @Magic(oneOf: "AA01", "YAA1") var any: Magic
    @Magic(oneOf: "070701", "070702") var variant: Variant
    @Magic(oneOf: "ab", "cd", "ef") var index: Int
}

/// Bytes as magics in a record read in the cursor's order: the same bytes from either cursor.
@BinaryRecord
struct OrderedMagic: Equatable {
    @Magic(ascii: "ELF") var magic: Magic
    @Field(Byte2.self) var type: Int
}

/// Numbers in ASCII digits after a magic: a cpio (odc)-like head, then a newc-like field.
@BinaryRecord(.littleEndian)
struct DigitFields: Equatable {
    @Magic(ascii: "070707") var magic: Magic
    @Field(octal: 6) var mode: Int
    @Field(octal: 11) var size: UInt64
    @Field(hex: 8) var inode: UInt32
    @Field(Byte.self) var flag: UInt8
}

@Suite struct DigitFieldTests {
    @Test func roundTripsAndRejectsEveryBadDigit() throws {
        let value = DigitFields(mode: 0o100644, size: 0o765_4321_0765, inode: 0xDEAD_BEEF, flag: 9)
        #expect(DigitFields.byteCount == 32)
        let bytes = try [UInt8](byteCapacity: DigitFields.byteCount) { (writer) throws(BytesError) in try writer.write(value) }
        #expect(bytes == Array(("070707" + "100644" + "76543210765" + "deadbeef").utf8) + [9])
        var reader = AlignedBytesReader(bytes.span)
        #expect(try reader.read(DigitFields.self) == value)
        // Uppercase hex reads too.
        var upper = bytes
        for index in 23..<31 where upper[index] >= 0x61 {
            upper[index] -= 0x20
        }
        var upperReader = AlignedBytesReader(upper.span)
        #expect(try upperReader.read(DigitFields.self) == value)
        // A non-digit anywhere in the numbers: `invalidValue`, nothing consumed; in the magic, `mismatch`.
        for index in 0..<31 {
            var changed = bytes
            changed[index] = index < 23 ? 0x38 : 0x67 // "8" isn't octal, "g" isn't hex.
            var changedReader = AlignedBytesReader(changed.span)
            #expect(throws: index < 6 ? BytesError.mismatch : .invalidValue, "\(index)") { _ = try changedReader.read(DigitFields.self) }
            #expect(changedReader.byteOffset == 0)
        }
        // A value with more digits than its field isn't written.
        #expect(throws: BytesError.invalidValue) {
            _ = try [UInt8](byteCapacity: 32) { (writer) throws(BytesError) in
                try writer.write(DigitFields(mode: 0o1000000, size: 0, inode: 0, flag: 0))
            }
        }
    }
}

/// The record's byte order as a constant rather than a literal: an integer magic follows it (review finding 1: the
/// order was read from the attribute's text, and a constant came out big-endian).
let fileOrder: ByteOrder = .littleEndian

@BinaryRecord(fileOrder)
struct OrderByConstant: Equatable {
    @Magic(Byte4.self, 0x0403_4B50) var signature: Magic
    @Field(Byte2.self) var size: Int
}

/// A big-endian 8-byte number (PNG's signature, above `Int.max`), and magics of odd widths.
@BinaryRecord(.bigEndian)
struct WideMagics: Equatable {
    @Magic(Byte8.self, 0x8950_4E47_0D0A_1A0A) var png: Magic
    @Magic(bytes: 1, 2, 3) var three: Magic
    @Magic(ascii: "abcde") var five: Magic
    @Magic(oneOf: "1234567", "7654321") var seven: Int
    @Magic(ascii: "123456789") var nine: Magic
    @Magic(bytes: 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16) var sixteen: Magic
}

/// Properties named as the generated code's parameters and locals once were (review finding 2: these didn't compile).
@BinaryRecord(.littleEndian)
struct Collisions: Equatable {
    @Magic(oneOf: "ab", "cd") var record: Int
    @Field(Byte2.self) var writer: Int
    @Field(Byte.self, expecting: 7) var reader: Int
    @Magic(oneOf: "ef", "gh") var kind: Int
    @Field(Byte.self) var kindIndex: UInt8
    @Field(Byte.self) var start: UInt8
}

/// A record in the cursor's order with every new kind of field, written by both cursors.
@BinaryRecord
struct OrderedEverything: Equatable {
    @Magic(ascii: "EV") var magic: Magic
    @Magic(oneOf: "ab", "cd") var variant: Int
    @Field(octal: 3) var mode: Int
    @Field(hex: 4) var code: Int
    @Field(Byte2.self) var number: Int
}

@Suite struct MagicReviewTests {
    @Test func integerMagicsFollowTheRecordsOrder() throws {
        let bytes = try [UInt8](byteCapacity: 6) { (writer) throws(BytesError) in try writer.write(OrderByConstant(size: 1)) }
        #expect(bytes == [0x50, 0x4B, 0x03, 0x04, 1, 0])
        var reader = AlignedBytesReader(bytes.span)
        #expect(try reader.read(OrderByConstant.self) == OrderByConstant(size: 1))

        let wide = WideMagics(seven: 1)
        #expect(WideMagics.byteCount == 8 + 3 + 5 + 7 + 9 + 16)
        let written = try [UInt8](byteCapacity: WideMagics.byteCount) { (writer) throws(BytesError) in try writer.write(wide) }
        #expect(Array(written.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        #expect(Array(written[8..<16]) == [1, 2, 3] + Array("abcde".utf8))
        #expect(Array(written[16..<32]) == Array("7654321123456789".utf8))
        #expect(Array(written[32...]) == Array(1...16))
        var wideReader = AlignedBytesReader(written.span)
        #expect(try wideReader.read(WideMagics.self) == wide)
    }

    @Test func propertyNamesDontCollide() throws {
        let value = Collisions(record: 1, writer: 0x0102, kind: 0, kindIndex: 9, start: 4)
        let bytes = try [UInt8](byteCapacity: Collisions.byteCount) { (writer) throws(BytesError) in try writer.write(value) }
        #expect(bytes == Array("cd".utf8) + [2, 1, 7] + Array("ef".utf8) + [9, 4])
        var reader = AlignedBytesReader(bytes.span)
        #expect(try reader.read(Collisions.self) == value)
    }

    @Test func cursorOrderRecordsWriteInEitherOrder() throws {
        let value = OrderedEverything(variant: 1, mode: 0o755, code: 0xBEEF, number: 0x0102)
        let big = try [UInt8](byteCapacity: OrderedEverything.byteCount, mode: BigEndianBytes.self) { (writer) throws(BytesError) in
            try writer.write(value)
        }
        let little = try [UInt8](byteCapacity: OrderedEverything.byteCount, mode: LittleEndianBytes.self) { (writer) throws(BytesError) in
            try writer.write(value)
        }
        // Magics and digits in memory order either way; the binary number in each cursor's.
        #expect(big == Array("EVcd755beef".utf8) + [1, 2])
        #expect(little == Array("EVcd755beef".utf8) + [2, 1])
        var bigReader = BigEndianBytesReader(big.span)
        var littleReader = LittleEndianBytesReader(little.span)
        #expect(try bigReader.read(OrderedEverything.self) == value)
        #expect(try littleReader.read(OrderedEverything.self) == value)
    }
}

@Suite struct MagicTests {
    @Test func everySpellingRoundTrips() throws {
        #expect(Magics.byteCount == 15)
        let bytes = try [UInt8](byteCapacity: Magics.byteCount) { (writer) throws(BytesError) in try writer.write(Magics(size: 0x0102)) }
        #expect(bytes == Array("ustar".utf8) + [0, 0x1F, 0x8B, 0x02, 0x01, 0x50, 0x4B, 0x03, 0x04, 0x7F])
        var reader = AlignedBytesReader(bytes.span)
        #expect(try reader.read(Magics.self) == Magics(size: 0x0102))
        #expect(reader.isAtEnd == true)
    }

    /// Any byte of any magic changed throws at its compare, consuming nothing; the size field's bytes don't matter.
    @Test func everyMagicByteIsChecked() throws {
        let bytes = try [UInt8](byteCapacity: Magics.byteCount) { (writer) throws(BytesError) in try writer.write(Magics(size: 7)) }
        for index in bytes.indices {
            for flip: UInt8 in [0x01, 0x80, 0xFF] {
                var changed = bytes
                changed[index] ^= flip
                var reader = AlignedBytesReader(changed.span)
                if (8...9).contains(index) {
                    #expect(try reader.read(Magics.self).size == 7 ^ (index == 8 ? Int(flip) : Int(flip) << 8))
                } else {
                    #expect(throws: BytesError.mismatch, "\(index) ^ \(flip)") { _ = try reader.read(Magics.self) }
                    #expect(reader.byteOffset == 0)
                }
            }
        }
        // Every truncation: not enough bytes, nothing consumed.
        for count in 0..<bytes.count {
            var reader = AlignedBytesReader(bytes.span.bytes.extracting(0..<count))
            #expect(throws: BytesError.insufficientData) { _ = try reader.read(Magics.self) }
            #expect(reader.byteOffset == 0)
        }
    }

    @Test func oneOfEachAlternative() throws {
        #expect(Alternatives.byteCount == 12)
        for (any, variant, index) in [("AA01", Variant.newc, 0), ("YAA1", .crc, 2), ("AA01", .crc, 1)] {
            let bytes = Array((any + (variant == .newc ? "070701" : "070702") + ["ab", "cd", "ef"][index]).utf8)
            var reader = AlignedBytesReader(bytes.span)
            let parsed = try reader.read(Alternatives.self)
            #expect(parsed == Alternatives(variant: variant, index: index))
            // Written back as the alternative read, except a `Magic`'s: the first.
            let written = try [UInt8](byteCapacity: 12) { (writer) throws(BytesError) in try writer.write(parsed) }
            #expect(written == Array(("AA01" + (variant == .newc ? "070701" : "070702") + ["ab", "cd", "ef"][index]).utf8))
        }
        for bad in ["AA02070701ab", "AA01070703ab", "AA01070701ac", "aa01070701ab"] {
            var reader = AlignedBytesReader(Array(bad.utf8).span)
            #expect(throws: BytesError.mismatch, "\(bad)") { _ = try reader.read(Alternatives.self) }
            #expect(reader.byteOffset == 0)
        }
        // An index with no alternative isn't written.
        #expect(throws: BytesError.invalidValue) {
            _ = try [UInt8](byteCapacity: 12) { (writer) throws(BytesError) in try writer.write(Alternatives(variant: .newc, index: 3)) }
        }
    }

    @Test func bytesAreTheSameFromEitherCursor() throws {
        let big = Array("ELF".utf8) + [0, 2]
        var bigReader = BigEndianBytesReader(big.span)
        #expect(try bigReader.read(OrderedMagic.self) == OrderedMagic(type: 2))
        let little = Array("ELF".utf8) + [2, 0]
        var littleReader = LittleEndianBytesReader(little.span)
        #expect(try littleReader.read(OrderedMagic.self) == OrderedMagic(type: 2))
        var wrong = LittleEndianBytesReader(Array("FLE\u{2}\u{0}".utf8).span)
        #expect(throws: BytesError.mismatch) { _ = try wrong.read(OrderedMagic.self) }
    }
}

@Suite struct UsageTests {
    @Test func oneByteFieldsPaddingAndReservedBytes() throws {
        let header = ImageHeader(width: 640, height: 480, bitDepth: 8, colorType: .truecolor, offset: -3)
        #expect(ImageHeader.byteCount == 17)
        let bytes = try [UInt8](byteCapacity: ImageHeader.byteCount) { (writer) throws(BytesError) in try writer.write(header) }
        #expect(bytes == [0, 0, 2, 0x80, 0, 0, 1, 0xE0, 8, 2, 1, 0xFD, 0, 0, 0, 0, 0])
        var reader = AlignedBytesReader(bytes.span)
        #expect(try reader.read(ImageHeader.self) == header)

        var padded = bytes
        padded[12] = 0xFF // Padding: ignored.
        var paddedReader = AlignedBytesReader(padded.span)
        #expect(try paddedReader.read(ImageHeader.self) == header)
        var reserved = bytes
        reserved[15] = 1 // Reserved: must be zero.
        var reservedReader = AlignedBytesReader(reserved.span)
        #expect(throws: BytesError.invalidValue) { _ = try reservedReader.read(ImageHeader.self) }
        #expect(reservedReader.byteOffset == 0)
        var version = bytes
        version[10] = 2
        var versionReader = AlignedBytesReader(version.span)
        #expect(throws: BytesError.mismatch) { _ = try versionReader.read(ImageHeader.self) }

        let tooBig = ImageHeader(width: 1, height: 1, bitDepth: 8, colorType: .indexed, offset: 200)
        #expect(throws: BytesError.invalidValue) {
            _ = try [UInt8](byteCapacity: ImageHeader.byteCount) { (writer) throws(BytesError) in try writer.write(tooBig) }
        }
    }

    @Test func gapsLongerThanAByteGroup() throws {
        let header = GappedHeader(first: 0x1234, last: 0x56)
        #expect(GappedHeader.byteCount == 35)
        // Over nonzero bytes: the padding and reserved bytes are written, not skipped.
        var bytes = [UInt8](repeating: 0xEE, count: GappedHeader.byteCount)
        var output = bytes.mutableSpan
        var writer = AlignedBytesWriter(&output)
        try writer.write(header)
        _ = consume writer
        _ = consume output
        #expect(bytes == [0x12, 0x34] + [UInt8](repeating: 0, count: 32) + [0x56])
        var reader = AlignedBytesReader(bytes.span)
        #expect(try reader.read(GappedHeader.self) == header)
        for offset in 2..<34 {
            var changed = bytes
            changed[offset] = 0x80
            var changedReader = AlignedBytesReader(changed.span)
            if offset < 22 {
                #expect(try changedReader.read(GappedHeader.self) == header, "padding byte \(offset)")
            } else {
                #expect(throws: BytesError.invalidValue, "reserved byte \(offset)") { _ = try changedReader.read(GappedHeader.self) }
                #expect(changedReader.byteOffset == 0)
            }
        }
    }

    @Test func recordsInTheCursorsByteOrder() throws {
        let segment = Segment(type: .deflate, flags: SegmentFlags(executable: true, kind: 5), offset: 0x0102_0304_0506_0708,
                              delta: -2, count: 200)
        let pair = SegmentPair(first: segment, second: Segment(type: .stored, flags: SegmentFlags(executable: false, kind: 1),
                                                               offset: 9, delta: 7, count: 0))
        #expect(Segment.byteCount == 20 && SegmentPair.byteCount == 40)

        let big = try [UInt8](byteCapacity: SegmentPair.byteCount, mode: BigEndianBytes.self) { (writer) throws(BytesError) in
            try writer.write(pair)
        }
        let little = try [UInt8](byteCapacity: SegmentPair.byteCount, mode: LittleEndianBytes.self) { (writer) throws(BytesError) in
            try writer.write(pair)
        }
        #expect(big.prefix(8) == [0x53, 0x45, 0x47, 0x4D, 0, 8, 0x80, 5])
        #expect(little.prefix(8) == [0x4D, 0x47, 0x45, 0x53, 8, 0, 5, 0x80])
        #expect(big[16...19] == [0xFF, 0xFF, 0xFE, 200])
        var bigReader = BigEndianBytesReader(big.span)
        var littleReader = LittleEndianBytesReader(little.span)
        #expect(try bigReader.read(SegmentPair.self) == pair)
        #expect(try littleReader.read(SegmentPair.self) == pair)
        // The other order: the magic doesn't match, and nothing is consumed.
        var wrongReader = LittleEndianBytesReader(big.span)
        #expect(throws: BytesError.mismatch) { _ = try wrongReader.read(SegmentPair.self) }
        #expect(wrongReader.byteOffset == 0)
    }

    @Test func bitFieldsRoundTrip() throws {
        let flags = ConnectFlags(userName: true, password: false, willRetain: true, willQoS: .exactlyOnce, will: true, cleanStart: false)
        #expect(flags.rawValue == 0b1011_0100)
        #expect(try ConnectFlags(rawValue: 0b1011_0100) == flags)
        #expect(ConnectFlags.byteCount == 1)

        let bytes = try [UInt8](byteCapacity: 1) { (writer) throws(BytesError) in try writer.write(flags) }
        var reader = AlignedBytesReader(bytes.span)
        #expect(try reader.read(ConnectFlags.self) == flags)

        // A reserved bit, and QoS 3.
        #expect(throws: BytesError.invalidValue) { _ = try ConnectFlags(rawValue: 0b0000_0001) }
        #expect(throws: BytesError.invalidValue) { _ = try ConnectFlags(rawValue: 0b0001_1000) }
    }

    @Test func wideAndMostSignificantFields() throws {
        let date = DOSDate(yearsSince1980: 46, month: 11, day: 16)
        #expect(date.rawValue == 46 << 9 | 11 << 5 | 16)
        let bytes = try [UInt8](byteCapacity: 2) { (writer) throws(BytesError) in try writer.write(date) }
        #expect(bytes == [UInt8(truncatingIfNeeded: date.rawValue), UInt8(date.rawValue >> 8)])
        var reader = BytesReader(bytes.span)
        #expect(try reader.read(DOSDate.self) == date)

        let specification = try Specification(rawValue: 0b10_1_00110)
        #expect(specification.version == 0b10 && specification.marker && specification.length == 6)
    }

    @Test func recordsRoundTrip() throws {
        let header = Header(version: 20, method: .deflate, date: DOSDate(yearsSince1980: 1, month: 2, day: 3), offset: -5, length: 0xABCDEF)
        #expect(Header.byteCount == 17)
        let bytes = try [UInt8](byteCapacity: Header.byteCount) { (writer) throws(BytesError) in try writer.write(header) }
        #expect(bytes.prefix(4) == [0x50, 0x4B, 0x03, 0x04])
        var reader = AlignedBytesReader(bytes.span)
        #expect(try reader.read(Header.self) == header)
        #expect(reader.isAtEnd == true)
    }

    @Test func recordsConsumeNothingWhenTheyThrow() throws {
        var bytes = try [UInt8](byteCapacity: Header.byteCount) { (writer) throws(BytesError) in
            try writer.write(Header(version: 20, method: .deflate, date: DOSDate(yearsSince1980: 1, month: 2, day: 3), offset: 0, length: 0))
        }
        bytes[6] = 9 // No method 9.
        var reader = AlignedBytesReader(bytes.span)
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(Header.self) }
        #expect(reader.byteOffset == 0)
        bytes[0] = 0 // Not the signature.
        var again = AlignedBytesReader(bytes.span)
        #expect(throws: BytesError.mismatch) { _ = try again.read(Header.self) }
        var short = AlignedBytesReader(bytes.span.bytes.extracting(0..<10))
        #expect(throws: BytesError.insufficientData) { _ = try short.read(Header.self) }
    }

    /// A record's write checks its capacity once, before any field, and one that throws partway (a one-of index
    /// with no alternative) leaves the writer where it was.
    @Test func recordWritesLeaveTheWriterWhereItWasWhenTheyThrow() throws {
        let header = Header(version: 20, method: .deflate, date: DOSDate(yearsSince1980: 1, month: 2, day: 3), offset: 0, length: 0)
        var short = [UInt8](repeating: 0, count: Header.byteCount - 1)
        var span = short.mutableSpan
        var writer = AlignedBytesWriter(&span)
        #expect(throws: BytesError.insufficientCapacity) { try writer.write(header) }
        #expect(writer.byteCount == 0)

        var room = [UInt8](repeating: 0, count: 64)
        var roomSpan = room.mutableSpan
        var alternatives = AlignedBytesWriter(&roomSpan)
        try alternatives.write(UInt8(1))
        #expect(throws: BytesError.invalidValue) { try alternatives.write(Alternatives(any: Magic(), variant: .crc, index: 5)) }
        #expect(alternatives.byteCount == 1)
    }

    /// Bit fields read on their own consume nothing when a reserved bit is set or a field has no case.
    @Test func bitFieldsConsumeNothingWhenTheyThrow() {
        for byte: UInt8 in [0b0000_0001, 0b0001_1000] { // Reserved bit 0; QoS 3.
            let bytes = [byte]
            var reader = AlignedBytesReader(bytes.span)
            #expect(throws: BytesError.invalidValue) { _ = try reader.read(ConnectFlags.self) }
            #expect(reader.byteOffset == 0, "\(byte)")
        }
    }
}
