import Bytes
import BytesTestSupport
import Testing

/// A deliberately naive bit-at-a-time model of the stream, to check `BytesReader` against.
struct ReferenceStream {
    let bytes: [UInt8]
    let order: BitOrder

    func bit(_ index: Int) -> UInt64 {
        let byte = bytes[index / 8]
        let shift = order == .mostSignificantFirst ? 7 - index % 8 : index % 8
        return UInt64(byte >> shift & 1)
    }

    /// `count` bits from bit `start`, first bit most significant (MSB-first) or least significant (LSB-first).
    func bits(_ count: Int, from start: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<count {
            switch order {
            case .mostSignificantFirst: value = value << 1 | bit(start + index)
            case .leastSignificantFirst: value |= bit(start + index) << index
            }
        }
        return value
    }

    /// `count` bytes from bit `start`, each byte the next 8 bits, as a little-endian integer.
    func bytes(_ count: Int, from start: Int) -> UInt128 {
        var value: UInt128 = 0
        for index in 0..<count {
            value |= UInt128(bits(8, from: start + 8 * index)) << (8 * index)
        }
        return value
    }
}

// MARK: - Bits

@Suite struct BitsTests {
    @Test func literals() {
        let bit: Bit = 1
        let crumb: Crumb = 0b10
        let nibble: Nibble = 0b1010
        let byte: Byte = 0b1111_0000
        let three: Bits<3> = 0b101
        let slash: Byte = "/"
        #expect(bit.rawValue == 1)
        #expect(crumb.rawValue == 2)
        #expect(nibble.rawValue == 10)
        #expect(byte.rawValue == 0xF0)
        #expect(three.rawValue == 5)
        #expect(slash == Byte(ascii: "/"))
        #expect(slash.rawValue == 0x2F)
        // A one-character literal is ASCII for a `Byte` (literal coercion), even a digit.
        #expect(Byte("1").rawValue == 0x31)
        let crlf: Byte2 = "\r\n"
        #expect(crlf == Byte2(ascii: "\r\n"))
        switch Byte4(ascii: "IEND") {
        case "IHDR": Issue.record("matched the wrong tag")
        case "IEND": break
        default: Issue.record("matched no tag")
        }
        #expect(Int(byte) == 240)
        #expect(Bool(bit))
        #expect(Bit(false) == 0)
    }

    @Test func strings() {
        // Parse runtime strings, as `LosslessStringConvertible` intends (`Byte("1")` with a literal is the
        // ASCII literal).
        func parse<T: LosslessStringConvertible>(_ string: String, as _: T.Type) -> T? { T(string) }
        #expect(parse("1010", as: Nibble.self)?.rawValue == 10)
        #expect(parse("0000_1010", as: Nibble.self)?.rawValue == 10) // Leading zeros are fine.
        #expect(parse("1111_0000", as: Byte.self)?.rawValue == 0xF0)
        #expect(parse("10000", as: Nibble.self) == nil) // Too wide.
        #expect(parse("", as: Nibble.self) == nil)
        #expect(parse("0b", as: Nibble.self) == nil)
        #expect(parse("102", as: Nibble.self) == nil)
        #expect(parse("_1", as: Nibble.self) == nil)
        #expect(Nibble("1010") == 0b1010)
        #expect(Nibble(10).description == "1010")
        #expect(Byte(5).description == "00000101")
        #expect(Bit(1).description == "1")
        for value in 0...255 {
            let byte = Byte(value)
            #expect(Byte(byte.description) == byte)
        }
    }

    @Test func conversions() {
        #expect(Nibble(exactly: 16) == nil)
        #expect(Nibble(exactly: -1) == nil)
        #expect(Nibble(exactly: 15) == .max)
        #expect(Nibble(truncatingIfNeeded: 0x1F) == 0xF)
        #expect(Nibble(rawValue: 16) == nil)
        #expect(~Nibble(0b1010) == 0b0101)
        #expect(Nibble(0b1100) & 0b1010 == 0b1000)
        #expect(Nibble(0b1100) | 0b1010 == 0b1110)
        #expect(Nibble(0b1100) ^ 0b1010 == 0b0110)
        #expect(Nibble(0b0100)[bit: 2])
        #expect(!Nibble(0b0100)[bit: 3])
        #expect(Nibble(0b1111) >> -1 == 0b1110) // A negative count shifts left, still masked.
        var shifted: Nibble = 0b0011
        shifted <<= 3
        #expect(shifted == 0b1000)
        shifted >>= 2
        #expect(shifted == 0b0010)
        #expect(Crumb(1) < Crumb(2))
    }
}

@Suite struct SectionTests {
    /// The MQTT 5.0 specification's Variable Byte Integer examples (section 1.5.5), plus the 64-bit limits.
    static let leb128Vectors: [(UInt64, [UInt8])] = [
        (0, [0x00]), (127, [0x7F]), (128, [0x80, 0x01]), (16_383, [0xFF, 0x7F]), (16_384, [0x80, 0x80, 0x01]),
        (2_097_151, [0xFF, 0xFF, 0x7F]), (2_097_152, [0x80, 0x80, 0x80, 0x01]), (268_435_455, [0xFF, 0xFF, 0xFF, 0x7F]),
        (UInt64.max, [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]),
    ]

    @Test func leb128() throws {
        for (value, encoded) in Self.leb128Vectors {
            #expect(LEB128.byteCount(of: value) == encoded.count)
            var reader = BytesReader(encoded.span)
            #expect(try reader.read(.leb128()) == value)
            let isAtEnd = reader.isAtEnd
            #expect(isAtEnd)
            let written = try [UInt8](capacity: 10) { output in
                try output.withBytesWriter { (writer: inout BytesWriter) throws(BytesError) in try writer.write(value, as: .leb128()) }
            }
            #expect(written == encoded, "\(value)")
        }
        // Too long for MQTT's 4 bytes, truncated, and past 64 bits: nothing consumed.
        let five: [UInt8] = [0x80, 0x80, 0x80, 0x80, 0x01]
        var reader = BytesReader(five.span)
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(.leb128(maxByteCount: 4)) }
        #expect(try reader.read(.leb128()) == 1 << 28)
        let truncated: [UInt8] = [0x80, 0x80]
        var short = BytesReader(truncated.span)
        #expect(throws: BytesError.insufficientData) { _ = try short.read(.leb128(maxByteCount: 4)) }
        #expect(short.byteOffset == 0)
        let tooBig: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02]
        var big = BytesReader(tooBig.span)
        #expect(throws: BytesError.invalidValue) { _ = try big.read(.leb128()) }
    }

    @Test func prefixedSectionsAndStrings() throws {
        // A Byte2-prefixed section of 3 bytes, a LEB128-prefixed UTF-8 string, and a Byte2-prefixed string.
        let data: [UInt8] = [0x00, 0x03, 0x0A, 0x0B, 0x0C, 0x02, 0x68, 0x69, 0x00, 0x02, 0xC3, 0xA9]
        var reader = BytesReader(data.span)
        var section = try reader.read(sectionPrefixedBy: Byte2.self, .bigEndian)
        #expect(try section.read(Byte.self) == 0x0A)
        #expect(throws: BytesError.trailingData) { try section.expectEnd() }
        try section.skip(byteCount: 2)
        try section.expectEnd()
        var text = try reader.read(sectionPrefixedBy: .leb128(maxByteCount: 4))
        #expect(try String(copying: text.read(utf8ByteCount: 2)) == "hi")
        #expect(try String(copying: reader.read(utf8PrefixedBy: Byte2.self, .bigEndian)) == "é")

        // Incomplete or invalid: nothing consumed, not even the length.
        let incomplete: [UInt8] = [0x00, 0x05, 0x01, 0x02]
        var partial = BytesReader(incomplete.span)
        #expect(throws: BytesError.insufficientData) { _ = try partial.read(bytesPrefixedBy: Byte2.self, .bigEndian) }
        #expect(throws: BytesError.insufficientData) { _ = try partial.read(sectionPrefixedBy: Byte2.self, .bigEndian) }
        #expect(partial.byteOffset == 0)
        let invalid: [UInt8] = [0x00, 0x02, 0xFF, 0xFE]
        var bad = BytesReader(invalid.span)
        #expect(throws: BytesError.invalidValue) { _ = try bad.read(utf8PrefixedBy: Byte2.self, .bigEndian) }
        #expect(bad.byteOffset == 0)
        let lebIncomplete: [UInt8] = [0x05, 0x01]
        var lebPartial = BytesReader(lebIncomplete.span)
        #expect(throws: BytesError.insufficientData) { _ = try lebPartial.read(bytesPrefixedBy: .leb128()) }
        #expect(lebPartial.byteOffset == 0)
    }

    @Test func writingSections() throws {
        let bytes = try [UInt8](capacity: 300) { output in
            try output.withBytesWriter { (writer: inout BytesWriter) throws(BytesError) in
                // Fixed prefix: backpatched in place.
                let returned = try writer.write(sectionPrefixedBy: Byte2.self, .bigEndian) { section throws(BytesError) in
                    try section.write(0x0A0B, as: Byte2.self, .bigEndian)
                    try section.write("hi".utf8Span, prefixedBy: Byte2.self, .bigEndian)
                    return 42
                }
                #expect(returned == 42)
                // LEB128 prefix: reserved 4 bytes, moved down to 1.
                try writer.write(sectionPrefixedBy: .leb128(maxByteCount: 4)) { section throws(BytesError) in
                    try section.write(Byte4(littleEndian: 0x0403_0201))
                }
                // LEB128 prefix that needs 2 bytes.
                try writer.write(sectionPrefixedBy: .leb128(maxByteCount: 4)) { section throws(BytesError) in
                    try section.write(Byte.self, count: 200) { Byte(truncatingIfNeeded: $0) }
                }
            }
        }
        #expect(Array(bytes.prefix(14)) == [0x00, 0x06, 0x0A, 0x0B, 0x00, 0x02, 0x68, 0x69, 0x04, 0x01, 0x02, 0x03, 0x04, 0xC8])
        #expect(bytes[14] == 0x01 && bytes.count == 15 + 200 && bytes[15...] == (0..<200).map { UInt8($0) }[...])

        // Too long for its prefix: invalidValue, and the cursor doesn't move.
        var buffer = [UInt8](repeating: 0, count: 300)
        var mutable = buffer.mutableSpan
        var writer = BytesWriter(&mutable)
        #expect(throws: BytesError.invalidValue) {
            try writer.write(sectionPrefixedBy: .leb128(maxByteCount: 1)) { section throws(BytesError) in
                try section.write(Byte.self, count: 128) { _ in 0 }
            }
        }
        #expect(writer.byteCount == 0)
        _ = consume writer
        _ = buffer
    }
}

