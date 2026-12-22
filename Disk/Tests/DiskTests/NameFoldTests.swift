import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Testing

/// The duplicate-name fold's two paths agree (the in-place one, without an allocation per name, and the copying one it
/// replaced), and a destination's directories are made whatever of the path exists.
@Suite(.diskLifetimes) struct NameFoldTests {
    /// Names the fold treats specially: case that grows (ß, ligatures, ΐ), the longest decomposition (U+FDFA), iota
    /// subscripts and U+0345, the Kelvin sign, width forms, ignorables, Hangul, combining sequences in either form, scripts
    /// without case, emoji, names at the in-place limit and past it, and invalid UTF-8.
    static let names: [[UInt8]] = {
        let texts = [
            "Straße", "STRASSE", "ﬃ", "ﬀ.txt", "ΐ", "\u{FDFA}", "\u{FDFA}\u{FDFA}\u{FDFA}", "ᾀ", "ἈΙ", "\u{0345}x", "Ι",
            "\u{212A}elvin", "Kelvin", "ｆｕｌｌｗｉｄｔｈ", "fullwidth", "x\u{200D}y", "xy", "a\u{FEFF}b", "한글.txt",
            "e\u{0301}", "é", "日本語のファイル名", "😀🏳️‍🌈", "Ǆ", "ǆ", "ﬓ", "İstanbul", "ı",
            String(repeating: "é", count: 512), // 1,024 bytes: the limit.
            String(repeating: "\u{FDFA}", count: 341), // 1,023 bytes, 6,138 units folded.
        ]
        var names = texts.map { Array($0.utf8) }
        names.append(Array(String(repeating: "é", count: 512).utf8) + [0x61]) // 1,025 bytes: the copying path.
        names += [[0xC3], [0xFF, 0x61], [0xED, 0xA0, 0x80], [0xC0, 0xAF], [0x61, 0xE2, 0x82], [0xF4, 0x90, 0x80, 0x80]]
        return names
    }()

    @Test func inPlaceAndCopyingAgree() {
        for name in Self.names {
            let (inPlace, copying) = NameFold.hashesForTesting(name.span.bytes)
            if NameFold.foldsInPlace, name.count <= 1024 {
                #expect(inPlace == copying, "\(name.prefix(16)) (\(name.count) bytes)")
            } else {
                #expect(inPlace == nil)
            }
        }
        // Names the fold makes one are still one.
        for (a, b) in [("Straße", "STRASSE"), ("e\u{0301}", "é"), ("x\u{200D}y", "xy"), ("ｆｕｌｌｗｉｄｔｈ", "FULLWIDTH")] {
            let first = NameFold.hashesForTesting(Array(a.utf8).span.bytes), second = NameFold.hashesForTesting(Array(b.utf8).span.bytes)
            #expect(first.copying == second.copying && first.inPlace == second.inPlace, "\(a) and \(b)")
        }
    }

    /// A destination's directory made with every parent missing, with all there, with some there, and refused through a
    /// file.
    @Test func makesDestinationDirectoriesWhateverExists() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for path in ["a/b/c/d/e", "a/b/c/d/e", "a/b/x/y", "a"] {
            let destination = try Destination(directory.filePath(path))
            destination.close()
            var info = stat()
            #expect(lstat(directory.path(path).path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR, "\(path)")
        }
        _ = FileManager.default.createFile(atPath: directory.path("a/file").path, contents: Data([1]))
        #expect(throws: DiskError.self) { try Destination(directory.filePath("a/file/z")).close() }
    }
}
