@_exported public import Bytes

// The `BytesMacros` product: `@BitFields` and `@BinaryRecord` (with their `@Flag` and `@Field` markers), kept out
// of the `Bytes` product so it needs no swift-syntax. Everything they generate can be written by hand with
// `BinaryParsable`, `BinaryWritable`, `FixedSizeBinary`, and `BitFlag`/`BitField`.

// MARK: - Packed flags

/// A struct of flags and fields packed into one value, read and written in one call.
///
/// ```swift
/// @BitFields(Byte.self, reserved: 0...0)
/// struct ConnectFlags {
///     @Flag(bit: 7) var userName: Bool
///     @Flag(bit: 6) var password: Bool
///     @Flag(bit: 5) var willRetain: Bool
///     @Field(bits: 3...4) var willQoS: QualityOfService     // an enum with UInt8 raw values
///     @Flag(bit: 2) var will: Bool
///     @Flag(bit: 1) var cleanStart: Bool
/// }
///
/// let flags = try reader.read(ConnectFlags.self)        // throws for a reserved bit set, or QoS 3
/// try writer.write(flags)
/// ```
///
/// Generates a memberwise initializer, `init(rawValue:) throws(BytesError)` (every field decoded, the
/// reserved bits checked, then the type's own `validate()` if it declares one, so a parsed value and one built
/// from a raw value pass the same checks), `rawValue`, and conformances to `BinaryParsable`, `BinaryWritable`, and
/// `FixedSizeBinary`. Every stored property is a field: `@Flag` for a `Bool`, `@Field` for an integer, a
/// `Bits` type, or a `RawRepresentable` enum. Positions count from the least significant bit, 0; the
/// `…FromMostSignificant` forms count from the other end, as specifications that draw bit 0 on the left do.
///
/// Each field compiles to the shift and mask written by hand.
///
/// Over `UInt16`, `UInt32`, or `UInt64` without a byte order, the value is stored in the byte order of the
/// cursor that reads it, as in a `@BinaryRecord` without one: the conformances are then `ByteOrderedParsable`
/// and `ByteOrderedWritable`, read from ``BigEndianBytesReader`` and ``LittleEndianBytesReader``.
///
/// - Parameters:
///   - storage: The packed value's type: `Byte.self` or `UInt8.self` for one byte; `UInt16.self`,
///     `UInt32.self`, or `UInt64.self` for one in the cursor's byte order.
///   - reserved: Bit ranges that must be 0.
@attached(member, names: named(init), named(rawValue))
@attached(extension, conformances: BinaryParsable, BinaryWritable, ByteOrderedParsable, ByteOrderedWritable, FixedSizeBinary,
          names: named(init(parsing:)), named(write(to:)), named(byteCount))
public macro BitFields(_ storage: Any.Type, reserved: ClosedRange<Int>...) =
    #externalMacro(module: "BytesMacrosPlugin", type: "BitFieldsMacro")

/// A struct of flags and fields packed into a `UInt16`, `UInt32`, or `UInt64` stored in `byteOrder`.
///
/// ```swift
/// @BitFields(UInt16.self, .littleEndian)
/// struct DOSDate {
///     @Field(bits: 9...15) var yearsSince1980: Int
///     @Field(bits: 5...8) var month: Int
///     @Field(bits: 0...4) var day: Int
/// }
/// ```
///
/// - Parameters:
///   - storage: The packed value's type.
///   - byteOrder: The byte order it's stored in.
///   - reserved: Bit ranges that must be 0.
@attached(member, names: named(init), named(rawValue))
@attached(extension, conformances: BinaryParsable, BinaryWritable, FixedSizeBinary, names: named(init(parsing:)), named(write(to:)), named(byteCount))
public macro BitFields(_ storage: Any.Type, _ byteOrder: ByteOrder, reserved: ClosedRange<Int>...) =
    #externalMacro(module: "BytesMacrosPlugin", type: "BitFieldsMacro")

/// A one-bit flag of a `@BitFields` struct, at `bit`, counting from the least significant (0).
@attached(peer)
public macro Flag(bit: Int) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A one-bit flag of a `@BitFields` struct that must be `expected`: decoding another value throws
/// `BytesError.mismatch`, and the memberwise initializer defaults to it.
@attached(peer)
public macro Flag(bit: Int, expecting expected: Bool) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A one-bit flag of a `@BitFields` struct, counting from the most significant bit (0), that must be `expected`.
@attached(peer)
public macro Flag(bitFromMostSignificant: Int, expecting expected: Bool) =
    #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A field of a `@BitFields` struct covering `bits` that must hold `expected`: a version number the parser
/// requires. Decoding another value throws `BytesError.mismatch`; the memberwise initializer defaults to it.
@attached(peer)
public macro Field<T>(bits: ClosedRange<Int>, expecting expected: T) =
    #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A field of a `@BitFields` struct covering `bits`, counting from the most significant bit (0), that must hold
/// `expected`.
@attached(peer)
public macro Field<T>(bitsFromMostSignificant: ClosedRange<Int>, expecting expected: T) =
    #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A one-bit flag of a `@BitFields` struct, counting from the most significant bit (0).
