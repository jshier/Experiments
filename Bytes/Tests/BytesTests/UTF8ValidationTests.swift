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

    /// As ``standardLibrary(_:)``, from Bytes' initializers, which must agree; and `utf8ValidPrefixByteCount` against
    /// ``referenceValidPrefix(_:)``.
    static func expectAgreement(_ bytes: [UInt8], _ comment: @autoclosure () -> String = "", sourceLocation: SourceLocation = #_sourceLocation) {
        let expected = standardLibrary(bytes)
        let viewed: Bool? = if let text = UTF8Span(validating: bytes.span.bytes) { text.isKnownASCII } else { nil }
        let excludingNone: Bool? = if let text = UTF8Span(validating: bytes.span.bytes, excluding: { _ in .none }) {
            text.isKnownASCII
        } else {
            nil
        }
        #expect(viewed == expected && excludingNone == expected, "\(comment()) \(bytes)", sourceLocation: sourceLocation)
        // Recorded only on a mismatch: an `#expect` per input doubles the sweeps' time in debug.
        let prefix = bytes.span.bytes.utf8ValidPrefixByteCount
        let reference = referenceValidPrefix(bytes)
        if prefix != reference || (prefix == bytes.count) != (expected != nil) {
            Issue.record("\(comment()) prefix \(prefix) against \(reference): \(bytes)", sourceLocation: sourceLocation)
        }
    }

    /// The whole, valid characters at the start of `bytes`, a byte at a time by the Unicode Standard's table of
    /// well-formed sequences (3-7): the reference for `utf8ValidPrefixByteCount`, written apart from the standard
    /// library's validation, which it uses.
    static func referenceValidPrefix(_ bytes: [UInt8]) -> Int {
        var index = 0
        while index < bytes.count {
            let lead = bytes[index]
            // The continuation bytes the lead needs, and the range of the first (the others: 0x80...0xBF).
            let (needed, first): (Int, ClosedRange<UInt8>) = switch lead {
            case 0x00...0x7F: (0, 0x80...0xBF)
            case 0xC2...0xDF: (1, 0x80...0xBF)
            case 0xE0: (2, 0xA0...0xBF)
            case 0xE1...0xEC, 0xEE...0xEF: (2, 0x80...0xBF)
            case 0xED: (2, 0x80...0x9F)
            case 0xF0: (3, 0x90...0xBF)
            case 0xF1...0xF3: (3, 0x80...0xBF)
            case 0xF4: (3, 0x80...0x8F)
            default: (-1, 0x80...0xBF)
            }
            guard needed >= 0 else { return index }
            for offset in stride(from: 1, through: needed, by: 1) {
                guard index + offset < bytes.count, (offset == 1 ? first : 0x80...0xBF).contains(bytes[index + offset]) else { return index }
            }
            index += needed + 1
        }
        return index
    }

    /// Each kind of error after valid prefixes of many lengths (inside and across the 16- and 64-byte blocks, and long
    /// ones), with text after it: the count is where the error starts.
    @Test func validPrefixEndsAtEachKindOfError() {
        let errors: [(String, [UInt8], Int)] = [
            ("truncated two-byte", [0xC3], 0), ("truncated three-byte", [0xE6, 0x97], 0), ("truncated four-byte", [0xF0, 0x9F, 0x98], 0),
            ("overlong two-byte", [0xC0, 0xAF], 0), ("overlong three-byte", [0xE0, 0x80, 0xAF], 0),
            ("overlong four-byte", [0xF0, 0x80, 0x80, 0xAF], 0), ("surrogate", [0xED, 0xA0, 0x80], 0),
            ("past U+10FFFF", [0xF4, 0x90, 0x80, 0x80], 0), ("lead F5", [0xF5, 0x80, 0x80, 0x80], 0),
            ("stray continuation", [0x80], 0), ("stray continuation after a character", Array("é".utf8) + [0xBF], 2),
            ("FF", [0xFF], 0),
        ]
        let filler = Array("aé漢😀".utf8) // 10 bytes: prefixes end at every alignment.
        for (name, bytes, at) in errors {
            for length in [0, 1, 2, 3, 13, 15, 16, 17, 31, 32, 63, 64, 65, 127, 128, 129, 1_000, 5_003] {
                var prefix: [UInt8] = []
                while prefix.count < length {
                    prefix += filler
                }
                // Cut at a character boundary at or before `length`.
                while prefix.count > length || Self.referenceValidPrefix(prefix) != prefix.count {
                    prefix.removeLast()
                }
                for suffix in [[], Array("tail".utf8), Array(repeating: UInt8(ascii: "z"), count: 200)] {
                    let input = prefix + bytes + suffix
                    #expect(input.span.bytes.utf8ValidPrefixByteCount == prefix.count + at, "\(name) after \(prefix.count)")
                    Self.expectAgreement(input, name)
                }
            }
        }
        // Valid throughout, long and mixed: every byte.
        var long: [UInt8] = []
        while long.count < 70_000 {
            long += filler
        }
        #expect(long.span.bytes.utf8ValidPrefixByteCount == long.count)
        #expect([UInt8]().span.bytes.utf8ValidPrefixByteCount == 0)
    }

    /// The documentation's example: a name kept as far as it's valid.
    @Test func validPrefixKeepsAName() {
        let bytes = Array("café/漢".utf8) + [0xE6, 0x97] + Array("tail".utf8)
        let name = bytes.span.bytes
        let valid = name.utf8ValidPrefixByteCount
        let text = String(copying: UTF8Span(validating: name.extracting(0..<valid))!)
        #expect(text == "café/漢")
        #expect(String(validUTF8PrefixOf: name) == "café/漢")
        #expect(String(validUTF8PrefixOf: Array("whole".utf8).span.bytes) == "whole")
        #expect(String(validUTF8PrefixOf: [0xFF, 0x41].span.bytes).isEmpty)
    }

    /// Every one- and two-byte input's valid prefix, alone and after a valid character.
    @Test func validPrefixOfEveryShortInput() {
        var failures = 0
        func check(_ bytes: [UInt8]) {
            let prefix = bytes.span.bytes.utf8ValidPrefixByteCount
            if prefix != Self.referenceValidPrefix(bytes), failures < 10 {
                failures += 1
                Issue.record("\(bytes): \(prefix)")
            }
        }
        for first in 0...255 {
            check([UInt8(first)])
            for second in 0...255 {
                check([UInt8(first), UInt8(second)])
                check([0xC3, 0xA9, UInt8(first), UInt8(second)])
            }
        }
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

    /// Every three-byte input's valid prefix, after an ASCII byte.
    @Test func validPrefixOfEveryThreeByteInput() {
        var failures = 0
        for value in 0..<(1 << 24) {
            let bytes: [UInt8] = [0x61, UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
            let prefix = bytes.span.bytes.utf8ValidPrefixByteCount
            if prefix != UTF8ValidationTests.referenceValidPrefix(bytes), failures < 10 {
                failures += 1
                Issue.record("\(bytes): \(prefix)")
            }
        }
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
