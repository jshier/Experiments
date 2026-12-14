import Bytes
import BytesTestSupport
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The 2026-12-06 parsing additions: integer encodings (LEB128's word path, QUIC), runs of integers in a cursor's
/// own byte order, signed runs, floating-point fields, and offsets and counts beyond `Int`.
@Suite struct ParsingAdditionsTests {
    // MARK: LEB128

    /// LEB128 decoded a byte at a time: the reference for the word path.
    static func referenceLEB128(_ bytes: [UInt8], at offset: Int, maxByteCount: Int, requiringMinimal: Bool) -> Result<(UInt64, Int), BytesError> {
        var value: UInt64 = 0
        var index = 0
        while true {
            if index >= maxByteCount { return .failure(.invalidValue) }
            if offset + index >= bytes.count { return .failure(.insufficientData) }
            let byte = bytes[offset + index]
            if index == 9, byte > 1 { return .failure(.invalidValue) }
            value |= UInt64(byte & 0x7F) << UInt64(7 * index)
            index += 1
            if byte < 0x80 {
                if requiringMinimal, index > 1, byte == 0 { return .failure(.invalidValue) }
                return .success((value, index))
            }
        }
    }

    static func encodedLEB128(_ value: UInt64, padTo byteCount: Int? = nil) -> [UInt8] {
        let count = byteCount ?? LEB128.byteCount(of: value)
        var bytes: [UInt8] = []
        var remaining = value
        for index in 0..<count {
            bytes.append(UInt8(remaining & 0x7F) | (index + 1 < count ? 0x80 : 0))
            remaining >>= 7
        }
        return bytes
    }

    /// Every length 1–10, minimal and padded, at every distance from the end of the span (the word path needs 8
    /// bytes), against the byte-at-a-time reference, for every `maxByteCount` and both minimal settings.
    @Test func leb128MatchesReference() {
        var generator = SplitMix64(seed: 0x1EB1_28)
        var cases: [[UInt8]] = []
        for length in 1...10 {
            for _ in 0..<20 {
                let bits = min(64, 7 * length)
                let value = bits == 64 ? generator.next() : generator.next() & (1 << UInt64(bits) - 1)
                cases.append(Self.encodedLEB128(value))
                cases.append(Self.encodedLEB128(value >> 7, padTo: length)) // Padded when shorter.
            }
        }
        cases.append([0x80, 0x00]) // Zero, padded.
        cases.append([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02]) // A 65th bit: invalid.
        cases.append([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]) // Eleven bytes: invalid.
        for encoded in cases {
            for trailing in [0, 1, 3, 7, 8, 12] {
                for truncate in [0, 1] where truncate < encoded.count {
                    let bytes = Array(encoded.dropLast(truncate)) + (truncate == 0 ? [UInt8](repeating: 0xAA, count: trailing) : [])
                    for maxByteCount in [1, 2, 4, 8, 9, 10] {
                        for minimal in [false, true] {
                            let expected = Self.referenceLEB128(bytes, at: 0, maxByteCount: maxByteCount, requiringMinimal: minimal)
                            let encoding = LEB128(maxByteCount: maxByteCount, requiringMinimal: minimal)
                            let decoded = encoding.decode(bytes.span.bytes, at: 0)
                            let actual: Result<(value: UInt64, byteCount: Int), BytesError> = switch decoded.byteCount {
                            case 1...: .success(decoded)
                            case 0: .failure(.insufficientData)
                            default: .failure(.invalidValue)
                            }
                            switch (expected, actual) {
                            case let (.success(e), .success(a)): #expect(e.0 == a.value && e.1 == a.byteCount, "\(bytes) \(maxByteCount) \(minimal)")
                            case let (.failure(e), .failure(a)): #expect(e == a, "\(bytes) \(maxByteCount) \(minimal)")
                            default: Issue.record("\(bytes) max \(maxByteCount) minimal \(minimal): \(expected) against \(actual)")
                            }
                        }
                    }
                }
            }
        }
    }

    /// Every pair of bytes (the inline 2-byte path) ending the span, starting 1 or 2 bytes before its end, behind a
    /// filler byte, for each `maxByteCount` and both minimal settings, against the byte-at-a-time reference.
    @Test func leb128EveryPairAtTheEnd() {
        var failures = 0
        for pair in 0..<0x1_0000 {
            let bytes: [UInt8] = [0x55, UInt8(truncatingIfNeeded: pair), UInt8(truncatingIfNeeded: pair >> 8)]
            for offset in [1, 2] {
                for maxByteCount in [1, 2, 4, 10] {
                    for minimal in [false, true] {
                        let decoded = LEB128(maxByteCount: maxByteCount, requiringMinimal: minimal).decode(bytes.span.bytes, at: offset)
                        let matches = switch Self.referenceLEB128(bytes, at: offset, maxByteCount: maxByteCount, requiringMinimal: minimal) {
                        case let .success((value, count)): decoded == (value, count)
                        case .failure(.insufficientData): decoded.byteCount == 0
                        case .failure: decoded.byteCount == -1
                        }
                        if !matches, failures < 10 {
                            failures += 1
                            Issue.record("\(bytes) at \(offset), max \(maxByteCount), minimal \(minimal): \(decoded)")
                        }
                    }
                }
            }
        }
    }

    @Test func leb128ReadIsAtomic() throws {
        let bytes: [UInt8] = [0x01, 0x80, 0x80]
        var reader = AlignedBytesReader(bytes.span)
        #expect(try reader.read(.leb128()) == 1)
        #expect(throws: BytesError.insufficientData) { _ = try reader.read(.leb128()) }
        let afterShort = reader.byteOffset
        #expect(afterShort == 1)
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(.leb128(maxByteCount: 2)) }
        let afterLong = reader.byteOffset
        #expect(afterLong == 1)
    }

    @Test func leb128WriteLimits() throws {
        var buffer = [UInt8](repeating: 0, count: 16)
        var span = buffer.mutableSpan
        var writer = AlignedBytesWriter(&span)
        #expect(throws: BytesError.invalidValue) { try writer.write(1 << 28, as: .leb128(maxByteCount: 4)) }
        try writer.write((1 << 28) - 1, as: .leb128(maxByteCount: 4))
        #expect(writer.byteCount == 4)
    }

    // MARK: QUIC

    @Test func quicRoundTrips() throws {
        // RFC 9000 §A.1's examples, then every length's bounds.
        let examples: [([UInt8], UInt64)] = [
            ([0xC2, 0x19, 0x7C, 0x5E, 0xFF, 0x14, 0xE8, 0x8C], 151_288_809_941_952_652),
            ([0x9D, 0x7F, 0x3E, 0x7D], 494_878_333),
            ([0x7B, 0xBD], 15293),
            ([0x25], 37),
            ([0x40, 0x25], 37), // Not minimal: allowed.
        ]
        for (bytes, value) in examples {
            var reader = AlignedBytesReader(bytes.span)
            #expect(try reader.read(.quic) == value)
            let atEnd = reader.isAtEnd
            #expect(atEnd)
            for cut in 0..<bytes.count {
                let prefix = Array(bytes.prefix(cut))
                var short = AlignedBytesReader(prefix.span)
                #expect(throws: BytesError.insufficientData) { _ = try short.read(.quic) }
                let offset = short.byteOffset
                #expect(offset == 0)
            }
        }
        for value: UInt64 in [0, 63, 64, 16383, 16384, (1 << 30) - 1, 1 << 30, QUICVarint.maxValue] {
            var buffer = [UInt8](repeating: 0, count: 8)
            var span = buffer.mutableSpan
            var writer = AlignedBytesWriter(&span)
            try writer.write(value, as: .quic)
            let count = writer.byteCount
            #expect(count == QUICVarint().byteCount(of: value))
            _ = consume writer
            _ = consume span
            var reader = AlignedBytesReader(buffer.span)
            #expect(try reader.read(.quic) == value)
            let offset = reader.byteOffset
            #expect(offset == count)
        }
        #expect(QUICVarint().byteCount(of: QUICVarint.maxValue + 1) == nil)
    }

    @Test func encodedSections() throws {
        // A QUIC-length section of 3 bytes, then a LEB128-length one checked to its end by a closure.
        let bytes: [UInt8] = [0x03, 0xAA, 0xBB, 0xCC, 0x02, 0x05, 0x06, 0x01, 0x07]
        var reader = AlignedBytesReader(bytes.span)
        var first = try reader.read(sectionPrefixedBy: .quic)
        let firstCount = first.remainingByteCount
        #expect(firstCount == 3)
        _ = try first.read(byteCount: 3)
        let sum = try reader.read(sectionPrefixedBy: .leb128()) { section throws(BytesError) in
            try UInt64(section.read(UInt8.self)) + UInt64(section.read(UInt8.self))
        }
        #expect(sum == 11)
        // A body that leaves bytes unread: trailingData, nothing consumed.
        let start = reader.byteOffset
        #expect(throws: BytesError.trailingData) {
            try reader.read(sectionPrefixedBy: .leb128()) { (_: inout AlignedBytesReader) throws(BytesError) in }
        }
        let after = reader.byteOffset
        #expect(after == start)
        let zero: [UInt8] = [0x00]
        var empty = AlignedBytesReader(zero.span)
        try empty.read(sectionPrefixedBy: .leb128()) { (_: inout AlignedBytesReader) throws(BytesError) in }
        let emptyAtEnd = empty.isAtEnd
        #expect(emptyAtEnd)
    }

    @Test func encodedSectionWriterMoves() throws {
        // 300 bytes need two bytes of LEB128 but four were reserved: the section moves down by two.
        var buffer = [UInt8](repeating: 0xEE, count: 320)
        var span = buffer.mutableSpan
        var writer = AlignedBytesWriter(&span)
        try writer.write(sectionPrefixedBy: .leb128(maxByteCount: 4)) { section throws(BytesError) in
            for index in 0..<300 {
                try section.write(UInt8(truncatingIfNeeded: index))
            }
        }
        #expect(writer.byteCount == 302)
        _ = consume writer
        _ = consume span
        var reader = AlignedBytesReader(buffer.span)
        var body = try reader.read(sectionPrefixedBy: .leb128())
        let count = body.remainingByteCount
        #expect(count == 300)
        for index in 0..<300 {
            #expect(try body.read(UInt8.self) == UInt8(truncatingIfNeeded: index))
        }
    }

    // MARK: Runs in the cursor's order

    @Test func orderedRuns() throws {
        let bytes: [UInt8] = [0x00, 0x00, 0x00, 0x01, 0xFF, 0xFF, 0xFF, 0xFE, 0x12, 0x34]
        var big = BigEndianBytesReader(bytes.span)
        #expect(try big.read(UInt32.self, count: 2) == [1, 0xFFFF_FFFE])
        #expect(throws: BytesError.insufficientData) { _ = try big.read(UInt32.self, count: 1) }
        #expect(throws: BytesError.invalidValue) { _ = try big.read(UInt16.self, count: -1) }
        #expect(try big.read(Int16.self, count: 1) == [0x1234])
        var little = LittleEndianBytesReader(bytes.span)
        #expect(try little.read(Int32.self, count: 2) == [0x0100_0000, -0x0100_0001])
        // Every count around the vector widths, against reads one at a time.
        let long = SampleBytes.random(1031, seed: 7)
        for count in [0, 1, 3, 4, 7, 8, 15, 16, 17, 63, 64, 65, 257] {
            var bulk = BigEndianBytesReader(long.span)
            var single = BigEndianBytesReader(long.span)
            let values = try bulk.read(UInt32.self, count: count)
            for value in values {
                #expect(try value == single.read(UInt32.self))
            }
            let (bulkOffset, singleOffset) = (bulk.byteOffset, single.byteOffset)
            #expect(bulkOffset == singleOffset)
        }
    }

    @Test func signedRuns() throws {
        // 24-bit big-endian samples: 1, -2, the extremes.
        let bytes: [UInt8] = [0x00, 0x00, 0x01, 0xFF, 0xFF, 0xFE, 0x7F, 0xFF, 0xFF, 0x80, 0x00, 0x00]
        var reader = BigEndianBytesReader(bytes.span)
        #expect(try reader.read(Int32.self, asSigned: Byte3.self, count: 4) == [1, -2, 0x7F_FFFF, -0x80_0000])
        var aligned = AlignedBytesReader(bytes.span)
        // As little-endian 48-bit values: 0xFEFF_FF01_0000 (negative), then 0x0000_80FF_FF7F.
        #expect(try aligned.read(Int64.self, asSigned: Byte6.self, .littleEndian, count: 2) == [
            Int64(bitPattern: 0xFFFF_FEFF_FF01_0000), 0x80FF_FF7F,
        ])
        // Every count (the shuffle paths and their remainders), both orders, against reads one at a time.
        let long = SampleBytes.random(3 * 300 + 2, seed: 11)
        for order in [ByteOrder.bigEndian, .littleEndian] {
            for count in [0, 1, 4, 5, 15, 16, 17, 21, 22, 63, 64, 65, 300] {
                var bulk = AlignedBytesReader(long.span)
                var single = AlignedBytesReader(long.span)
                let values = try bulk.read(Int32.self, asSigned: Byte3.self, order, count: count)
                for value in values {
                    #expect(try value == single.read(Int32.self, asSigned: Byte3.self, order))
                }
                let (bulkOffset, singleOffset) = (bulk.byteOffset, single.byteOffset)
                #expect(bulkOffset == singleOffset)
            }
        }
        // Bit-addressable, partway through a byte.
        var bits = BytesReader(bytes.span)
        _ = try bits.read(Bits<4>.self)
        #expect(try bits.read(Int32.self, asSigned: Byte3.self, .bigEndian, count: 1) == [0x1F]) // 0 0001 F|F
    }

    // MARK: Floating point

    @Test func floats() throws {
        var buffer = [UInt8](repeating: 0, count: 12)
        var span = buffer.mutableSpan
        var writer = BigEndianBytesWriter(&span)
        try writer.write(Float(1.5))
        try writer.write(Double(-2.25))
        _ = consume writer
        _ = consume span
        #expect(buffer.prefix(4) == [0x3F, 0xC0, 0x00, 0x00])
        var reader = BigEndianBytesReader(buffer.span)
        #expect(try reader.read(Float.self) == 1.5)
        #expect(try reader.read(Double.self) == -2.25)

        var other = [UInt8](repeating: 0, count: 12)
        var otherSpan = other.mutableSpan
        var aligned = AlignedBytesWriter(&otherSpan)
        try aligned.write(Float(3.0), .littleEndian)
        try aligned.write(Double.pi, .bigEndian)
        _ = consume aligned
        _ = consume otherSpan
        #expect(other.prefix(4) == [0x00, 0x00, 0x40, 0x40])
        var restart = AlignedBytesReader(other.span)
        #expect(try restart.read(Float.self, .littleEndian) == 3.0)
        #expect(try restart.read(Double.self, .bigEndian) == .pi)
    }

    // MARK: Offsets and counts beyond Int

    @Test func countsBeyondIntAreInvalid() {
        let bytes: [UInt8] = [1, 2, 3]
        #expect(throws: BytesError.invalidValue) { _ = try AlignedBytesReader(bytes.span.bytes, atByteOffset: UInt64.max) }
        #expect(throws: BytesError.invalidValue) { _ = try BytesReader(bytes.span.bytes, atByteOffset: UInt64.max) }
        var reader = AlignedBytesReader(bytes.span)
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(byteCount: UInt64.max) }
        #expect(throws: BytesError.insufficientData) { _ = try reader.read(byteCount: UInt64(4)) }
        #expect(throws: BytesError.insufficientData) { _ = try AlignedBytesReader(bytes.span.bytes, atByteOffset: UInt64(4)) }
    }

    // MARK: Hand-written parsers consume nothing when they throw

    struct HalfReads: BinaryParsable {
        init<Mode: BytesCursorMode>(parsing reader: inout GenericBytesReader<Mode>) throws(BytesError) {
            _ = try reader.read(UInt8.self)
            throw .invalidValue // After consuming a byte.
        }
    }

    @Test func handWrittenParseRewinds() {
        let bytes: [UInt8] = [1, 2, 3]
        var reader = AlignedBytesReader(bytes.span)
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(HalfReads.self) }
        let offset = reader.byteOffset
        #expect(offset == 0)
    }

    // MARK: Locations, regions, and checksums

    @Test func locatedInTheWholeFile() throws {
        let file: [UInt8] = Array(0..<32)
        var reader = AlignedBytesReader(file.span)
        try reader.skip(byteCount: 10)
        var section = try reader.readSection(byteCount: 8)
        try section.skip(byteCount: 3)
        let error = section.located(.invalidValue, in: file.span.bytes)
        #expect(error.byteOffset == 13 && error.error == .invalidValue)
        let local = section.located(.mismatch)
        #expect(local.byteOffset == 3)

        // An empty section may have no address: located in itself.
        let empty: [UInt8] = []
        let none = AlignedBytesReader(empty.span)
        let unplaced = none.located(.insufficientData, in: file.span.bytes)
        #expect(unplaced.byteOffset == 0)
    }

    @Test func bytesSinceAndChecksums() throws {
        let body: [UInt8] = Array("checksummed".utf8)
        let crc = CRC32.checksum(body.span.bytes)
        let bytes = try [UInt8](alignedByteCapacity: body.count + 5) { (writer) throws(BytesError) in
            try writer.write(Byte(0xAA))
            try writer.write(body.span.bytes)
            try writer.write(crc, as: Byte4.self, .littleEndian)
        }
        var reader = AlignedBytesReader(bytes.span)
        _ = try reader.read(Byte.self)
        let start = reader.position
        #expect(reader.bytes(since: start).byteCount == 0)
        _ = try reader.read(byteCount: body.count)
        #expect([UInt8](copying: reader.bytes(since: start)) == body)
        try reader.expectChecksum(CRC32.self, since: start, equals: crc)
        #expect(throws: BytesError.checksumMismatch) { try reader.expectChecksum(CRC32.self, since: start, equals: crc ^ 1) }
        let stated = try reader.read(UInt32.self, as: Byte4.self, .littleEndian)
        #expect(stated == crc)
        #expect(reader.bytes(since: start).byteCount == body.count + 4)
    }

    // MARK: Streams whose input arrives in pieces

    /// A frame: a type byte, a LEB128 length, then that many bytes; read only when it's all there.
    static func frame(_ reader: inout AlignedBytesReader) throws(BytesError) -> (type: UInt8, body: [UInt8])? {
        guard let (type, length) = try reader.ifComplete({ reader throws(BytesError) in
            try (reader.read(UInt8.self), reader.read(.leb128(maxByteCount: 4)))
        }) else { return nil }
        guard var body = try reader.readSectionIfComplete(byteCount: Int(length)) else {
            // The header was there and the body isn't: the caller retries from the header.
            return nil
        }
        return (type, [UInt8](copying: body.readRemainingBytes()))
    }

    @Test func framesArriveInPieces() throws {
        let payload: [UInt8] = Array(repeating: 0x5A, count: 200)
        let whole = try [UInt8](alignedByteCapacity: 210) { (writer) throws(BytesError) in
            try writer.write(UInt8(3))
            try writer.write(UInt64(payload.count), as: .leb128())
            try writer.write(payload.span.bytes)
            try writer.write(UInt8(9))
        }
        // Every cut before the frame ends waits; the header-only cuts leave the cursor at the frame's start too.
        let frameEnd = whole.count - 1
        for cut in 0..<frameEnd {
            let prefix = Array(whole[..<cut])
            var reader = AlignedBytesReader(prefix.span)
            let result = try Self.frame(&reader)
            let offset = reader.byteOffset
            #expect(result == nil && (offset == 0 || offset == 3), "cut \(cut)")
        }
        var reader = AlignedBytesReader(whole.span)
        let frame = try #require(try Self.frame(&reader))
        #expect(frame.type == 3 && frame.body == payload)
        #expect(try reader.read(UInt8.self) == 9)

        // Errors other than insufficient data are thrown, the cursor back where it was.
        let bad: [UInt8] = [3, 0x80, 0x80, 0x80, 0x80, 0x01]
        var badReader = AlignedBytesReader(bad.span)
        #expect(throws: BytesError.invalidValue) { _ = try Self.frame(&badReader) }
        let badOffset = badReader.byteOffset
        #expect(badOffset == 0)
        #expect(throws: BytesError.invalidValue) { _ = try badReader.readSectionIfComplete(byteCount: -1) }
    }

    @Test func magicNumbersThatMayNotHaveArrived() throws {
        let xz: [UInt8] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00, 0x00]
        let magic: Byte6 = 0xFD_37_7A_58_5A_00
        for cut in 0...xz.count {
            let prefix = Array(xz[..<cut])
            var reader = AlignedBytesReader(prefix.span)
            let complete = try reader.expectIfComplete(magic)
            let offset = reader.byteOffset
            #expect(complete == (cut >= 6) && offset == (cut >= 6 ? 6 : 0), "cut \(cut)")
        }
        // A wrong byte among those present throws as soon as it arrives.
        let wrong: [UInt8] = [0xFD, 0x37, 0x7B]
        var reader = AlignedBytesReader(wrong.span)
        #expect(throws: BytesError.mismatch) { _ = try reader.expectIfComplete(magic) }
        // Masked bits don't count, present or not.
        #expect(try reader.expectIfComplete(Byte6(0xFD_37_7A_00_00_00), mask: Byte6(0xFF_FF_00_00_00_00)) == false)
        var full = AlignedBytesReader(xz.span)
        #expect(try full.expectIfComplete(Byte4(0xFD_37_00_58), mask: Byte4(0xFF_FF_00_FF)))
        #expect(throws: BytesError.mismatch) { _ = try full.expectIfComplete(Byte2(0x5A_01)) }
    }

    // MARK: Alignment and modes

    @Test func skippingToAMultiple() throws {
        let bytes = [UInt8](repeating: 0, count: 13)
        var reader = AlignedBytesReader(bytes.span)
        var offsets: [Int] = []
        try reader.skip(toMultipleOf: 4)
        offsets.append(reader.byteOffset)
        try reader.skip(byteCount: 1)
        try reader.skip(toMultipleOf: 4)
        offsets.append(reader.byteOffset)
        try reader.skip(byteCount: 1)
        try reader.skip(toMultipleOf: 8)
        offsets.append(reader.byteOffset)
        try reader.skip(byteCount: 1)
        #expect(throws: BytesError.insufficientData) { try reader.skip(toMultipleOf: 8) } // 16 is past 13.
        offsets.append(reader.byteOffset)
        #expect(offsets == [0, 4, 8, 9])
    }

    @Test func skippingToAMultipleOfAStreamOffset() throws {
        let bytes = [UInt8](repeating: 0, count: 13)
        // A chunk that starts at stream offset 6: stream offset 8 is chunk offset 2.
        var chunk = AlignedBytesReader(bytes.span)
        var offsets: [Int] = []
        try chunk.skip(toMultipleOf: 4, relativeTo: -6)
        offsets.append(chunk.byteOffset)
        try chunk.skip(toMultipleOf: 4, relativeTo: -6)
        offsets.append(chunk.byteOffset)
        try chunk.skip(byteCount: 9)
        #expect(throws: BytesError.insufficientData) { try chunk.skip(toMultipleOf: 4, relativeTo: -6) }
        offsets.append(chunk.byteOffset)
        #expect(offsets == [2, 2, 11])
    }

    @Test func switchingByteAlignedModes() throws {
        let bytes: [UInt8] = [0x7F, 0x45, 0x4C, 0x46, 0x02, 0x02, 0x01, 0x02, 0x03, 0x04]
        var reader = AlignedBytesReader(bytes.span)
        try reader.expect(0x7F_45_4C_46 as Byte4)
        _ = try reader.read(Byte.self)
        #expect(try reader.read(UInt8.self) == 2)
        var bigEndian = BigEndianBytesReader(reader)
        #expect(try bigEndian.read(UInt16.self) == 0x0102)
        var little = LittleEndianBytesReader(bigEndian)
        #expect(try little.read(UInt16.self) == 0x0403)
        let back = AlignedBytesReader(little)
        let atEnd = back.isAtEnd
        #expect(atEnd)
    }

    // MARK: Scans from an offset

    @Test func scansFromAnOffset() {
        let bytes = SampleBytes.random(300, seed: 7).map { $0 == 0x0A ? 0x0B : $0 }
        for newline in [0, 1, 15, 16, 17, 150, 284, 299] {
            var text = bytes
            text[newline] = 0x0A
            let span = text.span.bytes
            for start in [0, 1, 16, newline, newline + 1, 299, 300] where start <= 300 {
                let found = span.firstByteOffset(where: { $0.matching(0x0A) }, from: start)
                #expect(found == (start <= newline ? newline : nil), "newline \(newline), start \(start)")
            }
        }
    }

    @Test(arguments: [1, 2, 3, 7, 16, 17, 40])
    func substringSearchMatchesNaive(length: Int) {
        // Few distinct bytes, so first and last bytes often match where the needle doesn't.
        let haystack = SampleBytes.random(517, seed: UInt64(length)).map { $0 & 0x03 }
        var generator = SplitMix64(seed: UInt64(length))
        for _ in 0..<40 {
            let at = Int(generator.next() % UInt64(haystack.count - length + 1))
            let needle = Array(haystack[at..<(at + length)])
            for start in [0, 1, at, at + 1, haystack.count - length, haystack.count] {
                var naive: Int?
                if start <= haystack.count - length {
                    for offset in start...(haystack.count - length) where Array(haystack[offset..<(offset + length)]) == needle {
                        naive = offset
                        break
                    }
                }
                #expect(haystack.span.bytes.firstByteOffset(of: needle.span.bytes, from: start) == naive, "start \(start)")
            }
        }
        let empty: [UInt8] = []
        #expect(haystack.span.bytes.firstByteOffset(of: empty.span.bytes, from: 5) == 5)
        #expect(empty.span.bytes.firstByteOffset(of: haystack.span.bytes) == nil)
    }

    // MARK: Strings

    @Test func terminatedReadsWithALimit() throws {
        let bytes = Array("name\0longer name\0".utf8)
        var reader = AlignedBytesReader(bytes.span)
        #expect(try String(copying: reader.read(utf8TerminatedBy: 0, maxByteCount: 4)) == "name")
        // 11 bytes before the terminator: a limit of 10 refuses it, whatever follows.
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(utf8TerminatedBy: 0, maxByteCount: 10) }
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(bytesTerminatedBy: 0, maxByteCount: 10) }
        #expect(try reader.read(bytesTerminatedBy: 0, maxByteCount: 11).byteCount == 11)

        // No terminator within reach: invalid if the limit ran out first, else more data might bring one.
        let open = Array("unterminated".utf8)
        var short = AlignedBytesReader(open.span)
        #expect(throws: BytesError.invalidValue) { _ = try short.read(bytesTerminatedBy: 0, maxByteCount: 5) }
        #expect(throws: BytesError.insufficientData) { _ = try short.read(bytesTerminatedBy: 0, maxByteCount: 12) }
        #expect(throws: BytesError.insufficientData) { _ = try short.read(utf8TerminatedBy: 0) }
        let offset = short.byteOffset
        #expect(offset == 0)
    }

    @Test func utf8TerminatedInOnePass() throws {
        // ASCII, non-ASCII before the terminator, a non-ASCII terminator, invalid UTF-8, and every length around 16.
        for length in [0, 1, 15, 16, 17, 40] {
            for text in [String(repeating: "a", count: length), String(repeating: "a", count: length) + "é", "é" + String(repeating: "b", count: length)] {
                let bytes = Array(text.utf8) + [0x0A] + Array("next".utf8)
                var reader = AlignedBytesReader(bytes.span)
                #expect(try String(copying: reader.read(utf8TerminatedBy: 0x0A)) == text)
                #expect(try reader.read(Byte4.self) == Byte4(ascii: "next"))
            }
        }
        let invalid: [UInt8] = [0x61, 0xC3, 0x28, 0x00]
        var reader = AlignedBytesReader(invalid.span)
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(utf8TerminatedBy: 0) }
        // Non-ASCII, and no terminator: still waits for more.
        let unfinished: [UInt8] = [0x61, 0xC3, 0xA9]
        var waiting = AlignedBytesReader(unfinished.span)
        #expect(throws: BytesError.insufficientData) { _ = try waiting.read(utf8TerminatedBy: 0) }
        #expect(throws: BytesError.invalidValue) { _ = try waiting.read(utf8TerminatedBy: 0, maxByteCount: 1) }
        // A terminator above 0x7F.
        let latin: [UInt8] = [0x61, 0x62, 0xFF, 0x63]
        var latinReader = AlignedBytesReader(latin.span)
        #expect(try String(copying: latinReader.read(utf8TerminatedBy: 0xFF)) == "ab")
    }

    @Test func paddedFields() throws {
        let bytes = Array("tar\0\0\0\0\0user    full".utf8)
        var reader = AlignedBytesReader(bytes.span)
        #expect(try [UInt8](copying: reader.read(bytesPaddedTo: 8)) == Array("tar".utf8))
        #expect(try String(copying: reader.read(utf8PaddedTo: 8, padding: 0x20)) == "user")
        #expect(try String(copying: reader.read(utf8PaddedTo: 4)) == "full") // No padding: the whole field.
        #expect(throws: BytesError.insufficientData) { _ = try reader.read(bytesPaddedTo: 1) }
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(bytesPaddedTo: -1) }
        let invalid: [UInt8] = [0xC3, 0x28, 0, 0]
        var invalidReader = AlignedBytesReader(invalid.span)
        #expect(throws: BytesError.invalidValue) { _ = try invalidReader.read(utf8PaddedTo: 4) }
        let offset = invalidReader.byteOffset
        #expect(offset == 0)
    }

    /// TarWalker's `number` for octal fields (NativeAEA), as the reference for `asciiOctalField`.
    static func tarNumber(_ field: [UInt8]) -> Int? {
        var index = 0, value = 0, digits = 0
        while index < field.count, field[index] == 0x20 {
            index += 1
        }
        while index < field.count {
            let byte = field[index]
            if byte == 0 || byte == 0x20 { break }
            guard byte >= 0x30, byte <= 0x37 else { return nil }
            digits += 1
            guard digits <= 21 else { return nil }
            value = value &<< 3 | Int(byte &- 0x30)
            index += 1
        }
        return value
    }

    @Test func octalFieldsMatchTar() throws {
        var fields: [[UInt8]] = [
            Array("00000001750 ".utf8), Array("0000644\0".utf8), Array("   755 \0".utf8), Array("        ".utf8),
            [0, 0, 0, 0], Array("12345670123".utf8), Array("777777777777777777777".utf8), Array("7777777777777777777777".utf8),
            Array("0001 9".utf8), Array("00018".utf8), Array(" 1 2".utf8), [0x80, 0, 0, 1], Array("17\0garbage".utf8),
        ]
        var generator = SplitMix64(seed: 12)
        for _ in 0..<500 {
            let width = Int(generator.next() % 24) + 1
            let alphabet: [UInt8] = Array("0123456789 \0".utf8)
            fields.append((0..<width).map { _ in alphabet[Int(generator.next() % UInt64(alphabet.count))] })
        }
        for field in fields {
            var reader = AlignedBytesReader(field.span)
            let expected = Self.tarNumber(field)
            if let expected {
                #expect(try reader.read(Int.self, asciiOctalField: field.count) == expected, "\(field)")
                let atEnd = reader.isAtEnd
                #expect(atEnd)
            } else {
                #expect(throws: BytesError.invalidValue, "\(field)") { _ = try reader.read(Int.self, asciiOctalField: field.count) }
                let offset = reader.byteOffset
                #expect(offset == 0)
            }
        }
        let small = Array("777".utf8)
        var reader = AlignedBytesReader(small.span)
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(UInt8.self, asciiOctalField: 3) } // 511
        #expect(throws: BytesError.insufficientData) { _ = try reader.read(Int.self, asciiOctalField: 4) }
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(Int.self, asciiOctalField: 0) }
    }

    @Test func utf16Terminated() throws {
        for text in ["", "a", "plain.txt", "naïve résumé", "emoji 😀 file", String(repeating: "x", count: 40)] {
            for order in [ByteOrder.littleEndian, .bigEndian] {
                var bytes: [UInt8] = [0x55] // An odd start: units count from the cursor.
                for unit in text.utf16 + [0] {
                    bytes += order == .littleEndian ? [UInt8(unit & 0xFF), UInt8(unit >> 8)] : [UInt8(unit >> 8), UInt8(unit & 0xFF)]
                }
                bytes.append(0x77)
                var reader = AlignedBytesReader(bytes.span)
                _ = try reader.read(Byte.self)
                #expect(try reader.read(utf16TerminatedBy: 0, order) == text)
                #expect(try reader.read(UInt8.self) == 0x77)
            }
        }
        // Zero bytes straddling two units don't end the text; no terminator waits.
        let bytes: [UInt8] = [0x41, 0x00, 0x00, 0x42, 0x00, 0x00]
        var reader = AlignedBytesReader(bytes.span)
        #expect(try reader.read(utf16TerminatedBy: 0, .littleEndian) == "A\u{4200}")
        var bigEndian = AlignedBytesReader(bytes.span)
        #expect(try bigEndian.read(utf16TerminatedBy: 0, .bigEndian) == "\u{4100}B")
        let odd: [UInt8] = [0x41, 0x00, 0x00]
        var oddReader = AlignedBytesReader(odd.span)
        #expect(throws: BytesError.insufficientData) { _ = try oddReader.read(utf16TerminatedBy: 0, .littleEndian) }
        // An unpaired surrogate becomes U+FFFD.
        let lone: [UInt8] = [0x00, 0xD8, 0x41, 0x00, 0x00, 0x00]
        var loneReader = AlignedBytesReader(lone.span)
        #expect(try loneReader.read(utf16TerminatedBy: 0, .littleEndian) == "\u{FFFD}A")
    }

    // MARK: ASCII

    @Test func hexDigitsUpTo() throws {
        for text in ["0", "f", "1A2b", "7fffffff", "123456789abcdef0", "FFFFFFFFFFFFFFFF"] {
            for suffix in ["", ";ext\r\n", "\r\n"] {
                for limit in [8, 16] {
                    let bytes = Array((text + suffix).utf8)
                    var reader = AlignedBytesReader(bytes.span)
                    let digits = min(text.count, limit)
                    let expected = UInt64(text.prefix(digits), radix: 16)!
                    #expect(try reader.read(UInt64.self, asciiHexDigitsUpTo: limit) == expected, "\(text)\(suffix) \(limit)")
                    let offset = reader.byteOffset
                    #expect(offset == digits)
                }
            }
        }
        let bytes = Array("g1".utf8)
        var reader = AlignedBytesReader(bytes.span)
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(Int.self, asciiHexDigitsUpTo: 4) }
        #expect(throws: BytesError.invalidValue) { _ = try reader.read(Int.self, asciiHexDigitsUpTo: 17) }
        let wide = Array("1ff".utf8)
        var wideReader = AlignedBytesReader(wide.span)
        #expect(throws: BytesError.invalidValue) { _ = try wideReader.read(UInt8.self, asciiHexDigitsUpTo: 4) }
        let none: [UInt8] = []
        var empty = AlignedBytesReader(none.span)
        #expect(throws: BytesError.insufficientData) { _ = try empty.read(Int.self, asciiHexDigitsUpTo: 4) }
    }

    /// Every digit count against every limit, in either case, with 0 to 12 bytes after the digits (so the data
    /// ends before, inside, and past both words of the 16-digit path), against a digit-at-a-time reference.
    @Test func hexDigitsUpToEveryLengthAndLimit() throws {
        func reference(_ bytes: [UInt8], limit: Int) -> (value: UInt64, count: Int)? {
            var value: UInt64 = 0, count = 0
            while count < limit, count < bytes.count, let digit = Character(Unicode.Scalar(bytes[count])).hexDigitValue {
                value = value << 4 | UInt64(digit)
                count += 1
            }
            return count == 0 ? nil : (value, count)
        }
        let alphabet = Array("0123456789abcdefABCDEF".utf8)
        var random = SplitMix64(seed: 16)
        for digitCount in 1...17 {
            for upper in [false, true] {
                var digits = (0..<digitCount).map { _ in alphabet[Int(random.next() % 22)] }
                if upper { digits = digits.map { $0 >= 0x61 ? $0 - 0x20 : $0 } }
                for trailing in 0...12 {
                    // After the digits: a byte that ends them (`;`, `g`, a byte above 0x7F, CR), then filler.
                    let stop: UInt8 = [0x3B, 0x67, 0xC3, 0x0D][trailing % 4]
                    let bytes = digits + (trailing == 0 ? [] : [stop] + Array(repeating: 0x20, count: trailing - 1))
                    for limit in 1...16 {
                        var reader = AlignedBytesReader(bytes.span)
                        let expected = reference(bytes, limit: limit)
                        let label = "\(String(decoding: bytes, as: UTF8.self)) \(limit)"
                        #expect(try reader.read(UInt64.self, asciiHexDigitsUpTo: limit) == expected?.value, "\(label)")
                        let offset = reader.byteOffset
                        #expect(offset == expected?.count, "\(label)")
                    }
                }
            }
        }
    }

    /// Byte groups read from spans of 0 to 9 bytes at every offset, both orders, against a cursor at the offset;
    /// negative, beyond `Int`, and truncating `UInt64` offsets.
    @Test func positionedGroupReads() throws {
        for count in 0...9 {
            let bytes: [UInt8] = (0..<count).map { UInt8($0 &* 29 &+ 1) }
            let span = bytes.span.bytes
            for offset in 0...(count + 2) {
                if offset + 4 <= count {
                    let group = try AlignedBytesReader(span, atByteOffset: offset).peek(Byte4.self)
                    #expect(try span.read(Byte4.self, .littleEndian, at: offset) == group.littleEndian)
                    #expect(try span.read(Byte4.self, .bigEndian, at: UInt64(offset)) == group.bigEndian)
                } else {
                    #expect(throws: BytesError.insufficientData) { _ = try span.read(Byte4.self, .littleEndian, at: offset) }
                }
            }
            for offset in [-1, -4, Int.min] {
                #expect(throws: BytesError.invalidValue) { _ = try span.read(Byte4.self, .littleEndian, at: offset) }
            }
            for offset: UInt64 in [0xFFFF_FFFF_FFFF_FFFC, .max] {
                #expect(throws: BytesError.invalidValue) { _ = try span.read(Byte2.self, .bigEndian, at: offset) }
            }
        }
    }

    /// The bytes from an offset: the rest, or empty at, past, and before the span.
    @Test func bytesFromAnOffset() {
        let bytes: [UInt8] = Array(0..<10)
        let span = bytes.span.bytes
        for offset in 0...10 {
            #expect(span.bytes(from: offset).byteCount == 10 - offset)
            let rest = span.bytes(from: UInt64(offset))
            #expect(rest.byteCount == 10 - offset)
            if offset < 10 { #expect(rest.load(fromByteOffset: 0, as: UInt8.self) == UInt8(offset)) }
        }
        for offset in [11, Int.max, -1, Int.min] {
            #expect(span.bytes(from: offset).byteCount == 0)
        }
        #expect(span.bytes(from: UInt64.max).byteCount == 0)
        #expect(span.bytes(from: Int8(-1)).byteCount == 0)
    }

    /// Every length from 1 to 20, valid and with a non-digit at each position (the inline path's overlapping loads
    /// at 1–8, the loops beyond), against a digit-at-a-time reference; and each type's bounds.
    @Test func integersFromDigitsOfEveryLength() throws {
        func reference(_ bytes: [UInt8]) -> UInt64? {
            guard !bytes.isEmpty else { return nil }
            var value: UInt64 = 0
            for byte in bytes {
                guard (0x30...0x39).contains(byte) else { return nil }
                let (times10, overflow) = value.multipliedReportingOverflow(by: 10)
                let (sum, carry) = times10.addingReportingOverflow(UInt64(byte - 0x30))
                guard !overflow, !carry else { return nil }
                value = sum
            }
            return value
        }
        var random = SplitMix64(seed: 10)
        for length in 1...20 {
            for _ in 0..<20 {
                let digits = (0..<length).map { _ in UInt8(0x30 + random.next() % 10) }
                #expect((try? UInt64(asciiDigits: digits.span.bytes)) == reference(digits), "\(digits)")
                // Inside more digits: a load outside the span would read them.
                let surrounded = [UInt8](repeating: 0x39, count: 8) + digits + [UInt8](repeating: 0x39, count: 8)
                let slice = surrounded.span.bytes.extracting(8..<8 + length)
                #expect((try? UInt64(asciiDigits: slice)) == reference(digits), "\(digits) in \(surrounded)")
                for position in 0..<length {
                    for bad: UInt8 in [0x2F, 0x3A, 0x20, 0xB0, 0x00] {
                        var broken = digits
                        broken[position] = bad
                        #expect((try? UInt64(asciiDigits: broken.span.bytes)) == nil, "\(broken)")
                    }
                }
            }
        }
        #expect(try UInt8(asciiDigits: Array("255".utf8).span.bytes) == 255)
        #expect(throws: BytesError.invalidValue) { _ = try UInt8(asciiDigits: Array("256".utf8).span.bytes) }
        #expect(try Int32(asciiDigits: Array("2147483647".utf8).span.bytes) == .max)
        #expect(throws: BytesError.invalidValue) { _ = try Int32(asciiDigits: Array("2147483648".utf8).span.bytes) }
        #expect(try UInt32(asciiDigits: Array("99999999".utf8).span.bytes) == 99_999_999)
        // The two-word path's bounds: 9 and 16 digits, a type's limit inside it, leading zeros across both words.
        #expect(try UInt32(asciiDigits: Array("4294967295".utf8).span.bytes) == .max)
        #expect(throws: BytesError.invalidValue) { _ = try UInt32(asciiDigits: Array("4294967296".utf8).span.bytes) }
        #expect(try Int(asciiDigits: Array("100000000".utf8).span.bytes) == 100_000_000)
        #expect(try Int(asciiDigits: Array("9999999999999999".utf8).span.bytes) == 9_999_999_999_999_999)
        #expect(try Int(asciiDigits: Array("0000000000000042".utf8).span.bytes) == 42)
        #expect(try Int(asciiDigits: Array("12345678900000000".utf8).span.bytes) == 12_345_678_900_000_000)
        #expect(try Int(asciiDigits: Array("00000000".utf8).span.bytes) == 0)
    }

    @Test func integersFromDigits() throws {
        #expect(try Int(asciiDigits: Array("1024".utf8).span.bytes) == 1024)
        #expect(try UInt64(asciiDigits: Array("18446744073709551615".utf8).span.bytes) == .max)
        #expect(try Int(asciiDigits: Array("0000000000000000000000042".utf8).span.bytes) == 42)
        #expect(throws: BytesError.invalidValue) { _ = try UInt64(asciiDigits: Array("18446744073709551616".utf8).span.bytes) }
        #expect(throws: BytesError.invalidValue) { _ = try UInt8(asciiDigits: Array("256".utf8).span.bytes) }
        #expect(throws: BytesError.invalidValue) { _ = try Int(asciiDigits: Array("12a".utf8).span.bytes) }
        #expect(throws: BytesError.invalidValue) { _ = try Int(asciiDigits: [UInt8]().span.bytes) }
    }

    @Test func asciiSets() {
        let delimiters = ASCIISet(members: "\"(),/:;<=>?@[\\]{} \t".utf8)
        for byte in UInt8.min...UInt8.max {
            #expect(delimiters.contains(byte) == (byte < 0x80 && "\"(),/:;<=>?@[\\]{} \t".utf8.contains(byte)), "\(byte)")
        }
        // Every one-member set: each bit of the table alone, through `contains`'s word select and shift.
        for member in UInt8(0)..<0x80 {
            let single = ASCIISet(members: [member])
            #expect((UInt8.min...UInt8.max).filter(single.contains) == [member], "\(member)")
        }
        // Every byte in every lane position: 256 bytes as 16 blocks.
        let all = (0...255).map { UInt8($0) }
        for block in 0..<16 {
            let lanes = ByteLanes(all.span.bytes.load(fromByteOffset: block * 16, as: SIMD16<UInt8>.self))
            let matches = lanes.matching(delimiters).bitmask
            let others = lanes.notMatching(delimiters).bitmask
            for lane in 0..<16 {
                let byte = UInt8(block * 16 + lane)
                #expect((matches >> lane) & 1 == (delimiters.contains(byte) ? 1 : 0), "\(byte)")
                #expect((others >> lane) & 1 == (delimiters.contains(byte) ? 0 : 1), "\(byte)")
            }
        }
        let text = Array("token-chars_only.and then".utf8)
        #expect(text.span.bytes.firstByteOffset(where: { $0.matching(delimiters) }) == 20)
        let union = delimiters | ASCIISet(members: "-".utf8)
        #expect(text.span.bytes.firstByteOffset(where: { $0.matching(union) }) == 5)
        #expect(ASCIISet(columns: delimiters.columns) == delimiters)
    }

    // MARK: Records

    @Test func lengthPrefixedRecords() throws {
        // Lengths that count themselves: 4 + "ab", 4 + "", 4 + "cde"; then 2 trailing bytes.
        let bytes: [UInt8] = [6, 0, 0, 0, 0x61, 0x62, 4, 0, 0, 0, 7, 0, 0, 0, 0x63, 0x64, 0x65, 0xEE, 0xEE]
        var reader = AlignedBytesReader(bytes.span)
        var records: [[UInt8]] = []
        try reader.forEachRecord(prefixedBy: Byte4.self, .littleEndian, includingPrefix: true) { record throws(BytesError) in
            records.append([UInt8](copying: record.readRemainingBytes()))
        }
        #expect(records == [[0x61, 0x62], [], [0x63, 0x64, 0x65]])
        #expect(reader.remainingByteCount == 2)

        // A length below its own size, and a record cut short, stop at their start.
        let small: [UInt8] = [1, 0, 0x61, 3, 0, 0x62]
        var smallReader = AlignedBytesReader(small.span)
        #expect(throws: BytesError.invalidValue) {
            try smallReader.forEachRecord(prefixedBy: Byte2.self, .littleEndian, includingPrefix: true) { _ throws(BytesError) in }
        }
        var plain = AlignedBytesReader(small.span)
        var count = 0
        #expect(throws: BytesError.insufficientData) {
            try plain.forEachRecord(prefixedBy: Byte2.self, .littleEndian) { _ throws(BytesError) in count += 1 }
        }
        let offset = plain.byteOffset
        #expect(count == 1 && offset == 3)
    }

    struct Point: BinaryParsable, FixedSizeBinary, Equatable {
        static var byteCount: Int { 4 }
        var x: UInt16, y: UInt16
        init(x: UInt16, y: UInt16) { (self.x, self.y) = (x, y) }
        init<Mode: BytesCursorMode>(parsing reader: inout GenericBytesReader<Mode>) throws(BytesError) {
            x = try reader.read(UInt16.self, as: Byte2.self, .bigEndian)
            y = try reader.read(UInt16.self, as: Byte2.self, .bigEndian)
            guard x != 0xFFFF else { throw .invalidValue }
        }
    }

    struct OrderedPoint: ByteOrderedParsable, FixedSizeBinary, Equatable {
        static var byteCount: Int { 4 }
        var x: UInt16, y: UInt16
        init<Mode: ByteOrderedCursorMode>(parsing reader: inout GenericBytesReader<Mode>) throws(BytesError) {
            x = try reader.read(UInt16.self)
            y = try reader.read(UInt16.self)
        }
    }

    @Test(arguments: [0, 3, 255, 256, 300])
    func arraysOfRecords(count: Int) throws {
        let bytes = (0..<count * 4 + 1).map { UInt8(truncatingIfNeeded: $0 % 251) }
        var reader = AlignedBytesReader(bytes.span)
        let points = try reader.readArray(of: Point.self, count: count)
        let expected = (0..<count).map { index in
            Point(x: UInt16(bytes[index * 4]) << 8 | UInt16(bytes[index * 4 + 1]), y: UInt16(bytes[index * 4 + 2]) << 8 | UInt16(bytes[index * 4 + 3]))
        }
        #expect(points == expected)
        #expect(reader.remainingByteCount == 1)

        var ordered = LittleEndianBytesReader(bytes.span)
        let orderedPoints = try ordered.readArray(of: OrderedPoint.self, count: count)
        #expect(orderedPoints.map(\.x) == expected.map(\.x.byteSwapped))

        var tooMany = AlignedBytesReader(bytes.span)
        #expect(throws: BytesError.insufficientData) { _ = try tooMany.readArray(of: Point.self, count: count + 1) }
        #expect(throws: BytesError.invalidValue) { _ = try tooMany.readArray(of: Point.self, count: .max) } // Its size overflows.
        #expect(throws: BytesError.invalidValue) { _ = try tooMany.readArray(of: Point.self, count: -1) }
    }

    @Test(arguments: [3, 300])
    func arraysOfRecordsRewindOnAThrow(count: Int) {
        var bytes = [UInt8](repeating: 1, count: count * 4)
        bytes[(count - 1) * 4] = 0xFF // The last record's x is 0xFFFF: invalid.
        bytes[(count - 1) * 4 + 1] = 0xFF
        var reader = AlignedBytesReader(bytes.span)
        #expect(throws: BytesError.invalidValue) { _ = try reader.readArray(of: Point.self, count: count) }
        let offset = reader.byteOffset
        #expect(offset == 0)
    }

    // MARK: BitBuffer

    @Test func bitBufferPaddingAndErrors() {
        var buffer = BitBuffer(BytesReader([0b0000_0101, 0xFF].span, bitOrder: .leastSignificantFirst))
        buffer.refill()
        let onBoundary = buffer.alignToByteRequiringZeros()
        let three = buffer.read(Bits<3>.self)
        let zeros = buffer.alignToByteRequiringZeros()
        let position = buffer.bitPosition
        _ = buffer.read(Bits<1>.self)
        let ones = buffer.alignToByteRequiringZeros()
        let inBounds = buffer.valueError
        _ = buffer.read(bitCount: 9)
        let overrun = buffer.valueError
        #expect(onBoundary && three == 5 && zeros && position == 8)
        #expect(!ones && inBounds == .invalidValue && overrun == .insufficientData)
    }

    // MARK: Code that replaces the cursor, then throws

    /// A record whose hand-written parse swaps the cursor for a 2-byte section of it, then throws: the reads that
    /// handed it `&reader` must put back the original cursor, not just its offsets (which would lie past the
    /// section's end).
    struct Replacing: BinaryParsable, FixedSizeBinary {
        static var byteCount: Int { 4 }
        init<Mode: BytesCursorMode>(parsing reader: inout GenericBytesReader<Mode>) throws(BytesError) {
            guard try reader.peek(Byte.self) != 0xEE else {
                reader = try reader.readSection(byteCount: 2)
                throw .invalidValue
            }
            try reader.skip(byteCount: 4)
        }
    }

    /// The same for byte-ordered cursors.
    struct OrderedReplacing: ByteOrderedParsable, FixedSizeBinary {
        static var byteCount: Int { 4 }
        init<Mode: ByteOrderedCursorMode>(parsing reader: inout GenericBytesReader<Mode>) throws(BytesError) {
            guard try reader.peek(Byte.self) != 0xEE else {
                reader = try reader.readSection(byteCount: 2)
                throw .invalidValue
            }
            try reader.skip(byteCount: 4)
        }
    }

    /// 2 bytes, then 300 records of 4 (the last one replacing the cursor), then 2 more: the start isn't 0, and
    /// the original span is longer than any section.
    static let replacingInput: [UInt8] = [0xAA, 0xBB] + [UInt8](repeating: 1, count: 299 * 4) + [0xEE, 2, 3, 4, 5, 6]

    /// After a throw, the cursor is the original: its whole span, at offset 2, and still reads to the end.
    static func expectOriginal<Mode>(_ reader: consuming GenericBytesReader<Mode>, _ sourceLocation: SourceLocation = #_sourceLocation) {
        let (offset, total) = (reader.byteOffset, reader.span.byteCount)
        let rest = reader.remainingByteCount
        #expect(offset == 2 && total == replacingInput.count && rest == replacingInput.count - 2, sourceLocation: sourceLocation)
        _ = try? reader.skip(byteCount: rest)
        let atEnd = reader.isAtEnd
        #expect(atEnd, sourceLocation: sourceLocation)
    }

    /// Arrays of records (the in-place path: 300), arrays by closure, and `ifComplete`.
    @Test func readsRestoreAReplacedCursor() throws {
        let input = Self.replacingInput
        do {
            var reader = AlignedBytesReader(input.span)
            try reader.skip(byteCount: 2)
            #expect(throws: BytesError.invalidValue) { _ = try reader.readArray(of: Replacing.self, count: 300) }
            Self.expectOriginal(reader)
        }
        do {
            var reader = LittleEndianBytesReader(input.span)
            try reader.skip(byteCount: 2)
            #expect(throws: BytesError.invalidValue) { _ = try reader.readArray(of: OrderedReplacing.self, count: 300) }
            Self.expectOriginal(reader)
        }
        do {
            var reader = AlignedBytesReader(input.span)
            try reader.skip(byteCount: 2)
            #expect(throws: BytesError.invalidValue) {
                _ = try reader.readArray(count: 300, minimumElementByteCount: 4) { r throws(BytesError) in try Replacing(parsing: &r) }
            }
            Self.expectOriginal(reader)
        }
        do {
            var reader = AlignedBytesReader(input.span)
            try reader.skip(byteCount: 2)
            #expect(throws: BytesError.invalidValue) {
                _ = try reader.ifComplete { r throws(BytesError) in
                    try r.skip(byteCount: 299 * 4)
                    r = try r.readSection(byteCount: 2)
                    throw .invalidValue
                }
            }
            Self.expectOriginal(reader)
        }
    }

    /// A record's single read restores the original cursor too.
    @Test func singleRecordReadsRestoreAReplacedCursor() throws {
        let input = Self.replacingInput
        var aligned = AlignedBytesReader(input.span)
        try aligned.skip(byteCount: 2 + 299 * 4)
        #expect(throws: BytesError.invalidValue) { _ = try aligned.read(Replacing.self) }
        let (alignedOffset, alignedTotal) = (aligned.byteOffset, aligned.span.byteCount)
        #expect(alignedOffset == 2 + 299 * 4 && alignedTotal == input.count)
        var ordered = BigEndianBytesReader(input.span)
        try ordered.skip(byteCount: 2 + 299 * 4)
        #expect(throws: BytesError.invalidValue) { _ = try ordered.read(OrderedReplacing.self) }
        let (orderedOffset, orderedTotal) = (ordered.byteOffset, ordered.span.byteCount)
        #expect(orderedOffset == 2 + 299 * 4 && orderedTotal == input.count)
    }

    /// A count whose size overflows can't be satisfied by more data: `invalidValue`.
    @Test func recordArraysWithAnOverflowingSize() {
        var reader = AlignedBytesReader([UInt8](repeating: 0, count: 8).span)
        #expect(throws: BytesError.invalidValue) { _ = try reader.readArray(of: Point.self, count: Int.max / 2) }
        #expect(throws: BytesError.insufficientData) { _ = try reader.readArray(of: Point.self, count: 3) }
    }

    // MARK: Conformers that break their promises

    /// An encoding whose `decode` claims one byte more than it saw.
    struct Overclaiming: IntegerEncoding {
        var maximumByteCount: Int { 8 }
        func decode(_ bytes: RawSpan, at offset: Int) -> (value: UInt64, byteCount: Int) { (0, bytes.byteCount - offset + 1) }
        func byteCount(of value: UInt64) -> Int? { 1 }
        func encode(_ value: UInt64, byteCount: Int, to bytes: inout MutableRawSpan, at offset: Int) {}
    }

    /// An encoding whose `byteCount(of:)` exceeds its `maximumByteCount`.
    struct Overlong: IntegerEncoding {
        var maximumByteCount: Int { 1 }
        func decode(_ bytes: RawSpan, at offset: Int) -> (value: UInt64, byteCount: Int) { (0, 1) }
        func byteCount(of value: UInt64) -> Int? { 4 }
        func encode(_ value: UInt64, byteCount: Int, to bytes: inout MutableRawSpan, at offset: Int) {}
    }

    /// A precondition's trap, `SIGTRAP`: `.failure` would also pass on an out-of-bounds read's crash.
    @Test func overclaimingDecodesTrap() async {
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let bytes: [UInt8] = [1, 2, 3, 4]
            var reader = AlignedBytesReader(bytes.span)
            _ = try? reader.read(Overclaiming())
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let bytes: [UInt8] = [1, 2, 3, 4]
            var reader = AlignedBytesReader(bytes.span)
            _ = try? reader.read(bytesPrefixedBy: Overclaiming())
        }
    }

    @Test func overlongPrefixesTrap() async {
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            var storage = [UInt8](repeating: 0, count: 4)
            var span = storage.mutableSpan
            var writer = AlignedBytesWriter(&span)
            _ = try? writer.write(sectionPrefixedBy: Overlong()) { section throws(BytesError) in try section.write(Byte(0xAA)) }
        }
    }

    // MARK: Signed fields wider than 8 bytes

    @Test func wideSignedFields() throws {
        let values: [Int128] = [0, 1, -1, 1 << 64, -(1 << 80), (1 << 95) - 1, -(1 << 95), Int128(Int64.min) - 1]
        for value in values {
            var storage = [UInt8](repeating: 0, count: 12)
            var span = storage.mutableSpan
            var writer = LittleEndianBytesWriter(&span)
            try writer.write(value, asField: Byte12.self)
            _ = consume writer
            _ = consume span
            var reader = LittleEndianBytesReader(storage.span)
            let read = try reader.read(Int128.self, asField: Byte12.self)
            #expect(read == value)
        }
        var full = [UInt8](repeating: 0, count: 16)
        full[8] = 1 // 2^64, little-endian.
        var reader = LittleEndianBytesReader(full.span)
        let big = try reader.read(Int128.self, asField: Byte16.self)
        #expect(big == 1 << 64)
        var tooWide = [UInt8](repeating: 0, count: 12)
        tooWide[11] = 0x80 // -(2^95): doesn't fit an Int64.
        var narrow = LittleEndianBytesReader(tooWide.span)
        #expect(throws: BytesError.invalidValue) { _ = try narrow.read(Int64.self, asField: Byte12.self) }
    }
}