/// The shuffle paths (3-, 5-, 6-, 7-byte runs; NEON lookups or portable shuffles) against single reads and
/// writes, at every length from 0 to 70 values and around the staging cutoffs (64 and 128 values), so whole
/// steps, partial steps, the bytes-that-must-remain cutoffs, and partial chunks are all covered.
@Suite struct ShuffleTests {
    @Test func runsMatchSingleValues() throws {
        try check(Byte3.self); try check(Byte5.self); try check(Byte6.self); try check(Byte7.self)
    }

    func check<T: ByteGroup>(_: T.Type) throws {
        let mask = T.Integer.max >> (T.Integer.bitWidth - 8 * T.byteCount)
        for order in [ByteOrder.littleEndian, .bigEndian] {
            for count in Array(0...70) + [127, 128, 129, 191, 192, 257, 300] {
                let values = (0..<count).map { T.Integer(truncatingIfNeeded: UInt64($0 + 1) &* 0x9E37_79B9_7F4A_7C15) & mask }
                // Writing: bulk (shuffled) against one at a time.
                let bulk = try [UInt8](capacity: count * T.byteCount) { output in
                    try output.withBytesWriter { (writer: inout BytesWriter) throws(BytesError) in
                        try writer.write(values.span, as: T.self, order)
                    }
                }
                let single = try [UInt8](capacity: count * T.byteCount) { output in
                    try output.withBytesWriter { (writer: inout BytesWriter) throws(BytesError) in
                        for value in values {
                            try writer.write(value, as: T.self, order)
                        }
                    }
                }
                #expect(bulk == single, "write \(T.self) \(order) × \(count)")

                // Reading: bulk into an array (shuffled), forEach (shuffled), and one at a time.
                var bulkReader = BytesReader(single.span)
                let read = try [T.Integer](capacity: count) { try bulkReader.read(T.self, order, into: &$0) }
                #expect(read == values, "read(into:) \(T.self) \(order) × \(count)")
                var each: [T.Integer] = []
                var eachReader = BytesReader(single.span)
                eachReader.forEach(T.self) { each.append($0.integer(order)) }
                #expect(each == values, "forEach \(T.self) \(order) × \(count)")
                #expect(bulkReader.isAtEnd == true && eachReader.byteOffset == single.count)
            }
        }
    }

    /// `read(_:_:count:)` into a new array: every count around the vector widths, odd widths, and the errors, which
    /// consume nothing and allocate nothing for a hostile count.
    @Test func readIntegerArrays() throws {
        let data = SampleBytes.random(1_000)
        for count in [0, 1, 7, 8, 9, 63, 64, 65, 249] {
            var reader = BytesReader(data.span)
            try reader.skip(byteCount: 1) // Unaligned in memory.
            let values = try reader.read(Byte4.self, .bigEndian, count: count)
            var expected: [UInt32] = []
            var each = BytesReader(data.span)
            try each.skip(byteCount: 1)
            for _ in 0..<count {
                try expected.append(each.read(Byte4.self, .bigEndian))
            }
            #expect(values == expected, "Byte4 × \(count)")
            #expect(reader.byteOffset == 1 + 4 * count)
            var odd = BytesReader(data.span)
            let triples = try odd.read(Byte3.self, .littleEndian, count: count)
            var oddEach = BytesReader(data.span)
            #expect(try triples == (0..<count).map { _ in try oddEach.read(Byte3.self, .littleEndian) }, "Byte3 × \(count)")
        }
        var reader = BytesReader(data.span)
        #expect(throws: BytesError.insufficientData) { _ = try reader.read(Byte4.self, .bigEndian, count: 251) }
        #expect(throws: BytesError.insufficientData) { _ = try reader.read(Byte4.self, .bigEndian, count: .max) }
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(Byte4.self, .bigEndian, count: -1) }
        #expect(reader.byteOffset == 0)
    }

    /// `readArray(count:minimumElementByteCount:_:)`: short tables (appended) and long ones (written in place)
    /// match a loop, and every error consumes nothing, including one thrown by the element partway through.
    @Test func readArrays() throws {
        let data = SampleBytes.random(3_000)
        struct Pair: Equatable { var a: UInt32; var b: UInt16 }
        func pair(_ reader: inout BytesReader) throws(BytesError) -> Pair {
            try Pair(a: reader.read(Byte4.self, .bigEndian), b: reader.read(Byte2.self, .littleEndian))
        }
        for count in [0, 1, 2, 255, 256, 257, 500] {
            var reader = BytesReader(data.span)
            let pairs = try reader.readArray(count: count, minimumElementByteCount: 6, pair)
            var each = BytesReader(data.span)
            var expected: [Pair] = []
            for _ in 0..<count {
                try expected.append(pair(&each))
            }
            #expect(pairs == expected, "\(count) pairs")
            #expect(reader.byteOffset == 6 * count)
        }
        for count in [3, 300] {
            var reader = BytesReader(data.span)
            try reader.skip(bitCount: 3)
            var seen = 0
            #expect(throws: BytesError.mismatch) {
                _ = try reader.readArray(count: count, minimumElementByteCount: 1) { reader throws(BytesError) in
                    seen += 1
                    if seen == count { throw .mismatch }
                    return try reader.read(Byte2.self, .littleEndian)
                }
            }
            #expect(reader.byteOffset == 0 && reader.bitOffset == 3, "thrown at element \(count)")
        }
        var reader = BytesReader(data.span)
        #expect(throws: BytesError.insufficientData) { _ = try reader.readArray(count: 501, minimumElementByteCount: 6, pair) }
        #expect(throws: BytesError.insufficientData) { _ = try reader.readArray(count: .max, minimumElementByteCount: 1, pair) }
        #expect(throws: BytesError.invalidValue) { _ = try reader.readArray(count: -1, minimumElementByteCount: 6, pair) }
        #expect(reader.byteOffset == 0)
    }

    // A negative `maxCount` once moved the cursor backwards, before the span, and the next span read memory before
    // it (8 values from 4, the first the array's heap header).
    @Test func nextSpanIgnoresNegativeCounts() {
        let data: [UInt8] = Array(0..<16)
        let groups = BytesReader(data.span).values(of: Byte4.self, .littleEndian)
        var groupIterator = groups.makeBorrowingIterator()
        let negativeGroups = groupIterator.nextSpan(maxCount: -4).count
        #expect(negativeGroups == 0)
        var groupCount = 0
        while true {
            let span = groupIterator.nextSpan(maxCount: 1_024)
            if span.isEmpty { break }
            groupCount += span.count
        }
        #expect(groupCount == 4)

        let nibbles = BytesReader(data.span).values(of: Nibble.self)
        var nibbleIterator = nibbles.makeBorrowingIterator()
        let negativeNibbles = nibbleIterator.nextSpan(maxCount: -8).count
        #expect(negativeNibbles == 0)
        var nibbleCount = 0
        while true {
            let span = nibbleIterator.nextSpan(maxCount: 4_096)
            if span.isEmpty { break }
            nibbleCount += span.count
        }
        #expect(nibbleCount == 32)
    }

    /// `forEach` stopped by its body partway through a run long enough to stage: everything up to and
    /// including the value it threw on is consumed, wherever that falls in a chunk.
    @Test func forEachThrowingMidChunk() {
        struct Stop: Error {}
        let data = (0..<(300 * 6)).map { UInt8(truncatingIfNeeded: $0 &* 13) }
        for stop in [0, 1, 63, 64, 65, 150, 299] {
            var reader = BytesReader(data.span)
            var seen = 0
            #expect(throws: Stop.self) {
                try reader.forEach(Byte6.self) { (_: Byte6) throws(Stop) in
                    if seen == stop { throw Stop() }
                    seen += 1
                }
            }
            let offset = reader.byteOffset
            #expect(seen == stop && offset == (stop + 1) * 6, "stop at \(stop)")
        }
    }

    /// Runs written after a prefix into a buffer with guard bytes after them, and read back from after the
    /// prefix: vector stores stay within the run, and loads start where the run does.
    @Test func runsStayInBounds() throws {
        try checkBounds(Byte3.self); try checkBounds(Byte5.self); try checkBounds(Byte6.self); try checkBounds(Byte7.self)
    }

    func checkBounds<T: ByteGroup>(_: T.Type) throws {
        for order in [ByteOrder.littleEndian, .bigEndian] {
            for count in Array(0...40) + [63, 64, 65, 127, 128, 129, 200, 257] {
                let values = (0..<count).map { T.Integer(truncatingIfNeeded: UInt64($0 + 7) &* 0x9E37_79B9_7F4A_7C15) }
                var buffer = [UInt8](repeating: 0xEE, count: 3 + count * T.byteCount + 24)
                var span = buffer.mutableSpan
                var writer = BytesWriter(&span)
                try writer.write(0x01_02_03 as Byte3)
                try writer.write(values.span, as: T.self, order)
                _ = consume writer
                _ = consume span
                let end = 3 + count * T.byteCount
                #expect(buffer[end...].allSatisfy { $0 == 0xEE }, "wrote past \(T.self) \(order) × \(count)")

                var reader = BytesReader(buffer.span)
                try reader.skip(byteCount: 3)
                let read = try [T.Integer](capacity: count) { try reader.read(T.self, order, into: &$0) }
                let mask = T.Integer.max >> (T.Integer.bitWidth - 8 * T.byteCount)
                #expect(read == values.map { $0 & mask }, "read \(T.self) \(order) × \(count)")
            }
        }
    }
}

