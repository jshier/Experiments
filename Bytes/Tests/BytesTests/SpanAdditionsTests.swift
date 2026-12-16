import Bytes
import BytesTestSupport
import Testing

/// `integer(at:byteCount:_:)`, the `StaticString` prefix compares, `isAllZeros`, and `Padding`/`Reserved` of any size.
@Suite struct SpanAdditionsTests {
    /// The field byte by byte, as the loops it replaced read it.
    static func expected(_ bytes: [UInt8], at offset: Int, count: Int, _ byteOrder: ByteOrder) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<count {
            let byte = UInt64(bytes[offset + index])
            switch byteOrder {
            case .bigEndian: value = value << 8 | byte
            case .littleEndian: value |= byte << UInt64(8 * index)
            }
        }
        return value
    }

    /// Every offset and width in spans of 0 through 20 bytes (shorter than a load, ending at one, longer), both orders:
    /// the start-aligned load, the end-aligned one, and the byte loop all agree with the bytes.
    /// Each span starts 0 through 7 bytes into its buffer (unaligned bases), with other bytes before and after it.
    @Test func integerAtEveryOffsetAndWidth() {
        var random = SplitMix64(seed: 0x1D7E)
        for length in 0...20 {
            for base in 0..<8 {
                let buffer = (0..<(base + length + 8)).map { _ in UInt8(truncatingIfNeeded: random.next()) }
                let bytes = Array(buffer[base..<(base + length)])
                for offset in 0...length {
                    for count in 0...min(8, length - offset) {
                        for order in [ByteOrder.bigEndian, .littleEndian] {
                            let value = Self.integer(buffer, base: base, length: length, at: offset, count: count, order)
                            #expect(
                                value == Self.expected(bytes, at: offset, count: count, order),
                                "\(length) \(base) \(offset) \(count) \(order)"
                            )
                        }
                    }
                }
            }
        }
    }

    static func integer(_ buffer: [UInt8], base: Int, length: Int, at offset: Int, count: Int, _ order: ByteOrder) -> UInt64 {
        buffer.span.bytes.extracting(base..<(base + length)).integer(at: offset, byteCount: count, order)
    }

    /// A width past 8, a negative one, or bytes past the end trap.
    @Test func integerOutsideTheSpanTraps() async {
        await #expect(processExitsWith: .failure) {
            let bytes = [UInt8](repeating: 1, count: 16)
            _ = bytes.span.bytes.integer(at: 0, byteCount: 9, .bigEndian)
        }
        await #expect(processExitsWith: .failure) {
            let bytes = [UInt8](repeating: 1, count: 16)
            _ = bytes.span.bytes.integer(at: 10, byteCount: 7, .littleEndian)
        }
        await #expect(processExitsWith: .failure) {
            let bytes = [UInt8](repeating: 1, count: 16)
            _ = bytes.span.bytes.integer(at: -1, byteCount: 2, .bigEndian)
        }
        await #expect(processExitsWith: .failure) {
            let bytes = [UInt8](repeating: 1, count: 4)
            _ = bytes.span.bytes.integer(at: 0, byteCount: -1, .bigEndian)
        }
    }

    // `#expect` can't take a `RawSpan` receiver apart: the checks go through these.
    static func hasPrefix(_ bytes: [UInt8], first count: Int? = nil, _ text: StaticString) -> Bool {
        bytes.span.bytes.extracting(first: count ?? bytes.count).hasPrefix(text)
    }

    static func isPrefix(_ bytes: [UInt8], first count: Int? = nil, of text: StaticString) -> Bool {
        bytes.span.bytes.extracting(first: count ?? bytes.count).isPrefix(of: text)
    }

    static func isAllZeros(_ bytes: [UInt8], base: Int = 0, length: Int? = nil) -> Bool {
        bytes.span.bytes.extracting(base..<(base + (length ?? bytes.count - base))).isAllZeros
    }

    /// A one-character literal is a `Byte`, so a non-ASCII one goes through `StaticString` by name: its UTF-8 bytes.
    @Test func nonASCIITextAsStaticString() {
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF, 0x41]
        #expect(Self.hasPrefix(bom, "\u{FEFF}" as StaticString))
        #expect(!Self.hasPrefix(bom, "é" as StaticString))
        #expect(Self.isPrefix([0xC3], of: "é" as StaticString))
    }

    /// Without `as StaticString`, the literal is a `Byte`, and a non-ASCII one traps (not a wrong comparison).
    @Test func nonASCIIByteLiteralTraps() async {
        await #expect(processExitsWith: .failure) {
            let bytes: [UInt8] = [0xC3, 0xA9]
            _ = bytes.span.bytes.hasPrefix("é")
        }
    }

    @Test func staticStringPrefixes() {
        let text: [UInt8] = Array("StuffIt (c)1997-2001 Aladdin Systems, Inc.".utf8)
        #expect(Self.hasPrefix(text, "StuffIt (c)1997-"))
        #expect(Self.hasPrefix(text, ""))
        #expect(!Self.hasPrefix(text, "StuffIt (c)1998-"))
        #expect(!Self.hasPrefix(text, first: 5, "StuffIt"))
        #expect(Self.hasPrefix(text, "StuffIt (c)1997-2001 Aladdin Systems, Inc."))
        #expect(!Self.hasPrefix(text, "StuffIt (c)1997-2001 Aladdin Systems, Inc.!"))
        // `isPrefix(of:)`: the span is the text cut short, at every cut.
        let whole: StaticString = "StuffIt (c)1997-2001 Aladdin Systems, Inc."
        for cut in 0...text.count {
            #expect(Self.isPrefix(text, first: cut, of: whole), "\(cut)")
        }
        #expect(!Self.isPrefix(text, of: "StuffIt"))
        #expect(!Self.isPrefix(text, first: 20, of: "StuffIt (c)1997-2002 Aladdin"))
        // A difference at every position of a long text (the 16-byte blocks and the last, overlapping one).
        for position in 0..<text.count {
            var changed = text
            changed[position] ^= 0x20
            #expect(!Self.hasPrefix(changed, whole) && !Self.isPrefix(changed, of: whole), "\(position)")
        }
    }

    /// Every length to 40 at bases 0 through 7 of a buffer whose bytes around the span aren't zero.
    @Test func allZeros() {
        for length in 0...40 {
            for base in 0..<8 {
                var zeros = [UInt8](repeating: 0xFF, count: base + length + 16)
                for index in base..<(base + length) { zeros[index] = 0 }
                #expect(Self.isAllZeros(zeros, base: base, length: length), "\(length) \(base)")
                for position in base..<(base + length) {
                    var bytes = zeros
                    bytes[position] = 0x80 >> UInt8(position % 8)
                    #expect(!Self.isAllZeros(bytes, base: base, length: length), "\(length) \(base) \(position)")
                }
            }
        }
    }

    /// `Padding` and `Reserved` of more than 8 bytes (a scan and a fill) and up to 8 (one load and one store), checked
    /// for every count around the boundary.
    @Test func paddingAndReservedOfAnySize() throws {
        try Self.checkSizes(Padding<240>.self, Reserved<240>.self)
        try Self.checkSizes(Padding<17>.self, Reserved<17>.self)
        try Self.checkSizes(Padding<9>.self, Reserved<9>.self)
        try Self.checkSizes(Padding<8>.self, Reserved<8>.self)
        try Self.checkSizes(Padding<5>.self, Reserved<5>.self)
        try Self.checkSizes(Padding<1>.self, Reserved<1>.self)
        #expect(Padding<0>.byteCount == 0 && Reserved<0>.byteCount == 0)
    }

    static func checkSizes<P: BinaryParsable & BinaryWritable & FixedSizeBinary, R: BinaryParsable & BinaryWritable & FixedSizeBinary>(
        _ padding: P.Type, _ reserved: R.Type
    ) throws {
        let count = P.byteCount
        #expect(R.byteCount == count)
        // Written as zeros over other bytes, followed by a marker; nothing past them touched.
        let zeros = [UInt8](repeating: 0, count: count)
        var buffer = [UInt8](repeating: 0xEE, count: 2 * count + 1)
        var output = buffer.mutableSpan
        var writer = AlignedBytesWriter(&output)
        try writer.write(Self.parse(P.self, zeros))
        try writer.write(Self.parse(R.self, zeros))
        #expect(writer.byteOffset == 2 * count)
        _ = consume writer
        #expect(buffer[0..<(2 * count)].allSatisfy { $0 == 0 } && buffer[2 * count] == 0xEE)

        // Padding skips anything; Reserved refuses a nonzero byte anywhere, consuming nothing.
        for position in 0..<count {
            var bytes = [UInt8](repeating: 0, count: count + 1)
            bytes[position] = 1
            var reader = AlignedBytesReader(bytes.span.bytes)
            _ = try reader.read(P.self)
            #expect(reader.byteOffset == count)
            reader = AlignedBytesReader(bytes.span.bytes)
            #expect(throws: BytesError.invalidValue) { _ = try reader.read(R.self) }
            #expect(reader.byteOffset == 0)
        }
        // One byte short: both throw `insufficientData`.
        let short = [UInt8](repeating: 0, count: count - 1)
        var reader = AlignedBytesReader(short.span.bytes)
        #expect(throws: BytesError.insufficientData) { _ = try reader.read(P.self) }
        #expect(throws: BytesError.insufficientData) { _ = try reader.read(R.self) }
        #expect(reader.byteOffset == 0)
    }

    static func parse<T: BinaryParsable>(_ type: T.Type, _ bytes: [UInt8]) throws -> T {
        var reader = AlignedBytesReader(bytes.span.bytes)
        return try reader.read(T.self)
    }

    /// Up to 8 bytes work from any bit position, as the byte groups did: on a bit cursor, a reserved field after 3 bits.
    @Test func reservedAfterBits() throws {
        let bytes: [UInt8] = [0b1110_0000, 0, 0, 0b0001_1111]
        var reader = BytesReader(bytes.span)
        #expect(try reader.read(Bits<3>.self) == 0b111)
        _ = try reader.read(Reserved<3>.self)
        #expect(try reader.read(Bits<5>.self) == 0b11111)
        let nonzero: [UInt8] = [0b1110_0000, 0, 1, 0]
        var bad = BytesReader(nonzero.span)
        _ = try bad.read(Bits<3>.self)
        #expect(throws: BytesError.invalidValue) { _ = try bad.read(Reserved<3>.self) }
    }

    /// Off a byte boundary, on a bit cursor: written as zeros at any size (one store to 8 bytes, 8 at a time beyond);
    /// reserved bytes read to 16 (one load), any set bit among them refused.
    @Test func paddingAndReservedOffAByteBoundary() throws {
        try Self.checkAfterBits(Padding<1>.self, Reserved<1>.self)
        try Self.checkAfterBits(Padding<8>.self, Reserved<8>.self)
        try Self.checkAfterBits(Padding<9>.self, Reserved<9>.self)
        try Self.checkAfterBits(Padding<16>.self, Reserved<16>.self)
        try Self.checkAfterBits(Padding<17>.self, Reserved<17>.self, readsReserved: false)
        try Self.checkAfterBits(Padding<40>.self, Reserved<40>.self, readsReserved: false)
    }

    static func checkAfterBits<P: BinaryParsable & BinaryWritable & FixedSizeBinary, R: BinaryParsable & BinaryWritable & FixedSizeBinary>(
        _ padding: P.Type, _ reserved: R.Type, readsReserved: Bool = true
    ) throws {
        let count = P.byteCount
        let zeros = [UInt8](repeating: 0, count: count)
        let padding = try Self.parse(P.self, zeros), reservedValue = try Self.parse(R.self, zeros)
        // 3 bits, the gap, 5 bits: `count + 1` bytes, written over 0xEE.
        for value in [padding as any BinaryWritable, reservedValue as any BinaryWritable] {
            var buffer = [UInt8](repeating: 0xEE, count: count + 1)
            var output = buffer.mutableSpan
            var writer = BytesWriter(&output)
            try writer.write(Bits<3>(0b101))
            try Self.write(value, to: &writer)
            try writer.write(Bits<5>(0b11011))
            #expect(writer.byteOffset == count + 1)
            _ = consume writer
            _ = consume output
            #expect(buffer == [0b1010_0000] + [UInt8](repeating: 0, count: count - 1) + [0b0001_1011], "\(count)")
        }
        // Read back; padding skips any bits, reserved refuses any one set.
        var bytes = [UInt8](repeating: 0, count: count + 1)
        bytes[0] = 0b1010_0000
        bytes[count] = 0b0001_1011
        var reader = BytesReader(bytes.span)
        _ = try reader.read(Bits<3>.self)
        _ = try reader.read(P.self)
        #expect(try reader.read(Bits<5>.self) == 0b11011)
        guard readsReserved else { return }
        reader = BytesReader(bytes.span)
        _ = try reader.read(Bits<3>.self)
        _ = try reader.read(R.self)
        #expect(try reader.read(Bits<5>.self) == 0b11011)
        for bit in 3..<(3 + 8 * count) {
            var changed = bytes
            changed[bit / 8] |= 0x80 >> UInt8(bit % 8)
            var changedReader = BytesReader(changed.span)
            _ = try changedReader.read(Bits<3>.self)
            #expect(throws: BytesError.invalidValue, "\(count) \(bit)") { _ = try changedReader.read(R.self) }
        }
    }

    static func write(_ value: any BinaryWritable, to writer: inout BytesWriter) throws(BytesError) {
        try writer.write(value)
    }

    /// More than 16 reserved bytes off a byte boundary trap (the reader can't read ahead from a copy).
    @Test func longReservedOffAByteBoundaryTraps() async {
        await #expect(processExitsWith: .failure) {
            let bytes = [UInt8](repeating: 0, count: 32)
            var reader = BytesReader(bytes.span)
            _ = try reader.read(Bits<3>.self)
            _ = try reader.read(Reserved<17>.self)
        }
    }

    /// A negative size traps where a record adds it up.
    @Test func negativeSizesTrap() async {
        // `< -1>` needs its space (`<-` is one operator), which these two rules remove.
        // swiftformat:disable spaceAroundOperators spaceInsideGenerics
        await #expect(processExitsWith: .failure) { _ = Padding< -1>.byteCount }
        await #expect(processExitsWith: .failure) { _ = Reserved< -1>.byteCount }
        // swiftformat:enable spaceAroundOperators spaceInsideGenerics
    }
}
