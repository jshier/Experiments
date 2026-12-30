# ``Bytes``

Parse and write binary formats field by field, at bit or byte granularity, at memory speed.

## Overview

`Bytes` reads binary data from memory you already have (a `RawSpan` or `Span<UInt8>`) and writes it into
memory you provide (a `MutableRawSpan`, `MutableSpan<UInt8>`, `OutputSpan<UInt8>`, or `OutputRawSpan`), or
into a new array, without copying or allocating along the way. Fields are typed by their shape in the data,
not by an integer type you have to pick and byte-swap yourself, and the bits inside a byte have names:

```swift
var reader = BigEndianBytesReader(packet.span)
try reader.expect(0x504B_0304 as UInt32)                      // a signature
let version = try reader.read(UInt16.self)                    // two bytes, in the reader's byte order
let length = try reader.read(Int.self, as: Byte3.self)        // an Int, from 3 bytes
let flags = try reader.read(Byte.self)                        // a byte of flags
let isRetained = flags[PacketFlags.retained]                  // a named flag
let qos = try flags.value(of: PacketFlags.qos)                // an enum with integer raw values, from 2 bits
```

Writing mirrors reading:

```swift
let bytes = try [UInt8](byteCapacity: 64, mode: BigEndianBytes.self) { (writer) throws(BytesError) in
    try writer.write(0x504B_0304 as UInt32)
    try writer.write(20 as UInt16)
    try writer.write(Byte {
        $0[PacketFlags.retained] = true
        $0[PacketFlags.qos] = qos
    })
}
```