/// Regressions for the review's findings.
@Suite struct EdgeCaseTests {
    @Test func emptySpansWithoutMemory() throws {
        // Empty spans and outputs with no memory behind them used to be force-unwrapped.
        var buffer = [UInt8](repeating: 0, count: 4)
        var mutable = buffer.mutableSpan
        var writer = BytesWriter(&mutable)
        try writer.write(RawSpan())
        #expect(writer.byteCount == 0)
        _ = consume writer
        _ = buffer

        let data: [UInt8] = [1, 2, 3, 4]
        var reader = BytesReader(data.span)
        var empty = OutputSpan<UInt32>()
        try reader.read(Byte4.self, .bigEndian, into: &empty)
        var emptyAddresses = OutputSpan<RawBytes<4>>()
        try reader.read(RawBytes<4>.self, into: &emptyAddresses)
        #expect(reader.byteOffset == 0)
    }

    @Test func emptyViewIsNeverMisaligned() throws {
        let words: [UInt32] = [1, 2]
        var reader = BytesReader(words.span.bytes)
        try reader.skip(byteCount: 1)
        #expect(try reader.read(viewing: UInt32.self, count: 0).isEmpty)
    }

    @Test func bitIterationRealigns() throws {
        // Starting 1 bit in, 3-bit values reach a byte boundary after 5 values (1 + 15 = 16 bits) and
        // continue on the block path; results must match single reads.
        let data = SampleBytes.random(64)
        var reader = BytesReader(data.span)
        try reader.skip(bitCount: 1)
        var values: [Bits<3>] = []
        reader.forEach(Bits<3>.self) { values.append($0) }
        var scalar = BytesReader(data.span)
        try scalar.skip(bitCount: 1)
        var expected: [Bits<3>] = []
        while scalar.remainingBitCount >= 3 {
            try expected.append(scalar.read(Bits<3>.self))
        }
        #expect(values == expected)
    }
}

@Suite struct ConvenienceTests {
    @Test func singleBits() {
        var flags: Byte = 0b1010_0000
        #expect(flags[bit: 7] && !flags[bit: 6] && flags[bit: 5])
        flags[bit: 0] = true
        #expect(flags == 0b1010_0001)
        flags[bit: 7] = false
        #expect(flags == 0b0010_0001)
        flags.toggleBit(at: 1)
        #expect(flags == 0b0010_0011)
        #expect(flags.nonzeroBitCount == 3)
        var nibble: Nibble = 0
        nibble[bit: 3] = true
        #expect(nibble == 0b1000)
        #expect(Bit(true).isSet && !Bit(false).isSet)
    }

    @Test func halves() {
        var byte: Byte = 0b1010_0101
        #expect(byte.highHalf == 0b1010 && byte.lowHalf == 0b0101)
        byte.lowHalf = 0b1111
        #expect(byte == 0b1010_1111)
        byte.highHalf = 0b0001
        #expect(byte == 0b0001_1111)
        #expect(Byte(highHalf: 0b1100, lowHalf: 0b0011) == 0b1100_0011)
        var nibble: Nibble = 0b1001
        #expect(nibble.highHalf == 0b10 && nibble.lowHalf == 0b01)
        nibble.highHalf = 0b11
        #expect(nibble == 0b1101)
        #expect(Nibble(highHalf: 0b01, lowHalf: 0b10) == 0b0110)
        var crumb: Crumb = 0b10
        #expect(crumb.highHalf == 1 && crumb.lowHalf == 0)
        crumb.lowHalf = 1
        #expect(crumb == 0b11 && Crumb(highHalf: 0, lowHalf: 1) == 0b01)

        var word: Byte4 = [0x01, 0x02, 0x03, 0x04]
        #expect(word.lowHalf == [0x01, 0x02] && word.highHalf == [0x03, 0x04])
        word.highHalf = [0xAA, 0xBB]
        #expect(word == [0x01, 0x02, 0xAA, 0xBB])
        word[0] = 0xFF
        #expect(word == [0xFF, 0x02, 0xAA, 0xBB])
        #expect(Byte4(lowHalf: [1, 2], highHalf: [3, 4]) == [1, 2, 3, 4])
        var six: Byte6 = [1, 2, 3, 4, 5, 6]
        #expect(six.lowHalf == [1, 2, 3] && six.highHalf == [4, 5, 6])
        six.lowHalf = [9, 9, 9]
        #expect(six == [9, 9, 9, 4, 5, 6])
        let sixteen = Byte16(lowHalf: Byte8(littleEndian: 0x0706_0504_0302_0100), highHalf: Byte8(littleEndian: 0x0F0E_0D0C_0B0A_0908))
        #expect((0..<16).allSatisfy { sixteen[$0] == UInt8($0) })
        #expect(sixteen.highHalf.lowHalf.lowHalf.lowHalf == Byte(8))
        #expect(Byte2(lowHalf: 0x34, highHalf: 0x12).littleEndian == 0x1234)
    }

    @Test func shiftsAndWidths() {
        let nibble: Nibble = 0b1011
        #expect(nibble << 1 == 0b0110 && nibble >> 2 == 0b0010)
        var mask: Nibble = 0b1100
        mask &= 0b1010
        #expect(mask == 0b1000)
        mask |= 0b0001
        mask ^= 0b1111
        #expect(mask == 0b0110)
        #expect(Byte(Nibble(0b1010)) == 0b0000_1010)
        #expect(Nibble(truncatingIfNeeded: Byte(0b1111_0101)) == 0b0101)
    }

    enum QualityOfService: UInt8 { case atMostOnce, atLeastOnce, exactlyOnce }
    enum Kind: UInt16 { case small = 1, large = 0x1234 }

    @Test func rawValueTypes() throws {
        let bytes = try [UInt8](capacity: 8) { output in
            try output.withBytesWriter { (writer: inout BytesWriter) throws(BytesError) in
                try writer.write(QualityOfService.exactlyOnce, as: Crumb.self)
                try writer.write(Bits<6>(0))
                try writer.write(Kind.large, as: Byte2.self, .bigEndian)
                try writer.write(Crumb(3)) // Not a valid QualityOfService.
            }
        }
        #expect(bytes == [0b1000_0000, 0x12, 0x34, 0b1100_0000])
        var reader = BytesReader(bytes.span)
        #expect(try reader.read(QualityOfService.self, as: Crumb.self) == .exactlyOnce)
        try reader.skip(bitCount: 6)
        #expect(try reader.read(Kind.self, as: Byte2.self, .bigEndian) == .large)
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(QualityOfService.self, as: Crumb.self) }
        #expect(reader.byteOffset == 3 && reader.bitOffset == 0) // Nothing consumed.
        var little = BytesReader(bytes.span)
        try little.skip(byteCount: 1)
        #expect(throws: BytesError.invalidValue) { _ = try little.read(Kind.self, as: Byte2.self, .littleEndian) }
    }
}

// MARK: - The usage guide's example (Bytes.docc/WritingParsers.md), verbatim

enum Unit: UInt8 { case celsius, fahrenheit, kelvin }

struct SensorID: ByteRepresentable, Equatable {
    var rawBytes: InlineArray<6, UInt8>
    init(rawBytes: InlineArray<6, UInt8>) { self.rawBytes = rawBytes }
    static func ==(lhs: Self, rhs: Self) -> Bool { (0..<6).allSatisfy { lhs.rawBytes[$0] == rhs.rawBytes[$0] } }
}

struct Reading {
    var version: Nibble
    var unit: Unit
    var timestamp: UInt64?
    var samples: [Int32]
    var sensor: SensorID
}

enum ReadingError: Error { case truncated, malformed }

func parseReading(_ data: RawSpan) throws(ReadingError) -> Reading {
    do throws(BytesError) {
        var reader = BytesReader(data)

        // A fixed-size header read as its own cursor: its length is a constant the optimizer can see,
        // so every field read inside it needs no bounds check of its own.
        var header = try reader.readSection(byteCount: 5)
        try header.expect([0x53, 0x52] as Byte2)
        let version = try header.read(Nibble.self)
        guard version == 1 else { throw .invalidValue }
        let unit = try header.read(Unit.self, as: Crumb.self) // throws .invalidValue for 3
        let hasTimestamp = try header.read(Bool.self)
        try header.expect(Bit(0)) // reserved
        let count = try Int(header.read(Byte2.self, .bigEndian))

        let timestamp: UInt64? = if hasTimestamp { try reader.read(Byte8.self, .littleEndian) } else { nil }

        // A run of values: one bounds check, then a vectorized loop.
        var samples: [Int32] = []
        samples.reserveCapacity(count)
        var run = try reader.readSection(byteCount: count * 3)
        run.forEach(Byte3.self) { sample in
            samples.append(sample.signedInteger(.bigEndian, as: Int32.self)) // 24-bit, sign-extended
        }

        let sensor = try reader.read(SensorID.self)
        return Reading(version: version, unit: unit, timestamp: timestamp, samples: samples, sensor: sensor)
    } catch {
        throw error == .insufficientData ? .truncated : .malformed
    }
}

func serialize(_ reading: Reading) throws(BytesError) -> [UInt8] {
    let size = 5 + (reading.timestamp == nil ? 0 : 8) + reading.samples.count * 3 + 6
    return try [UInt8](capacity: size) { (output) throws(BytesError) in
        try output.withBytesWriter { writer throws(BytesError) in
            try writer.write([0x53, 0x52] as Byte2)
            try writer.write(reading.version)
            try writer.write(reading.unit, as: Crumb.self)
            try writer.write(reading.timestamp != nil)
            try writer.write(Bit(0))
            try writer.write(UInt16(reading.samples.count), as: Byte2.self, .bigEndian)
            if let timestamp = reading.timestamp {
                try writer.write(timestamp, as: Byte8.self, .littleEndian)
            }
            // A generating write: the closure is fused into one vectorized loop.
            try writer.write(Byte3.self, .bigEndian, count: reading.samples.count) {
                UInt32(bitPattern: reading.samples[$0])
            }
            try writer.write(reading.sensor)
        }
    }
}

