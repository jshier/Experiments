import BytesMacros
import Testing

// The 2026-12-06 macro additions in use: floating-point fields, types the plugin can't see through, per-field byte
// orders, fixed-count arrays, `validate()`, `hasMagic`, numeric magic alternatives, `@BitFields`' expected values, and
// `#asciiSet`.

typealias Delta = Int32
typealias Count = UInt16

enum Kind: Int8 { case negative = -1, zero = 0, positive = 1 }

struct Permissions: OptionSet, Equatable {
    let rawValue: UInt16
    static let read = Permissions(rawValue: 1)
    static let write = Permissions(rawValue: 2)
}

@BinaryRecord(.littleEndian)
struct Sample: Equatable {
    @Field(Byte4.self) var gain: Float
    @Field(Byte8.self) var offset: Double
    @Field(Byte3.self) var delta: Delta // an alias of a signed type: two's complement
    @Field(Byte2.self) var count: Count // an alias of an unsigned type
    @Field(Byte.self) var kind: Kind // an enum with signed raw values
    @Field(Byte2.self) var permissions: Permissions // an option set
    @Field(Byte4.self, .bigEndian) var networkOrder: UInt32
}

@BinaryRecord(.littleEndian)
struct Partition: Equatable {
    @Field(Byte.self) var status: UInt8
    @Field(Byte4.self) var firstSector: UInt32
}

@BinaryRecord(.littleEndian)
struct Table: Equatable {
    @Field(Byte2.self, count: 3) var values: InlineArray<3, UInt16>
    @Field(Byte.self, count: 2) var kinds: InlineArray<2, Kind>
    @Field(count: 2) var partitions: InlineArray<2, Partition>

    static func ==(lhs: Table, rhs: Table) -> Bool {
        (0..<3).allSatisfy { lhs.values[$0] == rhs.values[$0] } && (0..<2).allSatisfy { lhs.kinds[$0] == rhs.kinds[$0] }
            && (0..<2).allSatisfy { lhs.partitions[$0] == rhs.partitions[$0] }
    }
}

@BinaryRecord(.bigEndian)
struct Versioned: Equatable {
    @Magic(ascii: "VER") var magic: Magic
    @Field(Byte.self) var version: UInt8
    @Field(Byte2.self) var length: UInt16

    func validate() throws(BytesError) {
        guard version == 1 || version == 2 else { throw .unsupported }
    }
}

/// One-byte magic numbers first: `hasMagic` compares a `Byte`, not a group.
@BinaryRecord
struct OneByteMagic: Equatable {
    @Magic(bytes: 0x7F) var magic: Magic
    @Field(Byte.self) var value: UInt8
}

@BinaryRecord(.bigEndian)
struct OneByteAlternatives: Equatable {
    @Magic(Byte.self, oneOf: 0x7F, 0x80) var magic: Int
    @Field(Byte.self) var value: UInt8
}

@BinaryRecord(.littleEndian)
struct MachHeader: Equatable {
    @Magic(Byte4.self, oneOf: 0xFEED_FACE, 0xFEED_FACF) var magic: Int
    @Field(Byte4.self) var cpuType: UInt32
}

@BinaryRecord
struct OrderedWithFixedField: Equatable {
    @Field(Byte2.self) var native: UInt16
    @Field(Byte2.self, .bigEndian) var alwaysBig: UInt16
}

@BitFields(Byte.self)
struct VersionedFlags: Equatable {
    @Field(bits: 6...7, expecting: 2) var version: Int
    @Flag(bit: 5, expecting: false) var reserved: Bool
    @Field(bits: 0...4) var length: Int
}

/// A check `validate()` makes: built from a raw value or parsed, the same.
@BitFields(Byte.self)
struct CheckedFlags: Equatable {
    @Flag(bit: 7) var extended: Bool
    @Field(bits: 0...6) var length: Int

    func validate() throws(BytesError) {
        guard !extended || length > 0 else { throw .invalidValue }
    }
}