(`PacketFlags` declares each field once: `static var retained: BitFlag { BitFlag(bit: 4) }`,
`static var qos: BitField<QualityOfService> { BitField(bits: 2...3) }`. The `BytesMacros` product's
`@BitFields` and `@BinaryRecord` generate that, and the reading and writing of whole records, from a
struct's properties.) A reader with an explicit order, `AlignedBytesReader` with `read(Byte2.self,
.littleEndian)`, suits formats that mix byte orders, and ``BytesReader`` reads fields of any bit width at any
bit position (`read(Nibble.self)`, `read(Bool.self)`, `read(Crumb.self)`).

The cursors are `~Copyable` and `~Escapable`: they can't outlive the memory they work on, and a position
can't be duplicated by accident. A read or write that throws consumes or writes nothing and leaves the
cursor where it was (section writers may leave bytes ahead of it).

``BytesReader`` and ``BytesWriter`` are bit-addressable: sub-byte fields can sit anywhere in the stream. For
formats whose stream is whole bytes, ``AlignedBytesReader`` and ``AlignedBytesWriter`` have the same byte-level
API without the bit state (and so compile to less); see ``BytesCursorMode``. When one byte order serves the
whole format, ``BigEndianBytesReader``, ``LittleEndianBytesReader``, and the matching writers read and write
integers by type without an order at each call. `[UInt8](alignedByteCapacity:writing:)` and
`withAlignedBytesWriter` give the aligned writer, `[UInt8](byteCapacity:mode:writing:)` a byte-ordered one
(`mode: BigEndianBytes.self`), and `[UInt8](byteCapacity:writing:)` and `withBytesWriter` the bit-addressable
one.

Fixed structures read and write themselves as records (``BinaryParsable``, ``BinaryWritable``,
``FixedSizeBinary``), in one call with one bounds check; formats that name their byte order in their first
bytes (ELF, PCAPNG, TIFF) declare records in the cursor's order (``ByteOrderedParsable``), compiled once per
order. ``Padding`` and ``Reserved`` fields skip bytes or require them to be zero. The macros that generate
records live in the `BytesMacros` product. Lengths, widths, and terminators that come from the data are read
as the data says, and fail as data does: a negative length, a width outside 1 through 8, or a missing
terminator throws instead of trapping. Streams go through ``ByteTransform`` stages composed into a ``Pipeline``; the
`BytesAsync` product has their `async` counterparts and the parallel codecs' asynchronous entry points.
<doc:WritingParsers> builds a format both ways.

Every operation is `@inlinable` and compiles to what you'd write by hand: a byte-aligned `Byte4` read is
one bounds check and one load, and loops over values (`forEach`, generating writes, and loops of single
reads) are vectorized. On an M3 Ultra, power-of-two widths and `InlineArray`-backed custom types read and
write at a single core's memory bandwidth; with all cores, nearly every width reaches the CPU's memory
ceiling. `Benchmarks/RESULTS.md` has the measurements.

Beyond the types below, `Bytes` extends the standard library (DocC can't link these extension members):
`[UInt8](byteCapacity:writing:)`, `[UInt8](alignedByteCapacity:writing:)`, `[UInt8](byteCapacity:mode:writing:)`,
`append(byteCapacity:writing:)`, `append(alignedByteCapacity:writing:)`, `append(byteCapacity:mode:writing:)`, `[UInt8](copying:)`, `append(copying:)`,
`append(_:as:)` (an integer in an ``IntegerEncoding``, for test data), and
`withOutputRawSpan(overwritingFrom:_:)` on `Array` (the last also on `MutableSpan<UInt8>` and
`MutableRawSpan`); `[UInt8](hexadecimal:)`, `append(hexadecimal:)`, and `String(hexadecimal:uppercase:)` for hexadecimal text;
`String(utf8Capacity:writing:)`, which passes an ``AlignedBytesWriter``;
`withBytesWriter`, `withAlignedBytesWriter`, and `withBytesWriter(mode:_:)` on `OutputSpan` and `OutputRawSpan`;
`withLentBytes(_:)` on `RawSpan` and `MutableRawSpan`, and `withLentFreeCapacity(_:)` on `OutputRawSpan` (see ``LentBytes``); `append(copying:)` and
`withFreeCapacity(byteCount:_:)` on `OutputRawSpan`; `withOutputRawSpan(initializedCount:_:)` on
`UnsafeMutableRawBufferPointer`; `isASCIIBlank` on `UInt8` and `trimmingASCIIBlanks()` on `RawSpan`; `copyBytes(from:toByteOffset:)` and
`copyBytes(within:toByteOffset:)` on `MutableRawSpan` and `MutableSpan<UInt8>`; one value at an offset without a
cursor, `read(_:_:at:)` (a byte group, or a record in a byte order) and `read(_:at:)` (a record), and `bytes(from:)`
(empty past the end) on `RawSpan`; `hasPrefix`, `hasSuffix`,
`bytesEqual`, `containsByte(where:)`, `isASCII`, `countBytes(where:)` and `countBytes(_:_:)` (two counts in one pass), `firstByteOffset(where:)`, `firstByteOffset(where:from:)`,
`firstByteOffset(of:from:)` (a byte group or a span of any length), `lastByteOffset(of:in:)` (a backward scan for a byte),
`commonPrefixLength(at:and:from:maxLength:)`,
and its unchecked form `unsafeCommonPrefixLength` on `RawSpan`; `byteBlock(at:)` and `byteBlock(at:padding:)` on `RawSpan`
(see ``ByteBlock``); `chunks(of:)` on `RawSpan`, its whole fixed-size chunks as a typed view (`InlineArray<n, UInt8>`
elements, which ``ByteBlock/init(_:)`` takes for 64); `UTF8Span(validating:)` and
`UTF8Span(validating:excluding:)` (ASCII inline, anything else with SIMD table lookups, about 16 GB/s against the
standard library's 2), and `utf8ValidPrefixByteCount` on `RawSpan` (how many leading bytes are whole, valid
characters); and bit
helpers on `FixedWidthInteger`: `[bit:]`, `[bits:]`, `[Bits<N>.self, at:]`, `bits(from:upTo:)`,
`bits(from:count:)`, `keepingLowBits(_:)`, `lowBitMask(_:)`, `signedBits(_:as:)`, and `matches(_:mask:)`, and
`init(asciiDigits:)` for a number already delimited (`asciiDigitRun(at:)` on `RawSpan` finds where one ends), and `prefixXOR` on `UInt64` (what's between quotes, from a mask of them).

## Topics

### Essentials

- <doc:UnderstandingTheTypes>
- <doc:WritingParsers>
- ``BytesReader``
- ``BytesWriter``
- ``AlignedBytesReader``
- ``AlignedBytesWriter``
- ``BigEndianBytesReader``
- ``BigEndianBytesWriter``
- ``LittleEndianBytesReader``
- ``LittleEndianBytesWriter``
- ``BytesError``
- ``LocatedBytesError``
- ``CancellableError``
- ``GenericBytesReader/located(_:)``
- ``GenericBytesReader/located(_:in:)``
- ``GenericBytesReader/atomically(_:)``
- ``rethrowing(as:_:)``
- ``rethrowingAsync(as:_:)``

### Streams, regions, and alignment

- ``GenericBytesReader/ifComplete(_:)``
- ``GenericBytesReader/readSectionIfComplete(byteCount:)``
- ``GenericBytesReader/expectIfComplete(_:mask:)``
- ``GenericBytesReader/bytes(since:)``
- ``GenericBytesReader/expectChecksum(_:since:equals:)``
- ``GenericBytesReader/skip(toMultipleOf:relativeTo:)``

### Field types

- ``Bits``
- ``Bit``
- ``Crumb``
- ``Nibble``
- ``Byte``
- ``ByteGroup``
- ``Byte2``
- ``Byte3``
- ``Byte4``
- ``Byte5``
- ``Byte6``
- ``Byte7``
- ``Byte8``
- ``Byte9``
- ``Byte10``
- ``Byte11``
- ``Byte12``
- ``Byte13``
- ``Byte14``
- ``Byte15``
- ``Byte16``
- ``ByteRepresentable``

### Named bit fields

- ``BitFlag``
- ``BitField``
- ``BitPattern``

### Records

- ``BinaryParsable``
- ``BinaryWritable``
- ``FixedSizeBinary``
- ``ByteOrderedParsable``
- ``ByteOrderedWritable``
- ``Padding``
- ``Reserved``
- ``GenericBytesReader/readArray(of:count:)-1nu7h``
- ``GenericBytesReader/readArray(of:count:)-1epnw``
- ``GenericBytesReader/read(_:asField:_:)-(I.Type,_,_)``
- ``GenericBytesReader/read(_:asField:_:)-(R.Type,_,_)``

### Variable-size data

- ``IntegerEncoding``
- ``LEB128``
- ``QUICVarint``
- ``GenericBytesReader/read(sectionPrefixedBy:_:includingPrefix:)``
- ``GenericBytesReader/read(utf8PrefixedBy:_:)``
- ``GenericBytesReader/read(bytesTerminatedBy:maxByteCount:)``
- ``GenericBytesReader/read(utf8TerminatedBy:maxByteCount:)``
- ``GenericBytesReader/read(bytesPaddedTo:padding:)``
- ``GenericBytesReader/read(utf8PaddedTo:padding:)``
- ``GenericBytesReader/read(utf16TerminatedBy:_:)``
- ``GenericBytesReader/forEachRecord(tag:length:_:paddedTo:stoppingAtIncompleteRecord:_:)``
- ``GenericBytesReader/forEachRecord(prefixedBy:_:includingPrefix:_:)``
- ``GenericBytesReader/read(_:byteCount:_:)``
- ``GenericBytesReader/read(_:signedByteCount:_:)``
- ``GenericBytesWriter/write(sectionPrefixedBy:_:_:)``
- ``GenericBytesWriter/write(_:terminatedBy:)-(UTF8Span,_)``
- ``GenericBytesWriter/write(_:byteCount:_:)``
- ``GenericBytesWriter/write(_:signedByteCount:_:)``

### ASCII: tags, characters, and digits

- ``ByteGroup/init(ascii:)``
- ``ByteGroup/init(stringLiteral:)``
- ``Bits/init(unicodeScalarLiteral:)``
- ``GenericBytesWriter/write(_:)-(StaticString)``
- ``GenericBytesReader/expect(_:)-(StaticString)``
- ``GenericBytesReader/expect(_:_:)``
- ``GenericBytesReader/read(_:asciiDigits:)``
- ``GenericBytesReader/read(_:asciiDigitsUpTo:)``
- ``GenericBytesReader/read(_:asciiOctalDigits:)``
- ``GenericBytesReader/read(_:asciiOctalField:)``
- ``GenericBytesReader/read(_:asciiHexDigitsUpTo:)``
- ``GenericBytesWriter/write(_:asciiDigits:)``
- ``Bits/init(ascii:)``
- ``ASCIISet``
- ``ByteLanes/matching(_:)-(ASCIISet)``
- ``ByteLanes/notMatching(_:)``

### Hexadecimal text

- ``GenericBytesWriter/write(hexadecimal:uppercase:)``

### Code pages

- ``UTF16Text``
- ``CodePage437``
- ``CodePage932``
- ``CodePage1252``

### Dates and times

- ``Timestamp``
- ``UTCDateTime``
- ``TimeZoneRules``

### Scanning and shuffling 16 bytes at once

- ``ByteLanes``
- ``ByteMatches``
- ``ByteBlock``
- ``ByteLanes/matching(in:)``
- ``ByteLanes/asciiLowercased``
- ``ByteMatches/lastIndex``
- ``ByteLanes/asciiDigits``
- ``ByteLanes/lookup(in:)-(SIMD16<UInt8>)``
- ``ByteLanes/lookup(in:)-(((SIMD16<UInt8>,SIMD16<UInt8>,SIMD16<UInt8>,SIMD16<UInt8>),(SIMD16<UInt8>,SIMD16<UInt8>,SIMD16<UInt8>,SIMD16<UInt8>),(SIMD16<UInt8>,SIMD16<UInt8>,SIMD16<UInt8>,SIMD16<UInt8>),(SIMD16<UInt8>,SIMD16<UInt8>,SIMD16<UInt8>,SIMD16<UInt8>)))``
- ``ByteLanes/deinterleave(_:_:_:)``
- ``ByteLanes/interleave(_:_:_:)``
- ``ByteLanes/distance(to:)``
- ``ByteLanes/average(with:)``
- ``ByteLanes/least(_:)``
- ``ByteLanes/isAtMost(_:)``
- ``ByteLanes/isEqual(to:)``
- ``ByteLanes/select(_:_:)``
- ``ByteLanes/movedUp(by:after:)``
- ``ByteLanes/transposingWords(_:_:_:_:)``
- ``ByteLanes/transposingDoubleWords(_:_:)``

### Buffers and copies

- ``ByteBuffer``
- ``SpareBuffers``
- ``ReceiveWindow``
- ``RawStorage``
- ``LentBytes``
- ``LentMutableSpan``
- ``LentMutableBytes``

### Decoders, encoders, and checksums

- ``BitBuffer``
- ``BitRegister``
- ``BitWriter``
- ``HuffmanTable``
- ``HuffmanTable/CanonicalCode``
- ``CRC32``
- ``CRC32/byteTable``
- ``CRC32/updateRegister(_:word:)``
- ``CRC32/updateRegister(_:bytes:)``
- ``CarrylessFold``
- ``CRC16ARC``
- ``Adler32``
- ``InternetChecksum``
- ``RunningChecksum``
- ``CombinableChecksum``

### Pipelines

- ``ByteTransform``
- ``ResettableByteTransform``
- ``InPlaceByteTransform``
- ``Pipeline``
- ``FusedPipeline``
- ``TransformFlush``
- ``TransformStatus``
- ``TransformProgress``
- ``ContentFlow``
- ``ContentCheck``
- ``ContentWindow``
- ``PromotedTransform``
- ``PromotedInPlaceTransform``
- ``MappedErrorTransform``

### Order and cursor modes

- ``BitOrder``
- ``StaticBitOrder``
- ``MostSignificantFirst``
- ``LeastSignificantFirst``
- ``BytesCursorMode``
- ``BitAddressable``
- ``ByteAligned``
- ``ByteAlignedCursorMode``
- ``ByteOrderedCursorMode``
- ``BigEndianBytes``
- ``LittleEndianBytes``
- ``GenericBytesReader``
- ``GenericBytesWriter``

### Iteration

- ``ByteGroupValues``
- ``BitsValues``
