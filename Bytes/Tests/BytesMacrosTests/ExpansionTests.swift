import BytesMacrosPlugin
import MacroTesting

// `record: .missing`'s type (MacroTesting's dependency).
import SnapshotTesting
import Testing

extension Trait where Self == _MacrosTestTrait {
    /// Expands BytesMacros' macros, recording expansions that have no snapshot yet.
    static var bytesMacros: Self {
        .macros(
            ["BitFields": BitFieldsMacro.self, "BinaryRecord": BinaryRecordMacro.self, "Flag": FieldMarkerMacro.self, "Field": FieldMarkerMacro.self,
             "Magic": FieldMarkerMacro.self],
            record: .missing
        )
    }
}

@Suite(.bytesMacros)
struct ExpansionTests {
    @Test func bitFieldsInAByte() {
        assertMacro {
            """
            @BitFields(Byte.self, reserved: 0...0)
            public struct ConnectFlags {
                @Flag(bit: 7) public var userName: Bool
                @Field(bits: 3...4) public var willQoS: QualityOfService
                @Field(bits: 1...2) public var count: Int
            }
            """
        } expansion: {
            """
            public struct ConnectFlags {
                public var userName: Bool
                public var willQoS: QualityOfService
                public var count: Int

                @inlinable @inline(always) public init(userName: Bool, willQoS: QualityOfService, count: Int) {
                    self.userName = userName
                    self.willQoS = willQoS
                    self.count = count
                }

                /// Decodes every field from `rawValue`, checking its reserved bits, then calls `validate()`.
                ///
                /// - Throws: `BytesError.invalidValue` if a reserved bit is set or a field has no matching case;
                ///   `BytesError.mismatch` if a field with an expected value holds another; what `validate()` throws.
                @inlinable @inline(always) public init(rawValue: Byte) throws(BytesError) {
                    try rawValue.requireZero(BitField<Int>(bits: 0 ... 0))
                    self.userName = rawValue[BitFlag(bit: 7)]
                    self.willQoS = try rawValue.value(of: BitField<QualityOfService>(bits: 3 ... 4))
                    self.count = Int(truncatingIfNeeded: rawValue[BitField<Int>(bits: 1 ... 2)])
                    try self.validate()
                }

                /// The fields packed into one value.
                @inlinable @inline(always) public var rawValue: Byte {
                    var raw: Byte = Byte.zero
                    raw[BitFlag(bit: 7)] = userName
                    raw[BitField<QualityOfService>(bits: 3 ... 4)] = willQoS
                    raw[BitField<Int>(bits: 1 ... 2)] = Int(count)
                    return raw
                }
            }

            extension ConnectFlags: BinaryParsable, BinaryWritable, FixedSizeBinary {
                /// Reads the value and decodes its fields. Consumes nothing if it throws: a reserved bit set, or a field
                /// with no matching case.
                @export(implementation) @inline(always) public init<Mode: BytesCursorMode>(parsing reader: inout GenericBytesReader<Mode>) throws(BytesError) {
                    let __start = reader.position
                    let __rawValue = try reader.read(Byte.self)
                    do throws(BytesError) {
                        try self.init(rawValue: __rawValue)
                    } catch {
                        reader.rewind(to: __start)
                        throw error
                    }
                }
                @export(implementation) @inline(always) public func write<Mode: BytesCursorMode>(to writer: inout GenericBytesWriter<Mode>) throws(BytesError) {
                    try writer.write(rawValue)
                }
                @inlinable @inline(always) public static var byteCount: Int {
                    1
                }
            }
            """
        }
    }