enum Delimiters {
    static let set = #asciiSet("\"(),/:;<=>?@[\\]{} \t")
}

// WritingParsers.md's sensor example, as the guide writes it.
enum GuideUnit: UInt8 { case celsius, fahrenheit, kelvin }

@BitFields(Byte.self, reserved: 0...0)
struct GuideSensorFlags {
    @Field(bits: 4...7) var version: Int
    @Field(bits: 2...3) var unit: GuideUnit
    @Flag(bit: 1) var hasTimestamp: Bool
}

@BinaryRecord(.bigEndian)
struct GuideSensorHeader {
    @Field(Byte2.self, expecting: 0x5352) var signature: UInt16
    var flags: GuideSensorFlags
    @Field(Byte2.self) var sampleCount: Int

    func validate() throws(BytesError) {
        guard flags.version == 1 else { throw .invalidValue }
    }
}

@Suite struct UsageAdditionsTests {
    @Test func floatsAliasesEnumsAndFieldOrders() throws {
        let sample = Sample(gain: 1.5, offset: -2.25, delta: -3, count: 0xBEEF, kind: .negative,
                            permissions: [.read, .write], networkOrder: 0x0102_0304)
        let bytes = try [UInt8](alignedByteCapacity: Sample.byteCount) { (writer) throws(BytesError) in try writer.write(sample) }
        #expect(Sample.byteCount == 4 + 8 + 3 + 2 + 1 + 2 + 4)
        #expect(Array(bytes[12..<15]) == [0xFD, 0xFF, 0xFF]) // -3 in three bytes, little-endian
        #expect(bytes[17] == 0xFF) // Kind.negative
        #expect(Array(bytes[20..<24]) == [1, 2, 3, 4])
        var reader = AlignedBytesReader(bytes.span)
        #expect(try reader.read(Sample.self) == sample)

        // A signed alias's field below its range doesn't fit; an unsigned alias reads the unsigned value.
        var wide = Sample(gain: 0, offset: 0, delta: 1 << 23, count: 0, kind: .zero, permissions: [], networkOrder: 0)
        #expect(throws: BytesError.invalidValue) { _ = try [UInt8](alignedByteCapacity: Sample.byteCount) { (writer) throws(BytesError) in try writer.write(wide) } }
        wide.delta = -(1 << 23)
        let edge = try [UInt8](alignedByteCapacity: Sample.byteCount) { (writer) throws(BytesError) in try writer.write(wide) }
        var edgeReader = AlignedBytesReader(edge.span)
        #expect(try edgeReader.read(Sample.self).delta == -(1 << 23))

        // A Kind byte with no case is invalid, consuming nothing.
        var invalid = bytes
        invalid[17] = 0x05
        var invalidReader = AlignedBytesReader(invalid.span)
        #expect(throws: BytesError.invalidValue) { _ = try invalidReader.read(Sample.self) }
        #expect(invalidReader.byteOffset == 0)
    }

    @Test func fixedOrderFieldsInACursorOrderRecord() throws {
        let value = OrderedWithFixedField(native: 0x0102, alwaysBig: 0x0304)
        let little = try [UInt8](byteCapacity: 4, mode: LittleEndianBytes.self) { (writer) throws(BytesError) in try writer.write(value) }
        let big = try [UInt8](byteCapacity: 4, mode: BigEndianBytes.self) { (writer) throws(BytesError) in try writer.write(value) }
        #expect(little == [0x02, 0x01, 0x03, 0x04])
        #expect(big == [0x01, 0x02, 0x03, 0x04])
        var reader = LittleEndianBytesReader(little.span)
        #expect(try reader.read(OrderedWithFixedField.self) == value)
    }

