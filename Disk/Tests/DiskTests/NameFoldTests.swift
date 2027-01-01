import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// Which names are one item, in every spelling Unicode has for them; and a destination's directories, made whatever of the path exists.
/// (Pairs of characters by the thousand, and every volume: `DuplicateTests`.)
@Suite(.diskLifetimes) struct NameFoldTests {
    /// Names Unicode folds in some special way: case that grows (ß, ligatures, ΐ), the longest decomposition (U+FDFA), iota subscripts and
    /// U+0345, the Kelvin sign, widths, characters that are ignored, Hangul, scripts without case, emoji, long names; each with the name it
    /// might be taken for.
    static let pairs: [(first: String, second: String)] = {
        var pairs = [
            ("Straße", "STRASSE"), ("Straße", "STRAẞE"), ("ﬃ", "ffi"), ("ﬀ.txt", "FF.TXT"), ("\u{FDFA}", "\u{FDFA}"), ("ᾀ", "ἈΙ"), ("\u{0345}x", "Ιx"), ("Ι", "\u{1FBE}"),
            ("\u{212A}elvin", "Kelvin"), ("ｆｕｌｌｗｉｄｔｈ", "fullwidth"), ("x\u{200D}y", "xy"), ("a\u{FEFF}b", "ab"), ("ς", "σ"), ("Ǆ", "ǆ"), ("ﬓ", "մն"), ("İstanbul", "istanbul"), ("ı", "i"),
            ("q\u{0323}\u{0307}", "q\u{0307}\u{0323}"), ("日本語のファイル名", "日本語のフアイル名"), ("😀🏳️‍🌈", "😀🏳‍🌈"), ("plain", "other"),
        ]
        for name in ["é", "ΐ", "한글.txt", "É.TXT", "日本語のファイル名", String(repeating: "é", count: 60)] {
            pairs.append((name, name.decomposedStringWithCanonicalMapping))
            pairs.append((name.decomposedStringWithCanonicalMapping, name.uppercased()))
        }
        return pairs
    }()

    /// Two spellings of a name are one entry where the volume says they're one file, and two where it says they're two, wherever in a path
    /// they are and however long it is: what's planned under one is found under the other, or isn't.
    @Test func theVolumeSaysWhichNamesAreOne() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let volume = directory.path("names").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: volume, withIntermediateDirectories: true)
        // (Of any spelling a volume can't hold there's nothing to ask.)
        let pairs = Self.pairs.map { (Array($0.first.utf8), Array($0.second.utf8)) }.filter { volumeNames($0.0, $0.1, in: volume).firstMade }
        #expect(pairs.count > 20)
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        // Each pair as a file's name, a folder's above it, and every folder's of a long path.
        let depths = pairs.map { pair in min(24, 800 / (max(pair.0.count, pair.1.count) + 1)) }
        func paths(_ name: [UInt8], _ number: Int) -> [[UInt8]] {
            let folder = Array("p\(number)/".utf8), deep = Array(repeating: name, count: depths[number]).joined(separator: [0x2F])
            return [folder + Array("name/".utf8) + name, folder + Array("folder/".utf8) + name + Array("/file".utf8), folder + Array("deep/".utf8) + deep]
        }
        try await Extraction.run(into: destination, source: ArraySource([[1]])) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for (number, pair) in pairs.enumerated() {
                let isOne = volumeNames(pair.0, pair.1, in: volume).same
                for (first, second) in zip(paths(pair.0, number), paths(pair.1, number)) {
                    _ = try await planner.file(EntryPath(validating: first.span.bytes), size: 1, contents: 0)
                    let found = try planner.claim(at: EntryPath(validating: second.span.bytes))
                    #expect((found?.kind == .file) == isOne, "\(String(decoding: first, as: UTF8.self)), \(String(decoding: second, as: UTF8.self))")
                }
            }
        }
    }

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

    /// The planner folds a name in one of two ways, by what Core Foundation does with its memory, and two spellings of one name may each be
    /// folded in another: both have to say the same, or an entry isn't known for a duplicate. Nothing outside shows which was taken, so they're
    /// compared here.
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