@attached(peer)
public macro Flag(bitFromMostSignificant: Int) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A field of a `@BitFields` struct covering `bits`, counting from the least significant bit (0).
@attached(peer)
public macro Field(bits: ClosedRange<Int>) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A field of a `@BitFields` struct covering `bits`, counting from the most significant bit (0).
@attached(peer)
public macro Field(bitsFromMostSignificant: ClosedRange<Int>) =
    #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

// MARK: - Records

/// A record of fixed fields in order, read and written in one call.
///
/// ```swift
/// @BinaryRecord(.littleEndian)
/// struct LocalFileHeader {
///     @Field(Byte4.self, expecting: 0x0403_4B50) var signature: UInt32
///     @Field(Byte2.self) var versionNeeded: Int
///     var flags: GeneralPurposeFlags                     // a @BitFields type, or another record
///     @Field(Byte2.self) var method: CompressionMethod   // an enum with integer raw values
///     @Field(Byte4.self) var crc32: UInt32
///     …
/// }
///
/// let header = try reader.read(LocalFileHeader.self)
/// ```
///
/// Generates a memberwise initializer (a field's expected value is its default), `byteCount` (the fields'
/// sizes summed, a constant), and conformances to `BinaryParsable`, `BinaryWritable`, and `FixedSizeBinary`.
/// Reading takes the record's bytes with one bounds check, then each field once, from a cursor whose length
/// the optimizer knows, so the fields' own checks fold away; a field with an expected value throws
/// `BytesError.mismatch` for another, and the record consumes nothing when it throws.
///
/// Fields:
/// - `@Field(Byte4.self)` and the other byte groups, through `Byte16`; `@Field(Byte.self)` for one byte.
/// - Integers: `Int` and the unsigned types read the field's unsigned value (throwing
///   `BytesError.invalidValue` if it doesn't fit); `Int8` through `Int64` read it as two's complement.
/// - Enums with integer raw values, through their raw values.
/// - Without `@Field`: a nested record, a `@BitFields` type, or anything `BinaryParsable`, `BinaryWritable`, and
///   `FixedSizeBinary`. `Padding<Byte7>` skips bytes and `Reserved<Byte2>` requires them to be zero; both
///   store nothing, and default in the initializer.
///
/// - `Float` and `Double`: `@Field(Byte4.self)` and `@Field(Byte8.self)`, by bit pattern.
/// - Any other type (a type alias, an enum, an option set): through `read(_:asField:_:)`, an integer by its
///   signedness as above, anything else through its raw value.
/// - `@Field(Byte4.self, .bigEndian)`: a field in its own byte order, in a record of any order.
/// - `@Field(Byte4.self, count: 16) var x: InlineArray<16, UInt32>`: a fixed count of fields; `@Field(count: 4)
///   var partitions: InlineArray<4, Partition>` a fixed count of nested records.
///
/// A type's own `validate() throws(BytesError)` is called after the fields are read, inside the region that
/// rewinds: a value the format rules out consumes nothing (`FixedSizeBinary` declares a default that checks
/// nothing). When the first field is a `@Magic`, the record also gets `static func hasMagic(_: RawSpan) -> Bool`,
/// for telling formats apart before parsing one.
///
/// - Parameter byteOrder: The byte order of the record's integer fields.
@attached(member, names: named(init), named(byteCount), named(hasMagic))
@attached(extension, conformances: BinaryParsable, BinaryWritable, FixedSizeBinary, names: named(init(parsing:)), named(write(to:)))
public macro BinaryRecord(_ byteOrder: ByteOrder) = #externalMacro(module: "BytesMacrosPlugin", type: "BinaryRecordMacro")

/// A record of fixed fields in order whose integers are in the byte order of the cursor that reads it: for
/// formats that name their byte order in their first bytes (ELF, PCAPNG, TIFF), so one declaration serves both.
///
/// ```swift
/// @BinaryRecord
/// struct ProgramHeader64 {
///     @Field(Byte4.self) var type: SegmentType
///     @Field(Byte4.self) var flags: UInt32
///     @Field(Byte8.self) var offset: UInt64
///     …
/// }
///
/// static func parse<Mode: ByteOrderedCursorMode>(_ reader: inout GenericBytesReader<Mode>) throws(BytesError) -> … {
///     let header = try reader.read(ProgramHeader64.self)
/// }
/// ```
///
/// As `@BinaryRecord(_:)` in every other way, but the conformances are `ByteOrderedParsable` and
/// `ByteOrderedWritable`: such a record is read from ``BigEndianBytesReader`` or ``LittleEndianBytesReader``
/// (or generic code over ``ByteOrderedCursorMode``), each specialized with its order a constant. Reading it from
/// any other cursor doesn't compile. Nested records and `@BitFields` types without a byte order are read in
/// the same order.
@attached(member, names: named(init), named(byteCount), named(hasMagic))
@attached(extension, conformances: ByteOrderedParsable, ByteOrderedWritable, FixedSizeBinary, names: named(init(parsing:)), named(write(to:)))
public macro BinaryRecord() = #externalMacro(module: "BytesMacrosPlugin", type: "BinaryRecordMacro")

