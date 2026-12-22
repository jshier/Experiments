import Bytes
import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// Code pages 932 and 1252 against the tables Microsoft gave Unicode (`Tools/test-data fetch code-pages`), and the test of
/// whether names are in code page 932.
@Suite struct CodePageTests {
    /// A mapping file's codes and scalars (`0x8140<tab>0x3000`; undefined ones have no second column).
    static func table(_ name: String) throws -> [Int: UInt32] {
        let text = try String(decoding: Data(contentsOf: TestData.file(set: "code-pages", name: name)), as: UTF8.self)
        var table: [Int: UInt32] = [:]
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("0x") {
            let fields = line.split(separator: "\t")
            guard fields.count > 1, fields[1].hasPrefix("0x"), let code = Int(fields[0].dropFirst(2), radix: 16) else { continue }
            table[code] = UInt32(fields[1].dropFirst(2), radix: 16)
        }
        return table
    }

    static func japanese(_ bytes: [UInt8]) -> String? {
        var utf8: [UInt8] = [0x41]
        guard CodePage932.appendUTF8(of: bytes.span, to: &utf8) else {
            #expect(utf8 == [0x41], "A refused name leaves nothing")
            return nil
        }
        return String(decoding: utf8.dropFirst(), as: UTF8.self)
    }

    static let hasTables = (try? TestData.file(set: "code-pages", name: "CP932.TXT")) != nil

    @Test(.enabled(if: hasTables, "no code page tables: Tools/test-data fetch code-pages"))
    func everyCodeOf932MatchesMicrosofts() throws {
        let table = try Self.table("CP932.TXT")
        #expect(table.count > 7_000)
        for byte in UInt8.min...UInt8.max {
            #expect(CodePage932.scalar(byte)?.value == table[Int(byte)], "byte \(byte)")
            guard byte >= 0x80 else { continue }
            for trail in UInt8.min...UInt8.max {
                // The user-defined rows aren't in the file: `bestfit932.txt` numbers them from U+E000.
                var expected = table[Int(byte) << 8 | Int(trail)]
                if (0xF0...0xF9).contains(byte), (0x40...0xFC).contains(trail), trail != 0x7F {
                    expected = 0xE000 + UInt32(byte - 0xF0) * 188 + UInt32(trail) - (trail < 0x7F ? 0x40 : 0x41)
                }
                let found = CodePage932.scalar(lead: byte, trail: trail)?.value
                if found != expected { Issue.record("\(byte) \(trail): \(String(describing: found)), not \(String(describing: expected))") }
            }
        }
    }

    @Test(.enabled(if: hasTables, "no code page tables: Tools/test-data fetch code-pages"))
    func everyByteOf1252MatchesWindows() throws {
        var table = try Self.table("CP1252.TXT")
        #expect(table.count == 251)
        for undefined in [0x81, 0x8D, 0x8F, 0x90, 0x9D] {
            #expect(table[undefined] == nil)
            table[undefined] = UInt32(undefined)
        }
        for byte in UInt8.min...UInt8.max {
            let expected = try #require(table[Int(byte)].flatMap(Unicode.Scalar.init))
            #expect(CodePage1252.scalar(byte) == expected)
            #expect(CodePage1252.string([byte].span) == String(expected))
            var utf8: [UInt8] = [0x41]
            CodePage1252.appendUTF8(of: [byte].span, to: &utf8)
            #expect(utf8 == [0x41] + Array(String(expected).utf8))
        }
    }

    @Test func text932() {
        // `ソース表.txt`, with `\` as two trail bytes; half-width katakana; cut in a character; bytes without one.
        #expect(Self.japanese([0x83, 0x5C, 0x81, 0x5B, 0x83, 0x58, 0x95, 0x5C, 0x2E, 0x74, 0x78, 0x74]) == "ソース表.txt")
        #expect(Self.japanese([0xC3, 0xBD, 0xC4, 0x31]) == "ﾃｽﾄ1")
        #expect(Self.japanese([]) == "")
        #expect(Self.japanese([0x93, 0xFA, 0x96]) == nil)
        for bad in [[0x80], [0xA0], [0xFD], [0xFF], [0x81, 0x7F], [0x81, 0x20], [0x85, 0x40]] as [[UInt8]] {
            #expect(Self.japanese([0x61] + bad + [0x62]) == nil, "\(bad)")
        }
    }

    static func isJapanese(_ names: [[UInt8]]) -> Bool {
        var evidence = CodePage932.Evidence()
        for name in names where !name.allSatisfy({ $0 < 0x80 }) {
            evidence.add(name.span)
        }
        return evidence.isLikely
    }

    /// `text` in a code page given by its characters above ASCII; `nil` if one is missing.
    static func encode(_ text: String, _ high: [Character: UInt8]) -> [UInt8]? {
        var bytes: [UInt8] = []
        for character in text {
            guard let byte = character.asciiValue ?? high[character] else { return nil }
            bytes.append(byte)
        }
        return bytes
    }