@Suite struct GuideExampleTests {
    @Test(arguments: [nil, 1_700_000_000_123] as [UInt64?])
    func roundTrip(timestamp: UInt64?) throws {
        let reading = Reading(
            version: 1, unit: .kelvin, timestamp: timestamp, samples: [0, 1, -1, 8_388_607, -8_388_608, 12_345],
            sensor: SensorID(rawBytes: [0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01])
        )
        let bytes = try serialize(reading)
        #expect(bytes.count == 5 + (timestamp == nil ? 0 : 8) + 18 + 6)
        // Version 0001, unit 10, timestamp flag, reserved 0.
        #expect(Array(bytes.prefix(3)) == [0x53, 0x52, 0b0001_1000 | (timestamp == nil ? 0 : 0b10)])
        let parsed = try parseReading(bytes.span.bytes)
        #expect(parsed.version == reading.version && parsed.unit == reading.unit && parsed.timestamp == reading.timestamp)
        #expect(parsed.samples == reading.samples && parsed.sensor == reading.sensor)
        // Truncated anywhere: `.truncated`. A bad unit (3): `.malformed`.
        for length in [0, 4, 7, bytes.count - 1] {
            #expect(throws: ReadingError.truncated) { _ = try parseReading(bytes.span.bytes.extracting(first: length)) }
        }
        var badUnit = bytes
        badUnit[2] |= 0b0000_1100
        #expect(throws: ReadingError.malformed) { _ = try parseReading(badUnit.span.bytes) }
    }
}

// MARK: - Byte groups

@Suite struct ByteGroupTests {
    @Test func literalAndByteOrder() {
        let signature: Byte4 = [0x50, 0x4B, 0x03, 0x04]
        #expect(signature.littleEndian == 0x0403_4B50)
        #expect(signature.bigEndian == 0x504B_0304)
        #expect(signature[0] == 0x50)
        #expect(signature.description == "50 4B 03 04")
        #expect(Byte4(littleEndian: 0x0403_4B50) == signature)
        #expect(Byte4(bigEndian: 0x504B_0304) == signature)

        let three: Byte3 = [0x01, 0x02, 0x03]
        #expect(three.littleEndian == 0x03_0201)
        #expect(three.bigEndian == 0x01_0203)
        #expect(Byte3(bigEndian: 0xFF01_0203) == three) // The extra high byte is discarded.
        #expect(Byte3(0x01_0203, .bigEndian) == three)
        #expect(three.integer(.bigEndian) == 0x01_0203)

        let sixteen = Byte16(littleEndian: 0x0F0E_0D0C_0B0A_0908_0706_0504_0302_0100)
        #expect(sixteen[15] == 0x0F)
        #expect(sixteen.bigEndian == 0x0001_0203_0405_0607_0809_0A0B_0C0D_0E0F)
    }

    @Test(arguments: [false, true])
    func everyWidth(aligned: Bool) throws {
        let data = SampleBytes.random(64)
        let reference = ReferenceStream(bytes: data, order: .mostSignificantFirst)
        try check(Byte2.self, data, reference, aligned)
        try check(Byte3.self, data, reference, aligned)
        try check(Byte4.self, data, reference, aligned)
        try check(Byte5.self, data, reference, aligned)
        try check(Byte6.self, data, reference, aligned)
        try check(Byte7.self, data, reference, aligned)
        try check(Byte8.self, data, reference, aligned)
        try check(Byte9.self, data, reference, aligned)
        try check(Byte10.self, data, reference, aligned)
        try check(Byte11.self, data, reference, aligned)
        try check(Byte12.self, data, reference, aligned)
        try check(Byte13.self, data, reference, aligned)
        try check(Byte14.self, data, reference, aligned)
        try check(Byte15.self, data, reference, aligned)
        try check(Byte16.self, data, reference, aligned)
    }

    /// Reads `T` at every offset where it fits (ending exactly at the last byte, too), aligned or 3 bits in.
    func check<T: ByteGroup>(_: T.Type, _ data: [UInt8], _ reference: ReferenceStream, _ aligned: Bool) throws {
        let bitShift = aligned ? 0 : 3
        for start in 0...(data.count - T.byteCount - (aligned ? 0 : 1)) {
            var reader = BytesReader(data.span)
            try reader.skip(bitCount: start * 8 + bitShift)
            let value = try reader.read(T.self)
            let expected = reference.bytes(T.byteCount, from: start * 8 + bitShift)
            #expect(UInt128(value.littleEndian) == expected, "\(T.self) at \(start)")
            #expect(reader.byteOffset == start + T.byteCount)
            #expect(reader.bitOffset == bitShift)
        }
        // One byte short: throws without consuming.
        var reader = BytesReader(data.span)
        try reader.skip(byteCount: data.count - T.byteCount + 1)
        #expect(throws: BytesError.insufficientData) { _ = try reader.read(T.self) }
        #expect(reader.byteOffset == data.count - T.byteCount + 1)
    }
}

// MARK: - Reading bits

@Suite struct BitReadingTests {
    @Test(arguments: [BitOrder.mostSignificantFirst, .leastSignificantFirst])
    func mixedFieldsMatchReference(order: BitOrder) throws {
        let data = SampleBytes.random(257)
        let reference = ReferenceStream(bytes: data, order: order)
        var reader = BytesReader(data.span, bitOrder: order)
        var position = 0
        // Cycle through the widths so each is read at many bit offsets, up to the stream's end.
        let widths = [1, 2, 3, 4, 5, 6, 7, 8, 9, 13, 16, 17, 24, 31, 32, 33, 48, 57, 58, 63, 64, 0]
        var step = 0
        while true {
            let width = widths[step % widths.count]
            step += 1
            guard reader.remainingBitCount >= width else { break }
            let expected = reference.bits(width, from: position)
            let actual: UInt64 = switch width {
            case 1: try UInt64(reader.read(Bit.self))
            case 2: try UInt64(reader.read(Crumb.self))
            case 3: try UInt64(reader.read(Bits<3>.self))
            case 4: try UInt64(reader.read(Nibble.self))
            case 5: try UInt64(reader.read(Bits<5>.self))
            case 6: try UInt64(reader.read(Bits<6>.self))
            case 7: try UInt64(reader.read(Bits<7>.self))
            case 8: try UInt64(reader.read(Byte.self))
            default: try reader.read(bitCount: width)
            }
            #expect(actual == expected, "\(width) bits at bit \(position)")
            position += width
            #expect(reader.byteOffset == position / 8 && reader.bitOffset == position % 8)
        }
        #expect(reader.remainingBitCount == data.count * 8 - position)
        let tooMany = reader.remainingBitCount + 1
        #expect(throws: BytesError.insufficientData) { _ = try reader.read(bitCount: tooMany) }
    }

    @Test func msbFirstExample() throws {
        // 0b1011_0010, 0b0111_1111
        let data: [UInt8] = [0xB2, 0x7F]
        var reader = BytesReader(data.span)
        #expect(try reader.read(Bit.self) == 1)
        #expect(try reader.read(Bits<3>.self) == 0b011)
        #expect(try reader.read(Nibble.self) == 0b0010)
        #expect(reader.bitOffset == 0)
        #expect(try reader.read(Crumb.self) == 0b01)
        #expect(try reader.read(bitCount: 6) == 0b11_1111)
        #expect(reader.remainingBitCount == 0)
    }

    @Test func lsbFirstExample() throws {
        // DEFLATE-style: BFINAL (1 bit), then BTYPE (2 bits), read from bit 0 up.
        let data: [UInt8] = [0b0000_0011, 0xFF]
        var reader = BytesReader(data.span, bitOrder: .leastSignificantFirst)
        #expect(try reader.read(Bit.self) == 1)
        #expect(try reader.read(Crumb.self) == 0b01)
        reader.alignToByte()
        #expect(try reader.read(Byte.self) == 0xFF)
    }

    @Test func unalignedByteGroupsInBothOrders() throws {
        let data: [UInt8] = [0xAB, 0xCD, 0xEF]
        var msb = BytesReader(data.span)
        try msb.skip(bitCount: 4)
        #expect(try msb.read(Byte2.self) == [0xBC, 0xDE])
        var lsb = BytesReader(data.span, bitOrder: .leastSignificantFirst)
        try lsb.skip(bitCount: 4)
        #expect(try lsb.read(Byte2.self) == [0xDA, 0xFC])
    }
}

// MARK: - Cursor

@Suite struct CursorTests {
    @Test func zipStyleHeader() throws {
        let header: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x08, 0x08, 0x03, 0x00, 0x41, 0x42]
        var reader = BytesReader(header.span)
        try reader.expect([0x50, 0x4B, 0x03, 0x04] as Byte4)
        #expect(try reader.read(Byte2.self, .littleEndian) == 20)
        #expect(try reader.peek(Byte2.self, .littleEndian) == 0x0808)
        #expect(try reader.read(Byte2.self, .bigEndian) == 0x0808)
        #expect(try reader.read(Byte2.self, .littleEndian) == 3)
        let name = try reader.read(byteCount: 2)
        let atEnd = reader.isAtEnd // `#expect` can't inspect properties of a ~Copyable, ~Escapable value.
        #expect(name.byteCount == 2 && atEnd)
        #expect(throws: BytesError.insufficientData) { _ = try reader.read(Byte2.self) }
    }

    @Test func expectMismatchConsumesNothing() throws {
        let data: [UInt8] = [1, 2, 3, 4]
        var reader = BytesReader(data.span)
        #expect(throws: BytesError.mismatch) { try reader.expect([1, 2, 3, 5] as Byte4) }
        #expect(reader.byteOffset == 0)
        #expect(throws: BytesError.mismatch) { try reader.expect(Nibble(1)) }
        try reader.expect(Nibble(0))
        #expect(reader.bitOffset == 4)
    }

    @Test func positioning() throws {
        let data = SampleBytes.random(10)
        var reader = BytesReader(data.span)
        try reader.skip(bitCount: 3)
        #expect(reader.remainingByteCount == 9)
        #expect(reader.remainingBytes.byteCount == 9)
        try reader.skip(byteCount: 9) // 3 bits into the last byte.
        let atEnd = reader.isAtEnd
        #expect(!atEnd && reader.remainingBitCount == 5)
        #expect(throws: BytesError.insufficientData) { try reader.skip(byteCount: 1) }
        reader.alignToByte()
        let alignedAtEnd = reader.isAtEnd
        #expect(alignedAtEnd)
        try reader.seek(toByteOffset: 4)
        #expect(try reader.read(UInt8.self) == data[4])
        #expect(throws: BytesError.insufficientData) { try reader.seek(toByteOffset: 11) }
    }
}

