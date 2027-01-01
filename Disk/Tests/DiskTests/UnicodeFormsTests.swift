import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Testing

/// `UnicodeForms` against Foundation, which it's used instead of.
@Suite(.diskLifetimes) struct UnicodeFormsTests {
    /// Every character there is, 64 at a time with a letter before each (so that marks have something to combine with).
    static let everyCharacter: [String] = {
        let scalars = (UInt32(1)...0x10FFFF).compactMap(Unicode.Scalar.init)
        return stride(from: 0, to: scalars.count, by: 64).map { start in
            var text = String.UnicodeScalarView()
            for scalar in scalars[start..<min(start + 64, scalars.count)] {
                text.append("e")
                text.append(scalar)
            }
            return String(text)
        }
    }()

    static func check(_ text: String) {
        // By their bytes: strings are equal in any normalization.
        #expect(Array(UnicodeForms.composed(text).utf8) == Array(text.precomposedStringWithCanonicalMapping.utf8), "\(text.debugDescription)")
        #expect(Array(UnicodeForms.decomposed(text).utf8) == Array(text.decomposedStringWithCanonicalMapping.utf8), "\(text.debugDescription)")
        #expect(Array(UnicodeForms.caseFolded(text).utf8) == Array(text.folding(options: .caseInsensitive, locale: nil).utf8), "\(text.debugDescription)")
        #expect(
            UnicodeForms.fileSystemName(text).map { Array($0.utf8) } == Array(String(cString: (text as NSString).fileSystemRepresentation).utf8),
            "\(text.debugDescription)"
        )
    }

    /// One in sixteen of them, and all of the first planes' letters and marks; all there are in ``UnicodeFormsBulkTests``.
    @Test func charactersAreFoundations() {
        for (index, text) in Self.everyCharacter.enumerated() where index < 400 || index % 16 == 0 { Self.check(text) }
    }

    @Test func sequencesAreFoundations() {
        // Marks in any order, Hangul, characters HFS+ keeps, and those that fold to several.
        let parts = ["a", "E", "\u{301}", "\u{323}", "\u{308}", "é", "Å", "\u{212B}", "\u{1E9E}", "ß", "ﬁ", "한", "\u{1112}\u{1161}\u{11AB}", "\u{2126}", "\u{F900}", "\u{2F800}", "İ", "ς", "/", " "]
        var random = SplitMix64(seed: 30)
        for _ in 0..<2_000 {
            Self.check((0..<Int.random(in: 1...12, using: &random)).map { _ in parts[Int.random(in: 0..<parts.count, using: &random)] }.joined())
        }
    }

    /// A character at the front may be taken for something else than text: U+FEFF for a mark of the bytes' order.
    @Test func whatTextBeginsWithIsKept() {
        for start in ["\u{FEFF}", "\u{FEFF}\u{FEFF}", "\u{FFFE}", "\u{301}", "\u{200B}"] {
            for rest in ["", "a.txt", "é.txt"] { Self.check(start + rest) }
        }
        #expect(Array(UnicodeForms.caseless("\u{FEFF}A").utf8) == Array("\u{FEFF}a".utf8))
    }

    @Test func textThatStaysAsItIs() {
        #expect(UnicodeForms.composed("") == "")
        #expect(UnicodeForms.caseFolded("README") == "readme")
        #expect(UnicodeForms.fileSystemName("a/b") == "a/b")
        #expect(UnicodeForms.fileSystemName("a\0b") == nil)
        #expect(UnicodeForms.fileSystemName("é\0") == nil)
    }

    @Test func codePages() {
        func utf8(_ bytes: [UInt8], _ codePage: UInt32) -> [UInt8]? { UnicodeForms.utf8(bytes.span.bytes, windowsCodePage: codePage) }
        #if canImport(Darwin)
        #expect(utf8([0xCF, 0xF0, 0xE8], 1251) == Array("При".utf8))
        #expect(utf8([0xB3, 0x61], 1250) == Array("ła".utf8))
        #endif
        #expect(utf8([0x61], 4_000_000) == nil)
    }

    @Test func caselessFormsAreEqual() {
        #expect(UnicodeForms.caseless("STRASSE") == UnicodeForms.caseless("Straße"))
        #expect(Array(UnicodeForms.caseless("É").utf8) == Array(UnicodeForms.caseless("e\u{301}").utf8))
        #expect(UnicodeForms.caseless("Data1.CAB") == "data1.cab")
        #expect(UnicodeForms.caseless("a") != UnicodeForms.caseless("á"))
    }
}

@Suite(.bulk) struct UnicodeFormsBulkTests {
    @Test func everyCharacterIsFoundations() {
        for text in UnicodeFormsTests.everyCharacter { UnicodeFormsTests.check(text) }
    }
}