    static let encodings: [(String, [Character: UInt8])] = [
        ("437", [
            "Ç": 0x80, "ü": 0x81, "é": 0x82, "â": 0x83, "ä": 0x84, "à": 0x85, "å": 0x86, "ç": 0x87, "ê": 0x88, "ë": 0x89, "è": 0x8A, "ï": 0x8B,
            "î": 0x8C, "Ä": 0x8E, "Å": 0x8F, "É": 0x90, "æ": 0x91, "Æ": 0x92, "ô": 0x93, "ö": 0x94, "û": 0x96, "ù": 0x97, "Ö": 0x99, "Ü": 0x9A,
            "á": 0xA0, "í": 0xA1, "ó": 0xA2, "ú": 0xA3, "ñ": 0xA4, "Ñ": 0xA5, "ß": 0xE1,
        ]),
        ("850", [
            "Ç": 0x80, "ü": 0x81, "é": 0x82, "â": 0x83, "ä": 0x84, "à": 0x85, "å": 0x86, "ç": 0x87, "ê": 0x88, "ë": 0x89, "è": 0x8A, "ï": 0x8B,
            "î": 0x8C, "Ä": 0x8E, "Å": 0x8F, "É": 0x90, "æ": 0x91, "Æ": 0x92, "ô": 0x93, "ö": 0x94, "û": 0x96, "ù": 0x97, "Ö": 0x99, "Ü": 0x9A,
            "ø": 0x9B, "Ø": 0x9D, "á": 0xA0, "í": 0xA1, "ó": 0xA2, "ú": 0xA3, "ñ": 0xA4, "Ñ": 0xA5, "ß": 0xE1, "Á": 0xB5, "Ó": 0xE0,
        ]),
        ("Latin-1", Dictionary(uniqueKeysWithValues: (UInt8(0xA1)...0xFF).map { (Character(Unicode.Scalar($0)), $0) })),
        ("Mac Roman", [
            "Ä": 0x80, "Å": 0x81, "Ç": 0x82, "É": 0x83, "Ñ": 0x84, "Ö": 0x85, "Ü": 0x86, "á": 0x87, "à": 0x88, "â": 0x89, "ä": 0x8A, "å": 0x8C,
            "ç": 0x8D, "é": 0x8E, "è": 0x8F, "ê": 0x90, "ë": 0x91, "í": 0x92, "î": 0x94, "ï": 0x95, "ñ": 0x96, "ó": 0x97, "ô": 0x99, "ö": 0x9A,
            "ú": 0x9C, "ù": 0x9D, "û": 0x9E, "ü": 0x9F, "ß": 0xA7, "Æ": 0xAE, "Ø": 0xAF, "æ": 0xBE, "ø": 0xBF, "Á": 0xE7, "Ó": 0xEE,
        ]),
    ]

    static let european = [
        "référence.txt", "général.txt", "Télévision.txt", "Préférée", "sélénium", "créées.doc", "élève", "Noël", "hôtel", "déjà vu", "çà et là",
        "für.txt", "Größe.txt", "Übergrößenträger", "Müller", "Prüfung.lzh", "Äpfel", "schön", "Lösungsschlüssel", "Gemütlichkeit",
        "año.txt", "canción", "educación", "señor", "Última", "niño pequeño", "Ñandú", "útil",
        "blåbærgrød", "Ærø", "smörgåsbord", "ålesund", "åäö.txt", "fjäril", "Räksmörgås", "Tromsø", "København", "Malmö", "hyvää yötä", "pöytä",
    ]

    @Test func europeanNamesArent932() {
        for (name, high) in Self.encodings {
            let encoded = Self.european.compactMap { word in Self.encode(word, high).map { (word, $0) } }
            #expect(encoded.count > 25, "\(name): words left out")
            for (word, bytes) in encoded {
                #expect(!Self.isJapanese([bytes]), "\(word) in \(name)")
            }
            // And an archive of names that are all valid in code page 932, whatever each alone would be.
            let valid = encoded.map(\.1).filter { Self.japanese($0) != nil }
            #expect(!Self.isJapanese(valid), "all together in \(name)")
        }
    }

    static let japaneseNames: [(String, [UInt8])] = [
        ("日本語", [0x93, 0xFA, 0x96, 0x7B, 0x8C, 0xEA]),
        ("ソース表.txt", [0x83, 0x5C, 0x81, 0x5B, 0x83, 0x58, 0x95, 0x5C, 0x2E, 0x74, 0x78, 0x74]),
        ("テスト", [0x83, 0x65, 0x83, 0x58, 0x83, 0x67]),
        ("はじめに.doc", [0x82, 0xCD, 0x82, 0xB6, 0x82, 0xDF, 0x82, 0xC9, 0x2E, 0x64, 0x6F, 0x63]),
        ("新しいフォルダ", [0x90, 0x56, 0x82, 0xB5, 0x82, 0xA2, 0x83, 0x74, 0x83, 0x48, 0x83, 0x8B, 0x83, 0x5F]),
        ("説明書", [0x90, 0xE0, 0x96, 0xBE, 0x8F, 0x91]),
        ("画像01.gif", [0x89, 0xE6, 0x91, 0x9C, 0x30, 0x31, 0x2E, 0x67, 0x69, 0x66]),
        ("予定表", [0x97, 0x5C, 0x92, 0xE8, 0x95, 0x5C]),
    ]

    @Test func japaneseNamesAre932() {
        for (name, bytes) in Self.japaneseNames {
            #expect(Self.japanese(bytes) == name)
            #expect(Self.isJapanese([bytes]), "\(name)")
        }
        // Names that prove nothing alone are carried by the archive's others.
        let alone: [[UInt8]] = [[0x95, 0x5C, 0x2E, 0x74, 0x78, 0x74], [0xC3, 0xBD, 0xC4]]
        for name in alone {
            #expect(!Self.isJapanese([name]))
        }
        #expect(Self.isJapanese(alone + Self.japaneseNames.map(\.1)))
        // One name that isn't valid settles it: the archive's names are in one encoding.
        #expect(!Self.isJapanese(Self.japaneseNames.map(\.1) + [[0x66, 0x81]]))
        #expect(!Self.isJapanese([]))
    }
}