// MARK: - ByteRepresentable

/// A custom type backed by `n` raw bytes, like an IPv4 (4), MAC (6), or IPv6 (16) address.
struct RawBytes<let n: Int>: ByteRepresentable, Equatable {
    var rawBytes: InlineArray<n, UInt8>
    init(rawBytes: InlineArray<n, UInt8>) { self.rawBytes = rawBytes }
    var array: [UInt8] { (0..<n).map { rawBytes[$0] } }
    static func ==(lhs: Self, rhs: Self) -> Bool { lhs.array == rhs.array }
}

@Suite struct ByteRepresentableTests {
    // Every load path: integer sizes (bitCast), odd sizes from overlapping loads, and the default.
    @Test func everySize() throws {
        let data = SampleBytes.random(203)
        try check(RawBytes<1>.self, data); try check(RawBytes<2>.self, data); try check(RawBytes<3>.self, data)
        try check(RawBytes<4>.self, data); try check(RawBytes<5>.self, data); try check(RawBytes<6>.self, data)
        try check(RawBytes<7>.self, data); try check(RawBytes<8>.self, data); try check(RawBytes<9>.self, data)
        try check(RawBytes<12>.self, data); try check(RawBytes<15>.self, data); try check(RawBytes<16>.self, data)
        try check(RawBytes<17>.self, data); try check(RawBytes<20>.self, data)
    }

    func check<let n: Int>(_: RawBytes<n>.Type, _ data: [UInt8]) throws {
        for bitShift in [0, 3] {
            let reference = ReferenceStream(bytes: data, order: .mostSignificantFirst)
            func expected(_ index: Int) -> [UInt8] {
                (0..<n).map { UInt8(reference.bits(8, from: bitShift + 8 * (index * n + $0))) }
            }
            let count = (data.count * 8 - bitShift) / 8 / n

            // Single reads and peeks.
            var reader = BytesReader(data.span)
            try reader.skip(bitCount: bitShift)
            for index in 0..<count {
                let peeked = try reader.peek(RawBytes<n>.self)
                let value = try reader.read(RawBytes<n>.self)
                #expect(value.array == expected(index) && peeked == value, "RawBytes<\(n)> #\(index) shifted \(bitShift)")
            }
            #expect(throws: BytesError.insufficientData) { _ = try reader.read(RawBytes<n>.self) }

            // forEach.
            var iterated: [RawBytes<n>] = []
            var each = BytesReader(data.span)
            try each.skip(bitCount: bitShift)
            each.forEach(RawBytes<n>.self) { iterated.append($0) }
            #expect(iterated.map(\.array) == (0..<count).map(expected), "forEach RawBytes<\(n)> shifted \(bitShift)")
            #expect(each.byteOffset == reader.byteOffset && each.bitOffset == reader.bitOffset)

            // Bulk.
            var bulk = BytesReader(data.span)
            try bulk.skip(bitCount: bitShift)
            let values = try [RawBytes<n>](capacity: count) { try bulk.read(RawBytes<n>.self, into: &$0) }
            #expect(values == iterated, "bulk RawBytes<\(n)> shifted \(bitShift)")
            #expect(bulk.byteOffset == reader.byteOffset)
        }
    }
}

// MARK: - ConvertibleFromBytes

@Suite struct ConvertibleFromBytesTests {
    @Test func loads() throws {
        let data = SampleBytes.random(64)
        var reader = BytesReader(data.span)
        try reader.skip(byteCount: 1) // Unaligned for everything below.
        let float = try reader.load(Float.self)
        #expect(float.bitPattern == UInt32(data[1]) | UInt32(data[2]) << 8 | UInt32(data[3]) << 16 | UInt32(data[4]) << 24)
        let vector = try reader.load(SIMD4<UInt8>.self)
        #expect(vector == SIMD4(data[5], data[6], data[7], data[8]))
        let address = try reader.load(InlineArray<4, UInt8>.self)
        #expect((0..<4).map { address[$0] } == Array(data[9..<13]))
        #expect(try reader.peekLoad(Double.self).bitPattern == (reader.read(Byte8.self)).littleEndian)

        // Mid-byte: each byte is the next 8 bits.
        var shifted = BytesReader(data.span)
        try shifted.skip(bitCount: 4)
        let expected = try { () throws(BytesError) -> UInt32 in
            var copy = BytesReader(data.span)
            try copy.skip(bitCount: 4)
            return try copy.read(Byte4.self, .littleEndian)
        }()
        #expect(try shifted.load(UInt32.self) == expected)
        #expect(throws: BytesError.insufficientData) {
            var short = BytesReader(data.span)
            try short.skip(byteCount: 60)
            _ = try short.load(Double.self)
        }
    }

    @Test func zeroCopySpans() throws {
        let data = SampleBytes.random(101)
        var reader = BytesReader(data.span)
        try reader.skip(byteCount: 1)
        // Alignment 1: viewable at any offset.
        let addresses = try reader.read(viewing: InlineArray<4, UInt8>.self, count: 25)
        #expect(addresses.count == 25 && reader.byteOffset == 101)
        for index in addresses.indices {
            #expect((0..<4).map { addresses[index][$0] } == Array(data[1 + 4 * index..<5 + 4 * index]))
        }
        var iterated = 0
        for address in addresses {
            iterated += Int(address[0])
        }
        #expect(iterated == (0..<25).reduce(0) { $0 + Int(data[1 + 4 * $1]) })
        #expect(throws: BytesError.insufficientData) { _ = try reader.read(viewing: UInt8.self, count: 1) }

        // Alignment 4: viewable only where the memory is aligned; nothing consumed otherwise.
        let words: [UInt32] = (0..<16).map { $0 &* 0x0101_0101 } // An array of UInt32 is 4-byte aligned.
        var aligned = BytesReader(words.span.bytes)
        let view = try aligned.read(viewing: UInt32.self, count: 16)
        #expect(Array(0..<16).map { view[$0] } == words)
        var misaligned = BytesReader(words.span.bytes)
        try misaligned.skip(byteCount: 1)
        #expect(throws: BytesError.misaligned) { _ = try misaligned.read(viewing: UInt32.self, count: 2) }
        #expect(misaligned.byteOffset == 1)
    }
}

// MARK: - Writing

/// One write and the read that must get it back.
struct RoundTrip {
    let write: (inout BytesWriter) throws(BytesError) -> Void
    let verify: (inout BytesReader) throws(BytesError) -> Bool
}

/// A random but reproducible sequence of mixed writes.
func randomRoundTrips(count: Int, seed: UInt64) -> [RoundTrip] {
    var generator = SplitMix64(seed: seed)
    func next() -> UInt64 { generator.next() }
    func group<T: ByteGroup>(_: T.Type, _ value: UInt64, _ order: ByteOrder) -> RoundTrip {
        let mask = T.Integer.max >> (T.Integer.bitWidth - 8 * T.byteCount)
        let integer = T.Integer(truncatingIfNeeded: UInt128(value) << 64 | UInt128(value &* 31)) & mask
        return RoundTrip { (w: inout BytesWriter) throws(BytesError) in try w.write(integer, as: T.self, order) }
            verify: { (r: inout BytesReader) throws(BytesError) in try r.read(T.self, order) == integer }
    }
    func bits<let width: Int>(_: Bits<width>.Type, _ value: UInt64) -> RoundTrip {
        let bits = Bits<width>(truncatingIfNeeded: value)
        return RoundTrip { (w: inout BytesWriter) throws(BytesError) in try w.write(bits) }
            verify: { (r: inout BytesReader) throws(BytesError) in try r.read(Bits<width>.self) == bits }
    }
    return (0..<count).map { _ in
        let value = next()
        let order: ByteOrder = value & 1 == 0 ? .littleEndian : .bigEndian
        switch next() % 16 {
        case 0: return bits(Bits<1>.self, value)
        case 1: return bits(Bits<3>.self, value)
        case 2: return bits(Bits<4>.self, value)
        case 3: return bits(Bits<5>.self, value)
        case 4: return bits(Bits<8>.self, value)
        case 5:
            let count = Int(value % 65)
            let masked = count == 64 ? value : value & ((1 << UInt64(count)) - 1)
            return RoundTrip { (w: inout BytesWriter) throws(BytesError) in try w.write(masked, bitCount: count) }
                verify: { (r: inout BytesReader) throws(BytesError) in try r.read(bitCount: count) == masked }
        case 6: return group(Byte2.self, value, order)
        case 7: return group(Byte3.self, value, order)
        case 8: return group(Byte4.self, value, order)
        case 9: return group(Byte6.self, value, order)
        case 10: return group(Byte8.self, value, order)
        case 11: return group(Byte9.self, value, order)
        case 12: return group(Byte13.self, value, order)
        case 13: return group(Byte16.self, value, order)
        case 14:
            let address = RawBytes<6>(rawBytes: InlineArray { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) })
            return RoundTrip { (w: inout BytesWriter) throws(BytesError) in try w.write(address) }
                verify: { (r: inout BytesReader) throws(BytesError) in try r.read(RawBytes<6>.self) == address }
        default:
            let float = Float(bitPattern: UInt32(truncatingIfNeeded: value))
            return RoundTrip { (w: inout BytesWriter) throws(BytesError) in try w.store(float) }
                verify: { (r: inout BytesReader) throws(BytesError) in try r.load(Float.self).bitPattern == float.bitPattern }
        }
    }
}

