import Bytes
import BytesTestSupport
import Testing

/// The 16-lane scans against byte-at-a-time answers, at every length that takes a different path (empty,
/// 1–3, 4–7, 8–15, whole and partial 16-byte blocks) and every position of the byte that decides it.
@Suite struct ByteScanTests {
    static let lengths = Array(0...48)

    /// Every byte value matches only itself, in every lane.
    @Test func matchingIsExactInEveryLane() {
        for target in 0...255 {
            for value in 0...255 {
                let lanes = ByteLanes(SIMD16(repeating: UInt8(value)))
                let matches = lanes.matching(UInt8(target))
                #expect(matches.any == (value == target), "\(value) matching \(target)")
            }
        }
        for value in 0...255 {
            #expect(ByteLanes(SIMD16(repeating: UInt8(value))).nonASCII.any == (value >= 0x80))
        }
    }

    @Test(arguments: lengths)
    func containsByteFindsAMatchAnywhere(count: Int) {
        let plain = [UInt8](repeating: UInt8(ascii: "a"), count: count)
        let none = plain.span.bytes.containsByte { $0.matching(0) | $0.matching(UInt8(ascii: "+")) }
        #expect(!none)
        for position in 0..<count {
            for special: UInt8 in [0, UInt8(ascii: "+"), 0x80, 0xFF] {
                var bytes = plain
                bytes[position] = special
                let expected = special == 0 || special == UInt8(ascii: "+")
                let found = bytes.span.bytes.containsByte { $0.matching(0) | $0.matching(UInt8(ascii: "+")) }
                let nonASCII = bytes.span.bytes.containsByte(where: \.nonASCII)
                #expect(found == expected, "\(special) at \(position) of \(count)")
                #expect(nonASCII == (special >= 0x80))
            }
        }
    }

    /// The backward scan against a byte-at-a-time answer: every range of spans up to 48 bytes, with the byte at no,
    /// one, and two positions (one match before the range, one inside), in every lane.
    @Test(arguments: lengths)
    func lastByteOffsetFindsTheLastMatchInRange(count: Int) {
        let plain = [UInt8](repeating: UInt8(ascii: "a"), count: count)
        func reference(_ bytes: [UInt8], _ range: Range<Int>) -> Int? { range.last { bytes[$0] == 0x2F } }
        func check(_ bytes: [UInt8], _ label: String) {
            for lowest in 0...count {
                for end in lowest...count {
                    let found = bytes.span.bytes.lastByteOffset(of: 0x2F, in: lowest..<end)
                    #expect(found == reference(bytes, lowest..<end), "\(label), \(lowest)..<\(end) of \(count)")
                }
            }
        }
        check(plain, "none")
        for position in 0..<count {
            var bytes = plain
            bytes[position] = 0x2F
            check(bytes, "at \(position)")
            if position + 5 < count {
                bytes[position + 5] = 0x2F
                check(bytes, "at \(position) and \(position + 5)")
            }
        }
    }

    /// The lane fold against the per-byte rule (`A`–`Z` lowered, everything else kept), for every byte value in every
    /// lane.
    @Test func asciiLowercasedLanesMatchTheByteRule() {
        for value in 0...255 {
            for lane in 0..<16 {
                var vector = SIMD16<UInt8>(repeating: 0x41 &+ UInt8(lane))
                vector[lane] = UInt8(value)
                let folded = ByteLanes(vector).asciiLowercased.vector
                for index in 0..<16 {
                    let byte = vector[index]
                    #expect(folded[index] == (byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte), "\(value) in lane \(lane)")
                }
            }
        }
    }

    @Test(arguments: lengths)
    func bytesEqualFindsADifferenceAnywhere(count: Int) {
        let a = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
        let same = a.span.bytes.bytesEqual(a.span.bytes)
        let longer = a.span.bytes.bytesEqual((a + [0]).span.bytes)
        #expect(same && !longer)
        for position in 0..<count {
            var b = a
            b[position] ^= 0x01
            let equal = a.span.bytes.bytesEqual(b.span.bytes)
            #expect(!equal, "difference at \(position) of \(count)")
        }
    }

    /// The one-pass ASCII path and the full validation agree: ASCII, multi-byte UTF-8, invalid UTF-8, and
    /// an excluded byte in either kind of text.
    @Test func validatingExcluding() {
        func check(_ bytes: [UInt8]) -> String? {
            guard let text = UTF8Span(validating: bytes.span.bytes, excluding: { $0.matching(UInt8(ascii: "#")) }) else {
                return nil
            }
            return String(copying: text)
        }
        #expect(check(Array("sensors/building-1/floor-2/temp-3".utf8)) == "sensors/building-1/floor-2/temp-3")
        #expect(check(Array("capteurs/bâtiment-1/étage-2/température".utf8)) == "capteurs/bâtiment-1/étage-2/température")
        #expect(check(Array("sensors/#".utf8)) == nil)
        #expect(check(Array("bâtiment/#".utf8)) == nil)
        #expect(check([0x61, 0xC3]) == nil) // A truncated sequence.
        #expect(check([0x61, 0xC0, 0xAF]) == nil) // An overlong encoding.
        #expect(check([]) == "")

        // Known ASCII when it took the one-pass path.
        let ascii = Array("unit".utf8)
        let isKnownASCII = UTF8Span(validating: ascii.span.bytes, excluding: { _ in .none })?.isKnownASCII
        #expect(isKnownASCII == true)
    }

