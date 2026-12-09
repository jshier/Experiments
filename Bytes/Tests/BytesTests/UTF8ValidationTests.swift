import Bytes
import BytesTesting
import BytesTestSupport
import Testing

/// `UTF8Span(validating:)` against the standard library's validation, which it replaces for anything not ASCII.
@Suite struct UTF8ValidationTests {
    /// Whether `bytes` are valid UTF-8, and whether known ASCII: `nil` if invalid (values: `UTF8Span` can't escape).
    static func standardLibrary(_ bytes: [UInt8]) -> Bool? {
        guard let text = try? UTF8Span(validating: bytes.span) else { return nil }
        return text.isKnownASCII
    }

    /// As ``standardLibrary(_:)``, from Bytes' initializers, which must agree.
    static func expectAgreement(_ bytes: [UInt8], _ comment: @autoclosure () -> String = "", sourceLocation: SourceLocation = #_sourceLocation) {
        let expected = standardLibrary(bytes)
        let viewed: Bool? = if let text = UTF8Span(validating: bytes.span.bytes) { text.isKnownASCII } else { nil }
        let excludingNone: Bool? = if let text = UTF8Span(validating: bytes.span.bytes, excluding: { _ in .none }) {
            text.isKnownASCII
        } else {
            nil
        }
        #expect(viewed == expected && excludingNone == expected, "\(comment()) \(bytes)", sourceLocation: sourceLocation)
    }

    /// Every kind of sequence: ASCII, two-, three-, and four-byte, and the ends of each range.
    static let characters: [[UInt8]] = ["a", "\u{7F}", "\u{80}", "é", "\u{7FF}", "\u{800}", "漢", "\u{D7FF}", "\u{E000}",
                                        "\u{FFFF}", "\u{10000}", "😀", "\u{10FFFF}"].map { Array($0.utf8) }

    /// Random text of every length in `lengths`: ASCII runs up to 150 bytes (so whole 64-byte stretches are ASCII
    /// between other characters), characters, and random bytes, cut at the length (which can cut a sequence short),
    /// and in two of three inputs one to three bytes overwritten.
    static func sweep(lengths: Range<Int>, trials: Int, seed: UInt64) {
        var generator = SplitMix64(seed: seed)
        for length in lengths {
            for trial in 0..<trials {
                var input: [UInt8] = []
                input.reserveCapacity(length + 160)
                while input.count < length {
                    switch generator.next() % 8 {
                    case 0: input += (0..<(1 + generator.next() % 150)).map { _ in UInt8(0x20 + generator.next() % 0x5F) }
                    case 1: input.append(UInt8(truncatingIfNeeded: generator.next()))
                    default: input += characters[Int(generator.next() % UInt64(characters.count))]
                    }
                }
                input.removeLast(input.count - length)
                if trial % 3 != 0, length > 0 {
                    for _ in 0...(generator.next() % 3) {
                        input[Int(generator.next() % UInt64(length))] = UInt8(truncatingIfNeeded: generator.next())
                    }
                }
                expectAgreement(input, "length \(length), trial \(trial)")
            }
        }
    }

    @Test func randomTextAtEveryLength() {
        Self.sweep(lengths: 0..<300, trials: 12, seed: 1)
    }

    /// Text after ASCII prefixes of lengths around the 128-byte stretches the ASCII scan skips, with each of the
    /// bytes that start, continue, or break sequences at every position.
    @Test func everyKindOfByteAtEveryPosition() {
        let text = Array("é漢😀a\u{10FFFF}\u{800}\u{7FF}\u{E000}\u{D7FF}é漢😀".utf8)
        let values: [UInt8] = [0x00, 0x41, 0x7F, 0x80, 0x8F, 0x90, 0x9F, 0xA0, 0xBF, 0xC0, 0xC1, 0xC2, 0xDF, 0xE0, 0xED, 0xEF,
                               0xF0, 0xF4, 0xF5, 0xFF]
        for prefix in [0, 1, 2, 3, 61, 64, 127, 128, 129] {
            let base = Array(repeating: UInt8(ascii: "x"), count: prefix) + text + Array(repeating: UInt8(ascii: "y"), count: 70) + text
            for position in prefix..<base.count {
                for value in values {
                    var input = base
                    input[position] = value
                    Self.expectAgreement(input, "prefix \(prefix), \(value) at \(position)")
                }
            }
        }
    }

    /// A sequence cut short just before a stretch of ASCII, whose first block is all that's checked of it, at every
    /// alignment around a 64-byte stretch.
    @Test func unfinishedSequenceBeforeASCII() {
        for lead in [[0xC3], [0xE6, 0x97], [0xF0, 0x9F, 0x98], [0xF0, 0x9F]] as [[UInt8]] {
            for end in 40..<200 {
                let start = Array("é".utf8) + Array(repeating: UInt8(ascii: "a"), count: end - 2 - lead.count) + lead
                let input = start + Array(repeating: UInt8(ascii: "b"), count: 150)
                #expect(Self.standardLibrary(input) == nil, "\(lead) ending at \(end)")
                Self.expectAgreement(input)
                // Finished, the same text is valid.
                let finished = Array(start.dropLast(lead.count)) + Array("😀".utf8) + Array(repeating: UInt8(ascii: "b"), count: 150)
                Self.expectAgreement(finished)
            }
        }
    }

    /// Multilingual text cut at every length: the last sequence cut short at the end, or not.
    @Test func truncatedAtEveryCut() {
        let text = Array(String(repeating: "aé漢😀", count: 30).utf8)
        for length in 0...text.count {
            Self.expectAgreement(Array(text[..<length]), "\(length)")
            Self.expectAgreement(Array(text[(text.count - length)...]), "last \(length)")
        }
    }

    @Test func excludingChecksBothAfterTheFullValidation() {
        func check(_ bytes: [UInt8]) -> String? {
            guard let text = UTF8Span(validating: bytes.span.bytes, excluding: { $0.matching(0) }) else { return nil }
            return String(copying: text)
        }
        let text = Array("naïve 漢字 😀".utf8)
        #expect(check(text) == "naïve 漢字 😀")
        #expect(check(text + [0] + text) == nil)
        var invalid = text
        invalid[3] = 0xFF
        #expect(check(invalid) == nil)
    }
}

@Suite(.bulk) struct UTF8ValidationBulkTests {
    @Test func randomTextAtEveryLength() {
        UTF8ValidationTests.sweep(lengths: 0..<2_000, trials: 40, seed: 2)
    }

    /// A megabyte of text with one byte overwritten at random places.
    @Test func longTextWithOneBadByte() {
        var generator = SplitMix64(seed: 3)
        var text: [UInt8] = []
        while text.count < 1 << 20 {
            text += UTF8ValidationTests.characters[Int(generator.next() % UInt64(UTF8ValidationTests.characters.count))]
        }
        UTF8ValidationTests.expectAgreement(text)
        for _ in 0..<200 {
            var input = text
            input[Int(generator.next() % UInt64(text.count))] = UInt8(truncatingIfNeeded: generator.next())
            UTF8ValidationTests.expectAgreement(input)
        }
    }
}