    @Test func record() {
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Header {
                @Field(Byte4.self, expecting: 0x0403_4B50) var signature: UInt32
                @Field(Byte2.self) var version: Int
                @Field(Byte4.self) var offset: Int32
                var flags: ConnectFlags
                @Field(Byte2.self) var method: Method
            }
            """
        } expansion: {
            """
            struct Header {
                var signature: UInt32
                var version: Int
                var offset: Int32
                var flags: ConnectFlags
                var method: Method

                @inline(always) init(signature: UInt32 = 0x0403_4B50, version: Int, offset: Int32, flags: ConnectFlags, method: Method) {
                    self.signature = signature
                    self.version = version
                    self.offset = offset
                    self.flags = flags
                    self.method = method
                }

                /// The record's size in bytes.
                @inline(always) static var byteCount: Int {
                    4 + 2 + 4 + ConnectFlags.byteCount + 2
                }
            }

            extension Header: BinaryParsable, BinaryWritable, FixedSizeBinary {
                /// Reads the record: its bytes with one bounds check, then each field once. Consumes nothing if it throws.
                @inline(always) init<Mode: BytesCursorMode>(parsing __reader: inout GenericBytesReader<Mode>) throws(BytesError) {
                    let __start = __reader.position
                    var __record = AlignedBytesReader(try __reader.read(byteCount: Self.byteCount))
                    do throws(BytesError) {
                        let signature__ = try __record.read(UInt32.self, as: Byte4.self, .littleEndian)
                        guard signature__ == 0x0403_4B50 else {
                            throw .mismatch
                        }
                        self.signature = signature__
                        self.version = try __record.read(Int.self, as: Byte2.self, .littleEndian)
                        self.offset = try __record.read(Int32.self, asSigned: Byte4.self, .littleEndian)
                        self.flags = try ConnectFlags(parsing: &__record)
                        self.method = try __record.read(Method.self, asField: Byte2.self, .littleEndian)
                        try self.validate()
                    } catch {
                        __reader.rewind(to: __start)
                        throw error
                    }
                }
                /// Writes the record's fields in order, with one capacity check. Leaves the writer where it was if it throws.
                @inline(always) func write<Mode: BytesCursorMode>(to __writer: inout GenericBytesWriter<Mode>) throws(BytesError) {
                    guard __writer.remainingByteCount >= Self.byteCount else {
                        throw .insufficientCapacity
                    }
                    let __start = __writer.position
                    do throws(BytesError) {
                        try __writer.write(self.signature, as: Byte4.self, .littleEndian)
                        try __writer.write(self.version, as: Byte2.self, .littleEndian)
                        try __writer.write(self.offset, asSigned: Byte4.self, .littleEndian)
                        try self.flags.write(to: &__writer)
                        try __writer.write(self.method, asField: Byte2.self, .littleEndian)
                    } catch {
                        __writer.rewind(to: __start)
                        throw error
                    }
                }
            }
            """
        }
    }
}

@Suite(.bytesMacros)
struct MagicExpansionTests {
    /// Each spelling of one constant: ASCII with an escape, bytes, and a number in the record's byte order, each a
    /// group read and compared once.
    @Test func constants() {
        assertMacro {
            #"""
            @BinaryRecord(.littleEndian)
            struct Header {
                @Magic(ascii: "ustar\0") var magic: Magic
                @Magic(bytes: 0x1F, 0x8B) var gzip: Magic
                @Magic(Byte4.self, 0x0403_4B50) var signature: Magic
                @Magic(bytes: 0x7F) var one: Magic
                @Field(Byte2.self) var size: Int
            }
            """#
        } expansion: {
            """
            struct Header {
                var magic: Magic
                var gzip: Magic
                var signature: Magic
                var one: Magic
                var size: Int

                @inline(always) init(magic: Magic = .init(), gzip: Magic = .init(), signature: Magic = .init(), one: Magic = .init(), size: Int) {
                    self.magic = magic
                    self.gzip = gzip
                    self.signature = signature
                    self.one = one
                    self.size = size
                }

                /// The record's size in bytes.
                @inline(always) static var byteCount: Int {
                    6 + 2 + 4 + 1 + 2
                }

                /// Whether `bytes` start with the record's magic number: for telling formats apart before parsing one.
                @inline(always) static func hasMagic(_ bytes: RawSpan) -> Bool {
                    bytes.hasPrefix(Byte6(littleEndian: 0x0072_6174_7375))
                }
            }

            extension Header: BinaryParsable, BinaryWritable, FixedSizeBinary {
                /// Reads the record: its bytes with one bounds check, then each field once. Consumes nothing if it throws.
                @inline(always) init<Mode: BytesCursorMode>(parsing __reader: inout GenericBytesReader<Mode>) throws(BytesError) {
                    let __start = __reader.position
                    var __record = AlignedBytesReader(try __reader.read(byteCount: Self.byteCount))
                    do throws(BytesError) {
                        try __record.expect(Byte6(littleEndian: 0x0072_6174_7375))
                        self.magic = .init()
                        try __record.expect(Byte2(littleEndian: 0x8B1F))
                        self.gzip = .init()
                        try __record.expect(Byte4(0x4034B50, .littleEndian))
                        self.signature = .init()
                        try __record.expect((0x7F as Byte))
                        self.one = .init()
                        self.size = try __record.read(Int.self, as: Byte2.self, .littleEndian)
                        try self.validate()
                    } catch {
                        __reader.rewind(to: __start)
                        throw error
                    }
                }
                /// Writes the record's fields in order, with one capacity check. Leaves the writer where it was if it throws.
                @inline(always) func write<Mode: BytesCursorMode>(to __writer: inout GenericBytesWriter<Mode>) throws(BytesError) {
                    guard __writer.remainingByteCount >= Self.byteCount else {
                        throw .insufficientCapacity
                    }
                    let __start = __writer.position
                    do throws(BytesError) {
                        try __writer.write(Byte6(littleEndian: 0x0072_6174_7375))
                        try __writer.write(Byte2(littleEndian: 0x8B1F))
                        try __writer.write(Byte4(0x4034B50, .littleEndian))
                        try __writer.write((0x7F as Byte))
                        try __writer.write(self.size, as: Byte2.self, .littleEndian)
                    } catch {
                        __writer.rewind(to: __start)
                        throw error
                    }
                }
            }
            """
        }
    }

    /// One-of on a `Magic` (accepted, the first written), an `Int` (the index), and an enum (from the index).
    @Test func oneOf() {
        assertMacro {
            """
            @BinaryRecord(.bigEndian)
            struct Entry {
                @Magic(oneOf: "AA01", "YAA1") var magic: Magic
                @Magic(oneOf: "070701", "070702") var kind: Int
                @Magic(oneOf: "ab", "cd", "ef") var letters: Letters
            }
            """
        } expansion: {
            """
            struct Entry {
                var magic: Magic
                var kind: Int
                var letters: Letters

                @inline(always) init(magic: Magic = .init(), kind: Int = 0, letters: Letters) {
                    self.magic = magic
                    self.kind = kind
                    self.letters = letters
                }

                /// The record's size in bytes.
                @inline(always) static var byteCount: Int {
                    4 + 6 + 2
                }

                /// Whether `bytes` start with the record's magic number: for telling formats apart before parsing one.
                @inline(always) static func hasMagic(_ bytes: RawSpan) -> Bool {
                    bytes.hasPrefix(Byte4(littleEndian: 0x3130_4141)) || bytes.hasPrefix(Byte4(littleEndian: 0x3141_4159))
                }
            }

            extension Entry: BinaryParsable, BinaryWritable, FixedSizeBinary {
                /// Reads the record: its bytes with one bounds check, then each field once. Consumes nothing if it throws.
                @inline(always) init<Mode: BytesCursorMode>(parsing __reader: inout GenericBytesReader<Mode>) throws(BytesError) {
                    let __start = __reader.position
                    var __record = AlignedBytesReader(try __reader.read(byteCount: Self.byteCount))
                    do throws(BytesError) {
                        let magic__ = try __record.read(Byte4.self)
                        guard magic__ == Byte4(littleEndian: 0x3130_4141) || magic__ == Byte4(littleEndian: 0x3141_4159) else {
                            throw .mismatch
                        }
                        self.magic = .init()
                        let kind__ = try __record.read(Byte6.self)
                        let kind__Index: Int
                        if kind__ == Byte6(littleEndian: 0x3130_3730_3730) {
                            kind__Index = 0
                        } else if kind__ == Byte6(littleEndian: 0x3230_3730_3730) {
                            kind__Index = 1
                        } else {
                            throw .mismatch
                        }
                        self.kind = kind__Index
                        let letters__ = try __record.read(Byte2.self)
                        let letters__Index: Int
                        if letters__ == Byte2(littleEndian: 0x6261) {
                            letters__Index = 0
                        } else if letters__ == Byte2(littleEndian: 0x6463) {
                            letters__Index = 1
                        } else if letters__ == Byte2(littleEndian: 0x6665) {
                            letters__Index = 2
                        } else {
                            throw .mismatch
                        }
                        guard let letters__Value = Letters(rawValue: letters__Index) else {
                            throw .invalidValue
                        }
                        self.letters = letters__Value
                        try self.validate()
                    } catch {
                        __reader.rewind(to: __start)
                        throw error
                    }
                }
                /// Writes the record's fields in order, with one capacity check. Leaves the writer where it was if it throws.
                @inline(always) func write<Mode: BytesCursorMode>(to __writer: inout GenericBytesWriter<Mode>) throws(BytesError) {
                    guard __writer.remainingByteCount >= Self.byteCount else {
                        throw .insufficientCapacity
                    }
                    let __start = __writer.position
                    do throws(BytesError) {
                        try __writer.write(Byte4(littleEndian: 0x3130_4141))
                        if self.kind == 0 {
                            try __writer.write(Byte6(littleEndian: 0x3130_3730_3730))
                        } else if self.kind == 1 {
                            try __writer.write(Byte6(littleEndian: 0x3230_3730_3730))
                        } else {
                            throw .invalidValue
                        }
                        if self.letters.rawValue == 0 {
                            try __writer.write(Byte2(littleEndian: 0x6261))
                        } else if self.letters.rawValue == 1 {
                            try __writer.write(Byte2(littleEndian: 0x6463))
                        } else if self.letters.rawValue == 2 {
                            try __writer.write(Byte2(littleEndian: 0x6665))
                        } else {
                            throw .invalidValue
                        }
                    } catch {
                        __writer.rewind(to: __start)
                        throw error
                    }
                }
            }
            """
        }
    }
}

@Suite(.bytesMacros)
struct DigitFieldExpansionTests {
    @Test func octalAndHex() {
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Header {
                @Field(octal: 6) var mode: Int
                @Field(hex: 8) var inode: UInt32
            }
            """
        } expansion: {
            """
            struct Header {
                var mode: Int
                var inode: UInt32

                @inline(always) init(mode: Int, inode: UInt32) {
                    self.mode = mode
                    self.inode = inode
                }

                /// The record's size in bytes.
                @inline(always) static var byteCount: Int {
                    6 + 8
                }
            }

            extension Header: BinaryParsable, BinaryWritable, FixedSizeBinary {
                /// Reads the record: its bytes with one bounds check, then each field once. Consumes nothing if it throws.
                @inline(always) init<Mode: BytesCursorMode>(parsing __reader: inout GenericBytesReader<Mode>) throws(BytesError) {
                    let __start = __reader.position
                    var __record = AlignedBytesReader(try __reader.read(byteCount: Self.byteCount))
                    do throws(BytesError) {
                        self.mode = try __record.read(Int.self, asciiOctalDigits: 6)
                        self.inode = try __record.read(UInt32.self, asciiHexDigits: 8)
                        try self.validate()
                    } catch {
                        __reader.rewind(to: __start)
                        throw error
                    }
                }
                /// Writes the record's fields in order, with one capacity check. Leaves the writer where it was if it throws.
                @inline(always) func write<Mode: BytesCursorMode>(to __writer: inout GenericBytesWriter<Mode>) throws(BytesError) {
                    guard __writer.remainingByteCount >= Self.byteCount else {
                        throw .insufficientCapacity
                    }
                    let __start = __writer.position
                    do throws(BytesError) {
                        try __writer.write(self.mode, asciiOctalDigits: 6)
                        try __writer.write(self.inode, asciiHexDigits: 8)
                    } catch {
                        __writer.rewind(to: __start)
                        throw error
                    }
                }
            }
            """
        }
    }

    @Test func misuses() {
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Header {
                @Field(octal: 22) var mode: Int
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.littleEndian)
            struct Header {
                @Field(octal: 22) var mode: Int
                ┬──────────────────────────────
                ╰─ 🛑 'mode': @Field(octal:) takes 1 to 21 digits, as a literal
            }
            """
        }
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Header {
                @Field(hex: 8) var kind: Kind
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.littleEndian)
            struct Header {
                @Field(hex: 8) var kind: Kind
                ┬────────────────────────────
                ╰─ 🛑 'kind': an ASCII number is an integer property
            }
            """
        }
    }
}