    @Test func fixedCountArrays() throws {
        let table = Table(values: [1, 2, 0xFFFF], kinds: [.positive, .negative],
                          partitions: [Partition(status: 0x80, firstSector: 63), Partition(status: 0, firstSector: 1 << 20)])
        #expect(Table.byteCount == 3 * 2 + 2 * 1 + 2 * 5)
        let bytes = try [UInt8](alignedByteCapacity: Table.byteCount) { (writer) throws(BytesError) in try writer.write(table) }
        #expect(Array(bytes[0..<8]) == [1, 0, 2, 0, 0xFF, 0xFF, 1, 0xFF])
        var reader = AlignedBytesReader(bytes.span)
        #expect(try reader.read(Table.self) == table)

        var badKind = bytes
        badKind[7] = 9
        var badReader = AlignedBytesReader(badKind.span)
        #expect(throws: BytesError.invalidValue) { _ = try badReader.read(Table.self) }
        #expect(badReader.byteOffset == 0)
    }

    @Test func validationRewinds() throws {
        let bytes: [UInt8] = Array("VER".utf8) + [3, 0, 9]
        var reader = AlignedBytesReader(bytes.span)
        #expect(throws: BytesError.unsupported) { _ = try reader.read(Versioned.self) }
        #expect(reader.byteOffset == 0)
        let good: [UInt8] = Array("VER".utf8) + [2, 0, 9]
        var goodReader = AlignedBytesReader(good.span)
        #expect(try goodReader.read(Versioned.self) == Versioned(version: 2, length: 9))
    }

    /// Records read from a span at an offset: every offset of a 12-byte span, in both orders for a byte-ordered
    /// record; negative, beyond `Int`, and `UInt64` offsets that would truncate into range.
    @Test func positionedRecordReads() throws {
        let bytes: [UInt8] = (0..<12).map { UInt8($0 &* 17 &+ 3) }
        let span = bytes.span.bytes
        for offset in 0...14 {
            if offset + 5 <= bytes.count {
                var reader = try LittleEndianBytesReader(span, atByteOffset: offset)
                #expect(try span.read(Partition.self, at: offset) == reader.read(Partition.self))
                #expect(try span.read(Partition.self, at: UInt64(offset)) == span.read(Partition.self, at: offset))
            } else {
                #expect(throws: BytesError.insufficientData) { _ = try span.read(Partition.self, at: offset) }
            }
            if offset + 4 <= bytes.count {
                var little = try LittleEndianBytesReader(span, atByteOffset: offset)
                var big = try BigEndianBytesReader(span, atByteOffset: offset)
                #expect(try span.read(OrderedWithFixedField.self, .littleEndian, at: offset) == little.read(OrderedWithFixedField.self))
                #expect(try span.read(OrderedWithFixedField.self, .bigEndian, at: offset) == big.read(OrderedWithFixedField.self))
            } else {
                #expect(throws: BytesError.insufficientData) { _ = try span.read(OrderedWithFixedField.self, .bigEndian, at: offset) }
            }
        }
        for offset in [-1, Int.min] {
            #expect(throws: BytesError.invalidValue) { _ = try span.read(Partition.self, at: offset) }
            #expect(throws: BytesError.invalidValue) { _ = try span.read(OrderedWithFixedField.self, .littleEndian, at: offset) }
        }
        for offset: UInt64 in [0xFFFF_FFFF_FFFF_FFFC, .max, 1 << 63] {
            #expect(throws: BytesError.invalidValue) { _ = try span.read(Partition.self, at: offset) }
        }
        // A failing record (its magic) throws its own error.
        let versioned = Array("..VER\u{1}\0\u{5}".utf8)
        #expect(try versioned.span.bytes.read(Versioned.self, at: 2).length == 5)
        #expect(throws: BytesError.mismatch) { _ = try versioned.span.bytes.read(Versioned.self, at: 1) }
    }