@Suite struct WriterTests {
    @Test(arguments: [BitOrder.mostSignificantFirst, .leastSignificantFirst])
    func roundTripsMixedWrites(order: BitOrder) throws {
        for seed: UInt64 in 1...20 {
            let trips = randomRoundTrips(count: 200, seed: seed)
            var buffer = [UInt8](repeating: 0xEE, count: 200 * 17)
            var mutable = buffer.mutableSpan
            var writer = BytesWriter(&mutable, bitOrder: order)
            for trip in trips {
                try trip.write(&writer)
            }
            let written = writer.byteCount
            _ = consume writer
            var reader = BytesReader(buffer.span.extracting(first: written), bitOrder: order)
            for (index, trip) in trips.enumerated() {
                #expect(try trip.verify(&reader), "seed \(seed), write \(index)")
            }
            #expect(reader.remainingBitCount < 8) // Only the padding of the last byte is left.
            _ = buffer // Keep `buffer` alive and unmodified until here.
        }
    }

    @Test func neverWritesPastTheCursor() throws {
        // Odd widths and partial-byte bit writes must leave the bytes after the cursor alone.
        for skip in 0..<9 {
            var buffer = [UInt8](repeating: 0xEE, count: 64)
            var mutable = buffer.mutableSpan
            var writer = BytesWriter(&mutable)
            try writer.write(UInt64(0), bitCount: skip)
            try writer.write(0x0102_03, as: Byte3.self, .bigEndian)
            try writer.write(0x0102_0304_0506_0708_090A_0B, as: Byte11.self, .bigEndian)
            try writer.write(Bits<5>(0b10101))
            let end = writer.byteCount
            _ = consume writer
            #expect(buffer[end...].allSatisfy { $0 == 0xEE }, "after skipping \(skip) bits")
        }
    }

    @Test func throwingWritesWriteNothing() throws {
        var buffer = [UInt8](repeating: 0xEE, count: 5)
        var mutable = buffer.mutableSpan
        var writer = BytesWriter(&mutable)
        try writer.write(Bits<3>(0b101))
        #expect(throws: BytesError.insufficientCapacity) { try writer.write(0, as: Byte8.self, .littleEndian) }
        #expect(throws: BytesError.insufficientCapacity) { try writer.write(0, bitCount: 38) }
        #expect(writer.byteOffset == 0 && writer.bitOffset == 3)
        try writer.write(0, bitCount: 37) // Exactly fills the 5 bytes.
        #expect(writer.remainingBitCount == 0)
        #expect(throws: BytesError.insufficientCapacity) { try writer.write(Bit(1)) }
        _ = consume writer
        #expect(buffer == [0b1010_0000, 0, 0, 0, 0])
    }

    @Test func outputSpanCommitsOnlyWhatIsWritten() throws {
        let bytes = try [UInt8](capacity: 16) { output in
            output.append(0xAA)
            try output.withBytesWriter { (writer: inout BytesWriter) throws(BytesError) in
                try writer.write([0x50, 0x4B, 0x03, 0x04] as Byte4)
                try writer.write(Nibble(0b1100)) // A partial byte counts as written.
            }
            struct Stop: Error {}
            #expect(throws: Stop.self) {
                try output.withBytesWriter { (writer: inout BytesWriter) throws(Stop) in
                    try? writer.write(Byte(0xFF))
                    throw Stop()
                }
            }
        }
        #expect(bytes == [0xAA, 0x50, 0x4B, 0x03, 0x04, 0b1100_0000])
    }

    @Test func bulkWrites() throws {
        let values: [UInt32] = (0..<101).map { $0 &* 0x0102_0305 }
        for order in [ByteOrder.littleEndian, .bigEndian] {
            for shift in [0, 3] {
                let bytes = try [UInt8](capacity: 410) { output in
                    try output.withBytesWriter { (writer: inout BytesWriter) throws(BytesError) in
                        try writer.write(UInt64(0), bitCount: shift)
                        try writer.write(values.span, as: Byte3.self, order)
                    }
                }
                var reader = BytesReader(bytes.span)
                try reader.skip(bitCount: shift)
                for value in values {
                    #expect(try reader.read(Byte3.self, order) == value & 0xFF_FFFF)
                }
            }
        }
        // Bulk bits, every width, both orders, aligned and not, with tails: must match single writes.
        func checkBits<let width: Int>(_: Bits<width>.Type) throws {
            let values = SampleBytes.random(203).map { Bits<width>(truncatingIfNeeded: $0) }
            for order in [BitOrder.mostSignificantFirst, .leastSignificantFirst] {
                for shift in [0, 3] {
                    func written(bulk: Bool) throws -> [UInt8] {
                        try [UInt8](capacity: 204) { output in // 203 values of up to 8 bits, plus 3 bits.
                            try output.withBytesWriter(bitOrder: order) { (writer: inout BytesWriter) throws(BytesError) in
                                try writer.write(UInt64(0b101), bitCount: shift)
                                if bulk {
                                    try writer.write(values.span)
                                } else {
                                    for value in values {
                                        try writer.write(value)
                                    }
                                }
                            }
                        }
                    }
                    #expect(try written(bulk: true) == written(bulk: false), "Bits<\(width)> \(order) shifted \(shift)")
                }
            }
        }
        try checkBits(Bits<1>.self); try checkBits(Bits<2>.self); try checkBits(Bits<3>.self); try checkBits(Bits<4>.self)
        try checkBits(Bits<5>.self); try checkBits(Bits<6>.self); try checkBits(Bits<7>.self); try checkBits(Bits<8>.self)

        let addresses = (0..<50).map { i in RawBytes<4>(rawBytes: InlineArray { UInt8(truncatingIfNeeded: i * 4 + $0) }) }
        let bytes = try [UInt8](capacity: 200) { output in
            try output.withBytesWriter { (writer: inout BytesWriter) throws(BytesError) in try writer.write(addresses.span) }
        }
        #expect(bytes == (0..<200).map { UInt8(truncatingIfNeeded: $0) })
    }
}

// MARK: - Bulk operations

@Suite struct BulkOperationTests {
    @Test(arguments: [ByteOrder.littleEndian, .bigEndian])
    func decodeRuns(order: ByteOrder) throws {
        let data = SampleBytes.random(1_001)
        try check(Byte2.self, data, order)
        try check(Byte3.self, data, order)
        try check(Byte4.self, data, order)
        try check(Byte8.self, data, order)
        try check(Byte16.self, data, order)
    }