/// A field of a `@BinaryRecord` stored as `group` (`Byte.self`, `Byte2.self`, `Byte4.self`, …).
@attached(peer)
public macro Field(_ group: Any.Type) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A field of a `@BinaryRecord` stored as `group` that must hold `expected`: a signature or magic number.
///
/// Spell an enum case with its type, `expecting: Kind.positive`: the macro's `T` isn't the property's type, so
/// `.positive` has nothing to be looked up in.
@attached(peer)
public macro Field<T>(_ group: Any.Type, expecting expected: T) =
    #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A field of a `@BinaryRecord` stored as `group` in `byteOrder`, whatever the record's: a big-endian field in a
/// little-endian format, or a fixed-order field in a record read in the cursor's order.
@attached(peer)
public macro Field(_ group: Any.Type, _ byteOrder: ByteOrder) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A field of a `@BinaryRecord` stored as `group` in `byteOrder` that must hold `expected`.
@attached(peer)
public macro Field<T>(_ group: Any.Type, _ byteOrder: ByteOrder, expecting expected: T) =
    #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// `count` consecutive fields of a `@BinaryRecord`, each stored as `group`: an `InlineArray<count, Element>`
/// property of integers, floats, or enums (`@Field(Byte4.self, count: 16) var directories: InlineArray<16, UInt32>`).
@attached(peer)
public macro Field(_ group: Any.Type, count: Int) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// `count` consecutive fields of a `@BinaryRecord`, each stored as `group` in `byteOrder`.
@attached(peer)
public macro Field(_ group: Any.Type, _ byteOrder: ByteOrder, count: Int) =
    #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// `count` consecutive nested records of a `@BinaryRecord`: an `InlineArray<count, Record>` property
/// (`@Field(count: 4) var partitions: InlineArray<4, Partition>`).
@attached(peer)
public macro Field(count: Int) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A field of a `@BinaryRecord` written as exactly `digits` ASCII octal digits, most significant first (cpio's odc
/// headers, tar's): an integer property, read with `read(_:asciiOctalDigits:)` and written with leading zeros. 1 to 21
/// digits.
@attached(peer)
public macro Field(octal digits: Int) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A field of a `@BinaryRecord` written as exactly `digits` ASCII hexadecimal digits, most significant first, either
/// case (cpio's newc headers): an integer property, read with `read(_:asciiHexDigits:)` and written in lowercase with
/// leading zeros. 1 to 16 digits.
@attached(peer)
public macro Field(hex digits: Int) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

// MARK: - Magic numbers

/// A `@BinaryRecord`'s constant bytes, spelled in ASCII: `@Magic(ascii: "xar!") var magic: Magic`. Escapes are the
/// string's (`"ustar\0"`); the text must be ASCII, 1 to 16 bytes. Reading other bytes throws `BytesError.mismatch`;
/// writing writes these. The property, of type `Magic`, stores nothing and defaults in the memberwise initializer.
@attached(peer)
public macro Magic(ascii: String) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A `@BinaryRecord`'s constant bytes, in memory order: `@Magic(bytes: 0x1F, 0x8B) var magic: Magic`.
@attached(peer)
public macro Magic(bytes: UInt8...) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// A `@BinaryRecord`'s constant number, stored as `group` in the record's byte order: `@Magic(Byte4.self,
/// 0x0403_4B50) var signature: Magic` (ZIP's local header, "PK\3\4" in a file). Only in a record with a byte order:
/// in one read in the cursor's order, the bytes would depend on the cursor.
@attached(peer)
public macro Magic(_ group: Any.Type, _ value: Int) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// One of several constant byte sequences of the same width, in ASCII: `@Magic(oneOf: "AA01", "YAA1")`. On a
/// `Magic` property, any is accepted and the first is written; on an `Int` property (or an enum with `Int` raw
/// values 0, 1, …), the alternative's index is stored and its bytes written back. Others throw
/// `BytesError.mismatch`.
@attached(peer)
public macro Magic(oneOf alternatives: String...) = #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

/// One of several constant numbers stored as `group` in the record's byte order: `@Magic(Byte4.self, oneOf:
/// 0xFEED_FACE, 0xFEED_FACF)`. Stored as `@Magic(oneOf:)` stores text alternatives; only in a record with a byte
/// order.
@attached(peer)
public macro Magic(_ group: Any.Type, oneOf alternatives: UInt64...) =
    #externalMacro(module: "BytesMacrosPlugin", type: "FieldMarkerMacro")

// MARK: - ASCII sets

/// An `ASCIISet` of `characters`, written out as its 16-byte table at compile time:
/// `static let delimiters = #asciiSet("\"(),/:;<=>?@[\\]{}")`. The characters must be ASCII.
@freestanding(expression)
public macro asciiSet(_ characters: String) -> ASCIISet = #externalMacro(module: "BytesMacrosPlugin", type: "ASCIISetMacro")