    /// `UTF8Span(validating:)` (no excluded bytes): ASCII through `isASCII` at lengths on each of its paths,
    /// multi-byte UTF-8 and invalid UTF-8 through the standard library's validation.
    @Test func validatingWithoutExclusions() {
        // The text and whether it's known ASCII, or `nil` (results as values: `UTF8Span` can't escape).
        func check(_ bytes: [UInt8]) -> (String, Bool)? {
            guard let text = UTF8Span(validating: bytes.span.bytes) else { return nil }
            return (String(copying: text), text.isKnownASCII)
        }
        for count in [0, 1, 15, 16, 63, 64, 100, 128, 129, 200, 300] {
            let ascii = (0..<count).map { UInt8(truncatingIfNeeded: 0x20 &+ $0 % 0x5F) }
            let text = check(ascii)
            #expect(text?.0 == String(decoding: ascii, as: UTF8.self) && text?.1 == true, "\(count)")
            guard count >= 2 else { continue }
            let accented = Array(ascii.dropLast(2)) + [0xC3, 0xA9] // é at the end
            let valid = check(accented)
            #expect(valid?.0 == String(decoding: accented, as: UTF8.self) && valid?.1 == false, "\(count)")
            var invalid = ascii
            invalid[count / 2] = 0xFF
            #expect(check(invalid) == nil, "\(count)")
        }
    }

    @Test func readingExcludingConsumesNothingOnFailure() throws {
        let bytes: [UInt8] = [0x00, 0x03, 0x61, 0x23, 0x62, 0x00, 0x01, 0x61]
        var reader = BytesReader(bytes.span)
        #expect(throws: BytesError.invalidValue) {
            _ = try reader.read(utf8PrefixedBy: Byte2.self, .bigEndian, excluding: { $0.matching(UInt8(ascii: "#")) })
        }
        #expect(reader.byteOffset == 0)
        let text = try reader.read(utf8PrefixedBy: Byte2.self, .bigEndian)
        #expect(String(copying: text) == "a#b")
        #expect(try String(copying: reader.read(utf8PrefixedBy: Byte2.self, .bigEndian, excluding: { $0.matching(0) })) == "a")
    }
}

/// `countBytes` against a byte loop: every length through 300 (short spans gathered a byte at a time, whole and
/// partial 16-byte blocks, 64-byte passes and their tails), at four alignments, with bytes drawn from a few values so
/// that both tests match often and next to each other; then the 255-pass flush, where a lane that matched every byte
/// would wrap if the counters weren't summed in time.
@Suite struct ByteCountTests {
    static let alphabet: [UInt8] = [0x0A, 0x2C, 0x61, 0x00, 0x80, 0xFF, 0x2C, 0x0A]

    @Test(arguments: 0...300)
    func countsMatchAByteLoop(count: Int) {
        var random = SplitMix64(seed: UInt64(count) &* 0x9E37_79B9)
        let backing = (0..<(count + 3)).map { _ in Self.alphabet[Int(random.next() % UInt64(Self.alphabet.count))] }
        for start in 0...3 where start + count <= backing.count {
            let bytes = Array(backing[start..<(start + count)])
            let raw = bytes.span.bytes
            let (newlines, commas) = raw.countBytes({ $0.matching(0x0A) }, { $0.matching(0x2C) })
            #expect(newlines == bytes.count(where: { $0 == 0x0A }), "newlines in \(count) at \(start)")
            #expect(commas == bytes.count(where: { $0 == 0x2C }), "commas in \(count) at \(start)")
            // A zero byte matches the lanes a short span leaves unused: they must not count.
            #expect(raw.countBytes { $0.matching(0) } == bytes.count(where: { $0 == 0 }), "zeros in \(count)")
            // High-bit matches leave the low bits arbitrary.
            #expect(raw.countBytes(where: \.nonASCII) == bytes.count(where: { $0 >= 0x80 }), "non-ASCII in \(count)")
        }
    }

    /// Around one and two flushes (255 passes of 64 bytes), with every tail.
    static let flushLengths: [Int] = {
        let pass = 64 * 255
        return [pass - 1, pass, pass + 1, 2 * pass + 63, 2 * pass + 79, 3 * pass + 15]
    }()

    /// Mixed bytes across one and two flushes, with tails of every kind, counted with combined tests.
    @Test(arguments: flushLengths)
    func mixedBytesAcrossFlushes(count: Int) {
        var random = SplitMix64(seed: UInt64(count))
        let bytes = (0..<count).map { _ in Self.alphabet[Int(random.next() % UInt64(Self.alphabet.count))] }
        let raw = bytes.span.bytes
        let (newlines, commas) = raw.countBytes({ $0.matching(0x0A) }, { $0.matching(0x2C) })
        #expect(newlines == bytes.count(where: { $0 == 0x0A }))
        #expect(commas == bytes.count(where: { $0 == 0x2C }))
        #expect(raw.countBytes { $0.nonASCII & $0.matching(0xFF) } == bytes.count(where: { $0 == 0xFF }))
        #expect(raw.countBytes { $0.matching(0x0A) | $0.nonASCII } == bytes.count(where: { $0 == 0x0A || $0 >= 0x80 }))
    }

    @Test(arguments: flushLengths)
    func everyByteMatchingDoesNotWrap(count: Int) {
        let bytes = [UInt8](repeating: 0x0A, count: count)
        let (newlines, none) = bytes.span.bytes.countBytes({ $0.matching(0x0A) }, { $0.matching(0x2C) })
        #expect(newlines == count)
        #expect(none == 0)
        #expect(bytes.span.bytes.countBytes { $0.matching(0x0A) | $0.matching(0x2C) } == count)
    }
}