    func check<T: ByteGroup>(_: T.Type, _ data: [UInt8], _ order: ByteOrder) throws {
        for bitShift in [0, 5] {
            let count = (data.count - 1) / T.byteCount
            var reader = BytesReader(data.span)
            try reader.skip(bitCount: bitShift)
            let values = try [T.Integer](capacity: count) { output in
                try reader.read(T.self, order, into: &output)
            }
            var scalar = BytesReader(data.span)
            try scalar.skip(bitCount: bitShift)
            for value in values {
                #expect(try value == (scalar.read(T.self, order)))
            }
            #expect(reader.byteOffset == scalar.byteOffset)
        }
        // Asking for one more than fits throws without consuming.
        var short = BytesReader(data.span)
        #expect(throws: BytesError.insufficientData) {
            _ = try [T.Integer](capacity: data.count / T.byteCount + 1) { try short.read(T.self, order, into: &$0) }
        }
        #expect(short.byteOffset == 0)
    }

    @Test func forEachGroupsMatchReads() throws {
        let data = SampleBytes.random(1_000)
        for shift in [0, 5] {
            try checkForEach(Byte2.self, data, shift); try checkForEach(Byte3.self, data, shift)
            try checkForEach(Byte4.self, data, shift); try checkForEach(Byte5.self, data, shift)
            try checkForEach(Byte6.self, data, shift); try checkForEach(Byte7.self, data, shift)
            try checkForEach(Byte8.self, data, shift); try checkForEach(Byte9.self, data, shift)
            try checkForEach(Byte10.self, data, shift); try checkForEach(Byte11.self, data, shift)
            try checkForEach(Byte12.self, data, shift); try checkForEach(Byte13.self, data, shift)
            try checkForEach(Byte14.self, data, shift); try checkForEach(Byte15.self, data, shift)
            try checkForEach(Byte16.self, data, shift)
        }
    }

    func checkForEach<T: ByteGroup>(_: T.Type, _ data: [UInt8], _ bitShift: Int) throws {
        var reader = BytesReader(data.span)
        try reader.skip(bitCount: bitShift)
        var values: [T] = []
        reader.forEach(T.self) { values.append($0) }
        var scalar = BytesReader(data.span)
        try scalar.skip(bitCount: bitShift)
        var expected: [T] = []
        while scalar.remainingByteCount >= T.byteCount {
            try expected.append(scalar.read(T.self))
        }
        #expect(values == expected, "\(T.self) shifted \(bitShift)")
        #expect(reader.byteOffset == scalar.byteOffset && reader.bitOffset == scalar.bitOffset)
        for value in values {
            // Big-endian, the slow way: the first byte is the most significant.
            var bigEndian: UInt128 = 0
            for index in 0..<T.byteCount {
                bigEndian = bigEndian << 8 | UInt128(value[index])
            }
            #expect(UInt128(value.bigEndian) == bigEndian, "\(T.self).bigEndian")
            #expect(T(bigEndian: value.bigEndian) == value)
        }
    }

    @Test(arguments: [BitOrder.mostSignificantFirst, .leastSignificantFirst])
    func forEachBitsMatchReads(order: BitOrder) throws {
        let data = SampleBytes.random(203) // Not a multiple of any block size, so the tail path runs too.
        for shift in [0, 3] {
            try checkForEach(Bits<1>.self, data, order, shift); try checkForEach(Bits<2>.self, data, order, shift)
            try checkForEach(Bits<3>.self, data, order, shift); try checkForEach(Bits<4>.self, data, order, shift)
            try checkForEach(Bits<5>.self, data, order, shift); try checkForEach(Bits<6>.self, data, order, shift)
            try checkForEach(Bits<7>.self, data, order, shift); try checkForEach(Bits<8>.self, data, order, shift)
        }
    }

    func checkForEach<let width: Int>(_: Bits<width>.Type, _ data: [UInt8], _ order: BitOrder, _ bitShift: Int) throws {
        var reader = BytesReader(data.span, bitOrder: order)
        try reader.skip(bitCount: bitShift)
        var values: [Bits<width>] = []
        reader.forEach(Bits<width>.self) { values.append($0) }
        var scalar = BytesReader(data.span, bitOrder: order)
        try scalar.skip(bitCount: bitShift)
        var expected: [Bits<width>] = []
        while scalar.remainingBitCount >= width {
            try expected.append(scalar.read(Bits<width>.self))
        }
        #expect(values == expected, "Bits<\(width)> \(order) shifted \(bitShift)")
        #expect(reader.byteOffset == scalar.byteOffset && reader.bitOffset == scalar.bitOffset)
    }

    @Test func forInBytes() throws {
        let data = SampleBytes.random(1_000)
        var reader = BytesReader(data.span)
        try reader.skip(bitCount: 13) // Iteration starts at the next whole byte: offset 2.
        var bytes: [UInt8] = []
        for byte in reader {
            bytes.append(byte)
        }
        #expect(bytes == Array(data[2...]))
        #expect(reader.byteOffset == 1 && reader.bitOffset == 5) // Not consumed.
    }

    @Test func forInValues() throws {
        let data = SampleBytes.random(1_037)
        for shift in [0, 5] {
            try checkForIn(Byte2.self, data, shift); try checkForIn(Byte3.self, data, shift)
            try checkForIn(Byte4.self, data, shift); try checkForIn(Byte7.self, data, shift)
            try checkForIn(Byte8.self, data, shift); try checkForIn(Byte12.self, data, shift)
            try checkForIn(Byte16.self, data, shift)
            for order in [BitOrder.mostSignificantFirst, .leastSignificantFirst] {
                try checkForIn(Bits<1>.self, data, order, shift); try checkForIn(Bits<3>.self, data, order, shift)
                try checkForIn(Bits<4>.self, data, order, shift); try checkForIn(Bits<6>.self, data, order, shift)
                try checkForIn(Bits<8>.self, data, order, shift)
            }
        }
    }

    func checkForIn<T: ByteGroup>(_: T.Type, _ data: [UInt8], _ bitShift: Int) throws {
        for byteOrder in [ByteOrder.littleEndian, .bigEndian] {
            var reader = BytesReader(data.span)
            try reader.skip(bitCount: bitShift)
            var iterated: [T.Integer] = []
            let values = reader.values(of: T.self, byteOrder) // Swift 6.4 can't loop over the temporary.
            for value in values {
                iterated.append(value)
            }
            #expect(reader.byteOffset == bitShift / 8 && reader.bitOffset == bitShift % 8) // Not consumed.
            let underestimatedCount = values.underestimatedCount
            var expected: [T.Integer] = []
            reader.forEach(T.self) { expected.append($0.integer(byteOrder)) } // Consumes.
            #expect(iterated == expected, "\(T.self) \(byteOrder) shifted \(bitShift)")
            #expect(underestimatedCount == expected.count)
        }
    }

    func checkForIn<let width: Int>(_: Bits<width>.Type, _ data: [UInt8], _ order: BitOrder, _ bitShift: Int) throws {
        var reader = BytesReader(data.span, bitOrder: order)
        try reader.skip(bitCount: bitShift)
        var iterated: [Bits<width>] = []
        let values = reader.values(of: Bits<width>.self)
        for value in values {
            iterated.append(value)
        }
        // Small, odd chunks (not multiples of 8), through the iterator directly.
        var chunked: [Bits<width>] = []
        let view = reader.values(of: Bits<width>.self)
        var iterator = view.makeBorrowingIterator()
        while true {
            let span = iterator.nextSpan(maxCount: 5)
            if span.isEmpty { break }
            for index in span.indices {
                chunked.append(span[index])
            }
        }
        var expected: [Bits<width>] = []
        reader.forEach(Bits<width>.self) { expected.append($0) }
        #expect(iterated == expected, "Bits<\(width)> \(order) shifted \(bitShift)")
        #expect(chunked == expected, "Bits<\(width)> \(order) shifted \(bitShift), chunks of 5")
    }

    struct Stop: Error {}

    @Test func forEachStopsWhereBodyThrows() {
        let data = SampleBytes.random(100)
        var groups = BytesReader(data.span)
        var seen = 0
        #expect(throws: Stop.self) {
            try groups.forEach(Byte4.self) { _ throws(Stop) in
                seen += 1
                if seen == 5 { throw Stop() }
            }
        }
        #expect(groups.byteOffset == 20) // Consumed through the fifth value.

        var bits = BytesReader(data.span)
        seen = 0
        #expect(throws: Stop.self) {
            try bits.forEach(Bits<3>.self) { _ throws(Stop) in
                seen += 1
                if seen == 11 { throw Stop() }
            }
        }
        #expect(bits.byteOffset == 33 / 8 && bits.bitOffset == 33 % 8) // 11 values of 3 bits.
    }

    /// Positions where `pattern` starts in `data`, scanning `range` in its order.
    func naive(_ pattern: [UInt8], in data: [UInt8], _ range: some Sequence<Int>) -> Int? {
        range.first { start in
            start + pattern.count <= data.count && (0..<pattern.count).allSatisfy { data[start + $0] == pattern[$0] }
        }
    }

    @Test func search() {
        // Plant the pattern at the start, at 16-byte block edges, and at the very end. The noise around
        // it often matches the pattern's first and last bytes, exercising the full-compare fallback.
        var data = SampleBytes.random(300).map { $0 % 4 == 0 ? 0x50 : $0 }
        let pattern: Byte4 = [0x50, 0x4B, 0x05, 0x50]
        let bytes = (0..<4).map { pattern[$0] }
        for plant in [0, 15, 16, 31, 133, 296] {
            for index in 0..<4 {
                data[plant + index] = bytes[index]
            }
        }
        for skip in [0, 1, 17, 200, 297] {
            var reader = BytesReader(data.span)
            try? reader.skip(byteCount: skip)
            #expect(reader.firstByteOffset(of: pattern) == naive(bytes, in: data, skip..<data.count), "first from \(skip)")
            #expect(reader.lastByteOffset(of: pattern) == naive(bytes, in: data, (skip..<data.count).reversed()), "last from \(skip)")
        }
        let wide = Byte16(littleEndian: 0x50)
        let wideBytes = (0..<16).map { wide[$0] }
        #expect(BytesReader(data.span).firstByteOffset(of: wide) == naive(wideBytes, in: data, 0..<data.count))
        let short: [UInt8] = [1, 2]
        #expect(BytesReader(short.span).lastByteOffset(of: pattern) == nil)
        #expect(BytesReader(short.span).firstByteOffset(of: pattern) == nil)
    }
}

/// A 5-byte group from outside the package with a wider `Integer` than the narrowest: the NEON paths must
/// not store their 8-byte lanes into its 16-byte values.
struct WideByte5: ByteGroup {
    let littleEndian: UInt128
    static var byteCount: Int { 5 }
    init(littleEndian value: UInt128) { littleEndian = value & (1 << 40 - 1) }
}

@Suite struct OutsideConformanceTests {
    @Test func bulkReadOfWideIntegerGroup() throws {
        let data = (0..<80).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }
        var reader = BytesReader(data.span)
        let values = try [UInt128](capacity: 16) { try reader.read(WideByte5.self, .littleEndian, into: &$0) }
        var single = BytesReader(data.span)
        var expected: [UInt128] = []
        for _ in 0..<16 {
            try expected.append(single.read(WideByte5.self, .littleEndian))
        }
        #expect(values == expected)
    }
}

@Suite struct ReviewRegressionTests {
    /// Four continuation bytes with a 4-byte limit can never become valid: malformed, not incomplete.
    @Test func overlongLEB128AtEndIsInvalid() {
        let data: [UInt8] = [0x80, 0x80, 0x80, 0x80]
        var reader = BytesReader(data.span)
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(.leb128(maxByteCount: 4)) }
        #expect(reader.byteOffset == 0)
        let short: [UInt8] = [0x80, 0x80, 0x80]
        var incomplete = BytesReader(short.span)
        #expect(throws: BytesError.insufficientData) { _ = try incomplete.read(.leb128(maxByteCount: 4)) }
    }

    /// A length that can't fit in an `Int` is malformed, not incomplete.
    @Test func hugeLengthPrefixIsInvalid() {
        let data: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
        var reader = BytesReader(data.span)
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(bytesPrefixedBy: Byte8.self, .bigEndian) }
        #expect(reader.byteOffset == 0)
    }

    @Test func negativeSeekThrows() {
        let data: [UInt8] = [1, 2]
        var reader = BytesReader(data.span)
        #expect(throws: BytesError.invalidValue) { try reader.seek(toByteOffset: -1) }
    }
}

@Suite struct SpanWriteTests {
    /// Every length through the inline small-copy sizes and past them, at several offsets, with guard bytes.
    @Test func spanWritesCopyExactly() throws {
        let source = (0..<80).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ 7) }
        for count in 0...70 {
            for start in [0, 1, 5] {
                var buffer = [UInt8](repeating: 0xEE, count: start + count + 3)
                var span = buffer.mutableSpan
                var writer = BytesWriter(&span)
                for _ in 0..<start {
                    try writer.write(Byte(0))
                }
                try writer.write(source.span.bytes.extracting(first: count))
                #expect(writer.byteCount == start + count)
                _ = consume writer
                _ = consume span
                #expect(Array(buffer[start..<start + count]) == Array(source[..<count]), "count \(count)")
                #expect(buffer[(start + count)...].allSatisfy { $0 == 0xEE }, "count \(count) wrote past the end")
            }
        }
    }
}

@Suite struct CopyingTests {
    @Test func arrayCopyingRawSpan() {
        let data: [UInt8] = [1, 2, 3, 4, 5]
        #expect([UInt8](copying: data.span.bytes.extracting(1..<4)) == [2, 3, 4])
        #expect([UInt8](copying: RawSpan()).isEmpty)
    }
}