    @Test func magicTests() {
        let versioned = [Array("VER\u{1}".utf8), Array("VEX".utf8), Array("VE".utf8)].map { Versioned.hasMagic($0.span.bytes) }
        #expect(versioned == [true, false, false])
        let mach = [[0xCE, 0xFA, 0xED, 0xFE], [0xCF, 0xFA, 0xED, 0xFE], [0xFE, 0xED, 0xFA, 0xCE]].map { (bytes: [UInt8]) in
            MachHeader.hasMagic(bytes.span.bytes)
        }
        #expect(mach == [true, true, false])
        let inputs: [[UInt8]] = [[0x7F, 1], [0x80], [0x81], []]
        #expect(inputs.map { OneByteMagic.hasMagic($0.span.bytes) } == [true, false, false, false])
        #expect(inputs.map { OneByteAlternatives.hasMagic($0.span.bytes) } == [true, true, false, false])
    }

    @Test func numericMagicAlternatives() throws {
        let bytes: [UInt8] = [0xCF, 0xFA, 0xED, 0xFE, 7, 0, 0, 1]
        var reader = AlignedBytesReader(bytes.span)
        let header = try reader.read(MachHeader.self)
        #expect(header == MachHeader(magic: 1, cpuType: 0x0100_0007))
        let written = try [UInt8](alignedByteCapacity: 8) { (writer) throws(BytesError) in try writer.write(header) }
        #expect(written == bytes)
    }

    @Test func bitFieldsWithExpectedValues() throws {
        #expect(try VersionedFlags(rawValue: 0b1000_0101) == VersionedFlags(length: 5))
        #expect(throws: BytesError.mismatch) { _ = try VersionedFlags(rawValue: 0b0100_0101) } // version 1
        #expect(throws: BytesError.mismatch) { _ = try VersionedFlags(rawValue: 0b1010_0101) } // the flag set
        #expect(VersionedFlags(length: 3).rawValue == 0b1000_0011)
        #expect(throws: BytesError.invalidValue) { _ = try CheckedFlags(rawValue: 0x80) }
        #expect(try CheckedFlags(rawValue: 0x81) == CheckedFlags(extended: true, length: 1))
        let extendedEmpty: [UInt8] = [0x80]
        var checked = AlignedBytesReader(extendedEmpty.span)
        #expect(throws: BytesError.invalidValue) { _ = try checked.read(CheckedFlags.self) }
        #expect(checked.byteOffset == 0)
        let bytes: [UInt8] = [0b1100_0000]
        var reader = AlignedBytesReader(bytes.span)
        #expect(throws: BytesError.mismatch) { _ = try reader.read(VersionedFlags.self) }
        #expect(reader.byteOffset == 0)
    }

    @Test func guideSensorExample() throws {
        let samples: [Int32] = [-2, 0, 8_388_607, -8_388_608]
        let bytes = try [UInt8](byteCapacity: 5 + 12, mode: BigEndianBytes.self) { (writer) throws(BytesError) in
            try writer.write(GuideSensorHeader(flags: GuideSensorFlags(version: 1, unit: .kelvin, hasTimestamp: false), sampleCount: samples.count))
            try writer.write(Byte3.self, .bigEndian, count: samples.count) { UInt32(bitPattern: samples[$0]) }
        }
        var reader = BigEndianBytesReader(bytes.span)
        let header = try reader.read(GuideSensorHeader.self)
        #expect(try reader.read(Int32.self, asSigned: Byte3.self, count: header.sampleCount) == samples)

        var version2 = bytes
        version2[2] = 0x2 << 4 | version2[2] & 0x0F
        var rejecting = BigEndianBytesReader(version2.span)
        #expect(throws: BytesError.invalidValue) { _ = try rejecting.read(GuideSensorHeader.self) }
        #expect(rejecting.byteOffset == 0)
    }

    @Test func asciiSetsFromTheMacro() {
        let members = "\"(),/:;<=>?@[\\]{} \t"
        #expect(Delimiters.set == ASCIISet(members: members.utf8))
        for byte in UInt8.min...UInt8.max {
            #expect(Delimiters.set.contains(byte) == members.utf8.contains(byte))
        }
    }
}