@Suite(.bytesMacros)
struct MagicDiagnosticTests {
    @Test func misuses() {
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(oneOf: "AA01", "AA1") var widths: Int
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(oneOf: "AA01", "AA1") var widths: Int
                ┬───────────────────────────────────────────
                ╰─ 🛑 'widths': @Magic(oneOf:)'s alternatives must all be 4 bytes
            }
            """
        }
        assertMacro {
            """
            @BinaryRecord
            struct Record {
                @Magic(Byte4.self, 0x7F45_4C46) var magic: Magic
            }
            """
        } diagnostics: {
            """
            @BinaryRecord
            struct Record {
                @Magic(Byte4.self, 0x7F45_4C46) var magic: Magic
                ┬───────────────────────────────────────────────
                ╰─ 🛑 'magic': a number as a magic needs the record's byte order; in a record read in the cursor's order, give its bytes (ascii: or bytes:)
            }
            """
        }
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(ascii: "café") var text: Magic
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(ascii: "café") var text: Magic
                ┬─────────────────────────────────────
                ╰─ 🛑 'text': @Magic's text must be ASCII
            }
            """
        }
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(ascii: "xar!") var magic: UInt32
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(ascii: "xar!") var magic: UInt32
                ┬──────────────────────────────────────
                ╰─ 🛑 'magic': a magic number stores nothing: declare it 'Magic'
            }
            """
        }
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(Byte2.self, 0x1_0000) var magic: Magic
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(Byte2.self, 0x1_0000) var magic: Magic
                ┬────────────────────────────────────────────
                ╰─ 🛑 'magic': 0x10000 doesn't fit in 2 bytes
            }
            """
        }
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(bytes: 0x100) var magic: Magic
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(bytes: 0x100) var magic: Magic
                ┬────────────────────────────────────
                ╰─ 🛑 'magic': @Magic(bytes:) takes integer literals from 0 to 0xFF
            }
            """
        }
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(oneOf: "ab", "cd") var kind: UInt8
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(oneOf: "ab", "cd") var kind: UInt8
                ┬────────────────────────────────────────
                ╰─ 🛑 'kind': @Magic(oneOf:) stores the alternative's index: declare it 'Magic', 'Int', or an enum with Int raw values
            }
            """
        }
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(oneOf: "AB", "CD", "AB") var which: Int
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Magic(oneOf: "AB", "CD", "AB") var which: Int
                ┬─────────────────────────────────────────────
                ╰─ 🛑 'which': @Magic(oneOf:) names an alternative twice
            }
            """
        }
        assertMacro {
            """
            @BitFields(Byte.self)
            struct Flags {
                @Magic(ascii: "x") var magic: Magic
            }
            """
        } diagnostics: {
            """
            @BitFields(Byte.self)
            struct Flags {
                @Magic(ascii: "x") var magic: Magic
                ┬──────────────────────────────────
                ╰─ 🛑 @Magic belongs in a @BinaryRecord
            }
            """
        }
    }
}

@Suite(.bytesMacros)
struct DiagnosticTests {
    @Test func unmarkedPropertyInBitFields() {
        assertMacro {
            """
            @BitFields(Byte.self)
            struct Flags {
                var loose: Bool
            }
            """
        } diagnostics: {
            """
            @BitFields(Byte.self)
            struct Flags {
                var loose: Bool
                ┬──────────────
                ╰─ 🛑 'loose' needs @Flag or @Field: every stored property of a @BitFields struct is a field
            }
            """
        }
    }

    @Test func unsupportedStorage() {
        assertMacro {
            """
            @BitFields(UInt128.self)
            struct Flags {
                @Flag(bit: 1) var one: Bool
            }
            """
        } diagnostics: {
            """
            @BitFields(UInt128.self)
            ┬───────────────────────
            ╰─ 🛑 @BitFields stores its fields in Byte, UInt8, UInt16, UInt32, or UInt64, not UInt128
            struct Flags {
                @Flag(bit: 1) var one: Bool
            }
            """
        }
    }

    @Test func integerTooNarrowForItsBits() {
        assertMacro {
            """
            @BitFields(UInt16.self, .littleEndian)
            struct Packed {
                @Field(bits: 0...11) var count: UInt8
                @Field(bits: 12...15) var kind: Int8
            }
            """
        } diagnostics: {
            """
            @BitFields(UInt16.self, .littleEndian)
            struct Packed {
                @Field(bits: 0...11) var count: UInt8
                ┬────────────────────────────────────
                ╰─ 🛑 @Field 'count' is 12 bits, more than UInt8 holds: use a wider type
                @Field(bits: 12...15) var kind: Int8
            }
            """
        }
    }

    @Test func recordFieldWithoutAGroup() {
        assertMacro {
            """
            @BinaryRecord(.bigEndian)
            struct Record {
                @Field(bits: 0...3) var nibble: Int
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.bigEndian)
            struct Record {
                @Field(bits: 0...3) var nibble: Int
                ┬──────────────────────────────────
                ╰─ 🛑 @Field in a @BinaryRecord names its width: @Field(Byte2.self), or @Field(Byte.self) for one byte
            }
            """
        }
    }
}

/// The 2026-12-06 additions: floats, aliases, per-field orders, arrays, `hasMagic`, numeric alternatives, `@BitFields`'
/// expected values, `#asciiSet`, and their misuses.
@Suite(.macros(
    ["BitFields": BitFieldsMacro.self, "BinaryRecord": BinaryRecordMacro.self, "Flag": FieldMarkerMacro.self, "Field": FieldMarkerMacro.self,
     "Magic": FieldMarkerMacro.self, "asciiSet": ASCIISetMacro.self],
    record: .missing
))
struct AdditionExpansionTests {
    @Test func recordWithNewFieldKinds() {
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Sample {
                @Magic(Byte4.self, oneOf: 0xFEED_FACE, 0xFEED_FACF) var magic: Int
                @Field(Byte4.self) var gain: Float
                @Field(Byte3.self) var delta: Delta
                @Field(Byte4.self, .bigEndian) var network: UInt32
                @Field(Byte2.self, count: 3) var values: InlineArray<3, UInt16>
                @Field(count: 2) var parts: InlineArray<2, Partition>
            }
            """
        } expansion: {
            """
            struct Sample {
                var magic: Int
                var gain: Float
                var delta: Delta
                var network: UInt32
                var values: InlineArray<3, UInt16>
                var parts: InlineArray<2, Partition>

                @inline(always) init(magic: Int = 0, gain: Float, delta: Delta, network: UInt32, values: InlineArray<3, UInt16>, parts: InlineArray<2, Partition>) {
                    self.magic = magic
                    self.gain = gain
                    self.delta = delta
                    self.network = network
                    self.values = values
                    self.parts = parts
                }

                /// The record's size in bytes.
                @inline(always) static var byteCount: Int {
                    4 + 4 + 3 + 4 + 3 * 2 + 2 * Partition.byteCount
                }

                /// Whether `bytes` start with the record's magic number: for telling formats apart before parsing one.
                @inline(always) static func hasMagic(_ bytes: RawSpan) -> Bool {
                    bytes.hasPrefix(Byte4(0xFEEDFACE, .littleEndian)) || bytes.hasPrefix(Byte4(0xFEEDFACF, .littleEndian))
                }
            }

            extension Sample: BinaryParsable, BinaryWritable, FixedSizeBinary {
                /// Reads the record: its bytes with one bounds check, then each field once. Consumes nothing if it throws.
                @inline(always) init<Mode: BytesCursorMode>(parsing __reader: inout GenericBytesReader<Mode>) throws(BytesError) {
                    let __start = __reader.position
                    var __record = AlignedBytesReader(try __reader.read(byteCount: Self.byteCount))
                    do throws(BytesError) {
                        let magic__ = try __record.read(Byte4.self)
                        let magic__Index: Int
                        if magic__ == Byte4(0xFEEDFACE, .littleEndian) {
                            magic__Index = 0
                        } else if magic__ == Byte4(0xFEEDFACF, .littleEndian) {
                            magic__Index = 1
                        } else {
                            throw .mismatch
                        }
                        self.magic = magic__Index
                        self.gain = try __record.read(Float.self, .littleEndian)
                        self.delta = try __record.read(Delta.self, asField: Byte3.self, .littleEndian)
                        self.network = try __record.read(UInt32.self, as: Byte4.self, .bigEndian)
                        self.values = try InlineArray<3, UInt16> { (_: Int) throws(BytesError) in
                            try __record.read(UInt16.self, as: Byte2.self, .littleEndian)
                        }
                        self.parts = try InlineArray<2, Partition> { (_: Int) throws(BytesError) in
                            try Partition(parsing: &__record)
                        }
                        try self.validate()
                    } catch {
                        __reader.rewind(to: __start)
                        throw error
                    }
                }
                /// Writes the record's fields in order, with one capacity check. Leaves the writer where it was if it throws.
                @inline(always) func write<Mode: BytesCursorMode>(to __writer: inout GenericBytesWriter<Mode>) throws(BytesError) {
                    guard __writer.remainingByteCount >= Self.byteCount else {
                        throw .insufficientCapacity
                    }
                    let __start = __writer.position
                    do throws(BytesError) {
                        if self.magic == 0 {
                            try __writer.write(Byte4(0xFEEDFACE, .littleEndian))
                        } else if self.magic == 1 {
                            try __writer.write(Byte4(0xFEEDFACF, .littleEndian))
                        } else {
                            throw .invalidValue
                        }
                        try __writer.write(self.gain, .littleEndian)
                        try __writer.write(self.delta, asField: Byte3.self, .littleEndian)
                        try __writer.write(self.network, as: Byte4.self, .bigEndian)
                        for values__index in 0 ..< 3 {
                            try __writer.write(self.values[values__index], as: Byte2.self, .littleEndian)
                        }
                        for parts__index in 0 ..< 2 {
                            try self.parts[parts__index].write(to: &__writer)
                        }
                    } catch {
                        __writer.rewind(to: __start)
                        throw error
                    }
                }
            }
            """
        }
    }

    @Test func bitFieldsWithExpectedValues() {
        assertMacro {
            """
            @BitFields(Byte.self)
            struct Flags {
                @Field(bits: 6...7, expecting: 2) var version: Int
                @Flag(bit: 5, expecting: false) var reserved: Bool
                @Field(bits: 0...4) var length: Int
            }
            """
        } expansion: {
            """
            struct Flags {
                var version: Int
                var reserved: Bool
                var length: Int

                @inline(always) init(version: Int = 2, reserved: Bool = false, length: Int) {
                    self.version = version
                    self.reserved = reserved
                    self.length = length
                }

                /// Decodes every field from `rawValue`, checking its reserved bits, then calls `validate()`.
                ///
                /// - Throws: `BytesError.invalidValue` if a reserved bit is set or a field has no matching case;
                ///   `BytesError.mismatch` if a field with an expected value holds another; what `validate()` throws.
                @inline(always) init(rawValue: Byte) throws(BytesError) {
                    self.version = Int(truncatingIfNeeded: rawValue[BitField<Int>(bits: 6 ... 7)])
                    guard self.version == 2 else {
                        throw .mismatch
                    }
                    self.reserved = rawValue[BitFlag(bit: 5)]
                    guard self.reserved == false else {
                        throw .mismatch
                    }
                    self.length = Int(truncatingIfNeeded: rawValue[BitField<Int>(bits: 0 ... 4)])
                    try self.validate()
                }

                /// The fields packed into one value.
                @inline(always) var rawValue: Byte {
                    var raw: Byte = Byte.zero
                    raw[BitField<Int>(bits: 6 ... 7)] = Int(version)
                    raw[BitFlag(bit: 5)] = reserved
                    raw[BitField<Int>(bits: 0 ... 4)] = Int(length)
                    return raw
                }
            }

            extension Flags: BinaryParsable, BinaryWritable, FixedSizeBinary {
                /// Reads the value and decodes its fields. Consumes nothing if it throws: a reserved bit set, or a field
                /// with no matching case.
                @inline(always) init<Mode: BytesCursorMode>(parsing reader: inout GenericBytesReader<Mode>) throws(BytesError) {
                    let __start = reader.position
                    let __rawValue = try reader.read(Byte.self)
                    do throws(BytesError) {
                        try self.init(rawValue: __rawValue)
                    } catch {
                        reader.rewind(to: __start)
                        throw error
                    }
                }
                @inline(always) func write<Mode: BytesCursorMode>(to writer: inout GenericBytesWriter<Mode>) throws(BytesError) {
                    try writer.write(rawValue)
                }
                @inline(always) static var byteCount: Int {
                    1
                }
            }
            """
        }
    }

    @Test func asciiSet() {
        assertMacro {
            """
            let set = #asciiSet("az09")
            """
        } expansion: {
            """
            let set = ASCIISet(columns: 0x0840_0000_0000_0000_0008_8000_0000_0000)
            """
        }
    }

    @Test func bitFieldLayouts() {
        assertMacro {
            """
            @BitFields(Byte.self, reserved: 0...1)
            struct Flags {
                @Field(bits: 4...7) var high: Int
                @Field(bits: 3...4) var middle: Int
            }
            """
        } diagnostics: {
            """
            @BitFields(Byte.self, reserved: 0...1)
            struct Flags {
                @Field(bits: 4...7) var high: Int
                @Field(bits: 3...4) var middle: Int
                ┬──────────────────────────────────
                ╰─ 🛑 'middle' overlaps 'high'
            }
            """
        }
        assertMacro {
            """
            @BitFields(Byte.self, reserved: 0...1)
            struct Flags {
                @Flag(bit: 1) var low: Bool
            }
            """
        } diagnostics: {
            """
            @BitFields(Byte.self, reserved: 0...1)
            struct Flags {
                @Flag(bit: 1) var low: Bool
                ┬──────────────────────────
                ╰─ 🛑 'low' overlaps reserved bits 0...1
            }
            """
        }
        assertMacro {
            """
            @BitFields(Byte.self)
            struct Flags {
                @Field(bits: 7...8) var past: Int
            }
            """
        } diagnostics: {
            """
            @BitFields(Byte.self)
            struct Flags {
                @Field(bits: 7...8) var past: Int
                ┬────────────────────────────────
                ╰─ 🛑 'past' covers bits 7...8, past Byte's 8
            }
            """
        }
    }

    @Test func recordFieldMisuses() {
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Field(Byte8.self) var gain: Float
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Field(Byte8.self) var gain: Float
                ┬─────────────────────────────────
                ╰─ 🛑 'gain': a Float field is 4 bytes: @Field(Byte4.self)
            }
            """
        }
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Field(Byte2.self, count: 3) var values: InlineArray<4, UInt16>
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Field(Byte2.self, count: 3) var values: InlineArray<4, UInt16>
                ┬──────────────────────────────────────────────────────────────
                ╰─ 🛑 'values': @Field(count: 3) for an array of 4
            }
            """
        }
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Field(count: 2) var counts: InlineArray<2, UInt16>
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Field(count: 2) var counts: InlineArray<2, UInt16>
                ┬──────────────────────────────────────────────────
                ╰─ 🛑 'counts': an array of integers names their width: @Field(Byte4.self, count: …)
            }
            """
        }
        assertMacro {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Field(Byte.self, .bigEndian) var byte: UInt8
            }
            """
        } diagnostics: {
            """
            @BinaryRecord(.littleEndian)
            struct Record {
                @Field(Byte.self, .bigEndian) var byte: UInt8
                ┬────────────────────────────────────────────
                ╰─ 🛑 'byte': a single byte has no byte order
            }
            """
        }
    }

    @Test func misuses() {
        assertMacro {
            """
            @BinaryRecord
            struct Record {
                @Magic(Byte4.self, oneOf: 1, 2) var magic: Int
            }
            """
        } diagnostics: {
            """
            @BinaryRecord
            struct Record {
                @Magic(Byte4.self, oneOf: 1, 2) var magic: Int
                ┬─────────────────────────────────────────────
                ╰─ 🛑 'magic': numbers as a magic need the record's byte order; in a record read in the cursor's order, give their bytes (oneOf: "…")
            }
            """
        }
        assertMacro {
            """
            let set = #asciiSet("é")
            """
        } diagnostics: {
            """
            let set = #asciiSet("é")
                      ┬──────────────
                      ╰─ 🛑 #asciiSet's characters must be ASCII
            """
        }
    }
}