@Suite struct DecoderSupportTests {
    /// Back-references against a byte-by-byte reference: every distance from 1 to 40 (and some long ones),
    /// counts 0 through 300, with guard bytes after.
    @Test func copyFromDistanceMatchesByteByByte() throws {
        let prefix = (0..<64).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }
        for distance in Array(1...40) + [63, 64] {
            for count in Array(0...40) + [64, 100, 258, 300] {
                var expected = prefix
                for _ in 0..<count {
                    expected.append(expected[expected.count - distance])
                }
                var buffer = [UInt8](repeating: 0xEE, count: prefix.count + count + 20)
                var span = buffer.mutableSpan
                var writer = BytesWriter(&span)
                try writer.write(prefix.span)
                try writer.copy(fromDistance: distance, count: count)
                #expect(writer.byteCount == expected.count)
                _ = consume writer
                _ = consume span
                #expect(Array(buffer[..<expected.count]) == expected, "distance \(distance) count \(count)")
                #expect(buffer[expected.count...].allSatisfy { $0 == 0xEE }, "distance \(distance) count \(count) overran")
            }
        }
    }

    @Test func copyFromDistanceThrows() throws {
        var buffer = [UInt8](repeating: 0, count: 8)
        var span = buffer.mutableSpan
        var writer = BytesWriter(&span)
        try writer.write([1, 2] as Byte2)
        #expect(throws: BytesError.invalidValue) { try writer.copy(fromDistance: 0, count: 1) }
        #expect(throws: BytesError.invalidValue) { try writer.copy(fromDistance: 3, count: 1) }
        #expect(throws: BytesError.insufficientCapacity) { try writer.copy(fromDistance: 2, count: 7) }
        #expect(writer.byteCount == 2)
        try writer.skip(byteCount: 3)
        #expect(writer.byteCount == 5)
        #expect(throws: BytesError.insufficientCapacity) { try writer.skip(byteCount: 4) }
    }

    /// The window agrees with `peek(bitCount:)` at every bit position, in both bit orders, including the
    /// last 8 bytes (zero-padded).
    @Test(arguments: [BitOrder.leastSignificantFirst, .mostSignificantFirst])
    func bitWindowMatchesPeek(order: BitOrder) throws {
        let data = (0..<23).map { UInt8(truncatingIfNeeded: $0 &* 73 &+ 5) }
        var reader = BytesReader(data.span, bitOrder: order)
        while !reader.isAtEnd {
            let window = reader.peekBitWindow()
            let available = min(reader.remainingBitCount, 57)
            let expected = try reader.peek(bitCount: available)
            switch order {
            case .leastSignificantFirst:
                #expect(window & ((1 << UInt64(available)) - 1) == expected)
                if available < 57 { #expect(window >> UInt64(available) == 0) } // Zero past the end.
            case .mostSignificantFirst:
                #expect(window >> UInt64(64 - available) == expected)
                if available < 57 { #expect(window << UInt64(available) == 0) }
            }
            try reader.skip(bitCount: 3)
            if reader.remainingBitCount < 3 { break }
        }
        let empty = BytesReader(RawSpan())
        #expect(empty.peekBitWindow() == 0)
    }
}

@Suite struct BitBufferTests {
    /// Random-width reads match the cursor's, from every starting bit offset, in both bit orders, through
    /// the end of the data; then the cursor it hands back is at the same place.
    @Test(arguments: [BitOrder.leastSignificantFirst, .mostSignificantFirst])
    func readsMatchCursor(order: BitOrder) throws {
        let data = (0..<40).map { UInt8(truncatingIfNeeded: $0 &* 151 &+ 17) }
        let seed: UInt64 = 0xB17B_0FF0
        var rng = SplitMix64(seed: seed)
        for start in 0..<16 {
            var reference = BytesReader(data.span, bitOrder: order)
            try reference.skip(bitCount: start)
            var source = BytesReader(data.span, bitOrder: order)
            try source.skip(bitCount: start)
            var buffer = BitBuffer(source)
            while reference.remainingBitCount > 0 {
                let width = min(Int.random(in: 0...25, using: &rng), reference.remainingBitCount)
                #expect(try buffer.read(bitCount: width) == (reference.read(bitCount: width)), "start \(start) width \(width), seed \(seed)")
            }
            let overrun = buffer.isOverrun
            #expect(!overrun)
            let back = try buffer.finish()
            let atEnd = back.isAtEnd
            #expect(atEnd)
        }
    }

    @Test func refillGuaranteesBitsAndOverrunIsDetected() throws {
        let data: [UInt8] = [0xFF, 0x00, 0xAA]
        var buffer = BitBuffer(BytesReader(data.span, bitOrder: .leastSignificantFirst))
        buffer.refill()
        let buffered = buffer.bufferedBitCount
        #expect(buffered >= BitBuffer.minimumRefill)
        let peeked = buffer.peek(bitCount: 24)
        #expect(peeked == 0xAA00FF)
        buffer.consume(bitCount: 20)
        let before = buffer.isOverrun
        #expect(!before)
        buffer.consume(bitCount: 8) // 4 bits of padding
        let after = buffer.isOverrun
        #expect(after)
        do { _ = try buffer.finish(); Issue.record("expected an overrun") } catch { #expect(error == .insufficientData) }
    }

    @Test func fieldsAndAlignment() throws {
        // DEFLATE's stored-block header: final bit, 2-bit type, then align and read the length.
        let data: [UInt8] = [0b0000_0001, 0x05, 0x00]
        var reader = BytesReader(data.span, bitOrder: .leastSignificantFirst)
        let (final, type) = try reader.withBitBuffer { buffer throws(BytesError) in
            let final = buffer.read(Bit.self).isSet
            let type = buffer.read(Crumb.self)
            buffer.alignToByte()
            return (final, type)
        }
        #expect(final && type == 0)
        #expect(try reader.read(Byte2.self, .littleEndian) == 5)
    }
}

@Suite struct OverrunCopyTests {
    /// The overrunning copy writes the same `count` bytes as the exact one, and only ever overwrites up to
    /// `copyOverrun` bytes after them; without room, it's exact.
    @Test func overrunCopyMatchesExactCopy() throws {
        let prefix = (0..<64).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }
        for distance in [1, 3, 7, 8, 9, 15, 16, 17, 40, 64] {
            for count in [0, 1, 3, 7, 8, 9, 15, 16, 17, 31, 32, 33, 100, 258] {
                var expected = prefix
                for _ in 0..<count {
                    expected.append(expected[expected.count - distance])
                }
                for room in [0, 15, 31, 32, 80] {
                    var buffer = [UInt8](repeating: 0xEE, count: prefix.count + count + room)
                    var span = buffer.mutableSpan
                    var writer = BytesWriter(&span)
                    try writer.write(prefix.span)
                    try writer.copy(fromDistance: distance, count: count, allowingOverrun: true)
                    let written = writer.byteCount
                    _ = consume writer
                    _ = consume span
                    #expect(written == expected.count)
                    #expect(Array(buffer[..<expected.count]) == expected, "distance \(distance) count \(count) room \(room)")
                    // Untouched beyond the overrun allowance.
                    let untouched = buffer.dropFirst(expected.count + BytesWriter.copyOverrun)
                    #expect(untouched.allSatisfy { $0 == 0xEE }, "distance \(distance) count \(count) room \(room)")
                    if room < BytesWriter.copyOverrun { #expect(buffer[expected.count...].allSatisfy { $0 == 0xEE }) } // Exact without room.
                }
            }
        }
    }

    /// Distances 1–15 with room to overrun (`copyShortMatch`: one load before the cursor, two `tbl`s, stores at a
    /// stride of `16 − 16 % d`), from prefixes of `d` to 17 bytes (under 16, the exact path), at every count 0–300
    /// (each stride boundary, and the table's step and start per distance): the same bytes as a byte-at-a-time copy,
    /// nothing touched past `copyOverrun`.
    @Test func shortDistanceOverrunCopiesEveryCount() throws {
        for distance in 1...15 {
            for prefixLength in distance...17 {
                let prefix = (0..<prefixLength).map { UInt8(truncatingIfNeeded: $0 &* 53 &+ 7) }
                for count in 0...300 {
                    var expected = prefix
                    for _ in 0..<count {
                        expected.append(expected[expected.count - distance])
                    }
                    for room in [32, 80] {
                        var buffer = [UInt8](repeating: 0xEE, count: prefix.count + count + room)
                        var span = buffer.mutableSpan
                        var writer = BytesWriter(&span)
                        try writer.write(prefix.span)
                        try writer.copy(fromDistance: distance, count: count, allowingOverrun: true)
                        _ = consume writer
                        _ = consume span
                        let label = "distance \(distance) prefix \(prefixLength) count \(count) room \(room)"
                        #expect(Array(buffer[..<expected.count]) == expected, "\(label)")
                        #expect(buffer.dropFirst(expected.count + BytesWriter.copyOverrun).allSatisfy { $0 == 0xEE }, "\(label)")
                    }
                }
            }
        }
    }
}

@Suite struct BitReversalTests {
    @Test func reversesBits() {
        #expect(UInt8(0b0000_0001).bitReversed == 0b1000_0000)
        #expect(UInt16(0x0001).bitReversed == 0x8000)
        #expect(UInt32(0x0000_00F1).bitReversed == 0x8F00_0000)
        #expect(UInt64(1).bitReversed == 1 << 63)
        #expect(Bits<5>(0b00011).bitReversed == 0b11000)
        #expect(Nibble(0b0010).bitReversed == 0b0100)
        for value in UInt16.min...UInt16.max where value % 97 == 0 {
            #expect(value.bitReversed.bitReversed == value)
        }
    }
}

@Suite struct WordWriteTests {
    @Test func writesLowBytesWithAndWithoutOverrun() throws {
        for count in 0...8 {
            for room in [0, 7, 8, 16] {
                var buffer = [UInt8](repeating: 0xEE, count: count + room)
                var span = buffer.mutableSpan
                var writer = BytesWriter(&span)
                try writer.write(0x0807_0605_0403_0201, byteCount: count, allowingOverrun: true)
                let written = writer.byteCount
                _ = consume writer
                _ = consume span
                #expect(written == count)
                #expect(Array(buffer[..<count]) == Array([1, 2, 3, 4, 5, 6, 7, 8].prefix(count)))
                if count + room < 8 { #expect(buffer[count...].allSatisfy { $0 == 0xEE }) } // Exact without room.
            }
        }
    }
}
