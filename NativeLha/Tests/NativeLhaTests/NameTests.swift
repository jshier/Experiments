import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeLha
import Testing

/// Names' encodings, separators, links, and what's cleaned of a path.
@Suite(.diskLifetimes) struct NameTests {
    /// `日本語/ソース表.txt` in code page 932: `\` ends two of its characters.
    static let folder: [UInt8] = [0x93, 0xFA, 0x96, 0x7B, 0x8C, 0xEA]
    static let file: [UInt8] = [0x83, 0x5C, 0x81, 0x5B, 0x83, 0x58, 0x95, 0x5C, 0x2E, 0x74, 0x78, 0x74]

    static func paths(_ entries: [TestEntry], encoding: LhaNameEncoding = .automatic) async throws -> [String] {
        try await withArchive(archiveBytes(entries), encoding: encoding) { (archive: LhaArchive) async throws in archive.entries.map(\.path) }
    }

    /// Japanese paths at each level, their folders where each level's writers put them.
    @Test(arguments: [0, 1, 2, 3] as [UInt8]) func japanese(_ level: UInt8) async throws {
        var entry = TestEntry(name: Self.file, [1], level: level)
        entry.system = UInt8(ascii: "w")
        if level == 0 {
            entry.name = Self.folder + [0x5C] + Self.file
            #expect(try await Self.paths([entry]) == ["日本語/ソース表.txt"])
            entry.name = Self.folder + [0xFF] + Self.file
        } else {
            entry.extended = [(2, Self.folder + [0xFF])]
        }
        #expect(try await Self.paths([entry]) == ["日本語/ソース表.txt"])
        // Two folders, split before they're decoded (0xFF would spoil them).
        if level > 0 {
            entry.extended = [(2, [0x93, 0xFA, 0xFF] + Self.folder + [0xFF])]
            #expect(try await Self.paths([entry]) == ["日/日本語/ソース表.txt"])
        }
    }

    /// One name decides nothing, the archive's together do, whatever the entries' systems; the Amiga's are never Japanese.
    @Test func wholeArchive() async throws {
        var lone = TestEntry(name: [0x95, 0x5C, 0x2E, 0x74, 0x78, 0x74]) // 表.txt
        lone.system = UInt8(ascii: "M")
        #expect(try await Self.paths([lone]) == ["ò\\.txt"], "Levels 2 and 3 keep a backslash")
        #expect(try await Self.paths([lone, TestEntry(name: Self.folder)]) == ["表.txt", "日本語"])
        lone.system = UInt8(ascii: "m")
        #expect(try await Self.paths([lone, TestEntry(name: Self.folder)]) == ["表.txt", "日本語"])
        lone.system = UInt8(ascii: "A")
        #expect(try await Self.paths([lone, TestEntry(name: Self.folder)]).first == "•\\.txt")
        // French names, valid in code page 932 one and all.
        let french: [[UInt8]] = [[0x72, 0x82, 0x66, 0x82, 0x72, 0x65, 0x6E, 0x63, 0x65], [0x67, 0x82, 0x6E, 0x82, 0x72, 0x61, 0x6C]]
        #expect(try await Self.paths(french.map { name in
            var entry = TestEntry(name: name, level: 1)
            entry.system = UInt8(ascii: "M")
            return entry
        }) == ["référence", "général"])
    }

    @Test func systems() async throws {
        func path(_ bytes: [UInt8], _ system: Character, level: UInt8 = 2, codePage: UInt32? = nil) async throws -> String? {
            var entry = TestEntry(name: bytes, level: level)
            entry.system = system.asciiValue!
            if let codePage { entry.extended = [(0x46, little(UInt64(codePage), 4))] }
            return try await Self.paths([entry]).first
        }
        #expect(try await path([0x66, 0x81, 0x72], "M") == "für")
        #expect(try await path([0x66, 0xFC, 0x72], "U") == "für")
        #expect(try await path([0x66, 0xFC, 0x72], "A") == "für")
        #expect(try await path([0x66, 0x9F, 0x72], "m")?.precomposedStringWithCanonicalMapping == "für")
        #expect(try await path(Array("für 日本".utf8), "M") == "für 日本")
        #expect(try await path([0x66, 0xFC, 0x72], "w", codePage: 1252) == "für")
        #expect(try await path([0x66, 0x81, 0x72], "w", codePage: 437) == "für")
        #expect(try await path(Self.folder, "w", codePage: 932) == "日本語")
        #expect(try await path(Array("für".utf8), "w", codePage: 65001) == "für")
        // Told by the caller, whatever the bytes also are (C3 BD is `ý` in UTF-8), but for a header that says.
        #expect(try await Self.paths([TestEntry(name: [0xC3, 0xBD])]) == ["ý"])
        #expect(try await Self.paths([TestEntry(name: [0xC3, 0xBD])], encoding: .codePage932) == ["ﾃｽ"])
        var stated = TestEntry(name: [0xC3, 0xBD])
        stated.extended = [(0x46, little(65001, 4))]
        #expect(try await Self.paths([stated], encoding: .codePage932) == ["ý"])
        #expect(try await Self.paths([TestEntry(name: [0x95, 0x5C])], encoding: .codePage932) == ["表"])
        #expect(try await Self.paths([TestEntry(name: [0x66, 0x81, 0x72])], encoding: .codePage437) == ["für"])
        #expect(try await Self.paths([TestEntry(name: [0x66, 0xFC, 0x72])], encoding: .codePage1252) == ["für"])
        #expect(try await Self.paths([TestEntry(name: [0x66, 0x9F, 0x72])], encoding: .macRoman).first?.precomposedStringWithCanonicalMapping == "für")
    }

    /// UTF-16 names and folders (UNLHA32's) win; 0xFFFF separates folders.
    @Test func wideNames() async throws {
        func wide(_ text: String) -> [UInt8] { text.utf16.flatMap { little(UInt64($0), 2) } }
        var entry = TestEntry(name: [0x3F, 0x3F], [1])
        entry.extended = [(0x44, wide("ünï日.txt")), (0x45, wide("a") + [0xFF, 0xFF] + wide("ß") + [0xFF, 0xFF]), (2, [0x3F, 0xFF])]
        #expect(try await Self.paths([entry]) == ["a/ß/ünï日.txt"])
        entry.extended = [(0x44, wide("x") + [0])] // An odd byte at the end.
        #expect(try await Self.paths([entry]) == ["x"])
    }

    @Test func cleaning() async throws {
        #expect(try await Self.paths([
            TestEntry("/abs/x"), TestEntry("a//b/./c"), TestEntry("./d"), TestEntry("dir\\e", level: 0), TestEntry("dir\\f"), TestEntry("..\\up", level: 0),
        ]) == ["abs/x", "a/b/c", "d", "dir/e", "dir\\f", "../up"])
        // The Amiga's comments follow a NUL.
        try await withArchive(archiveBytes([TestEntry(name: Array("file".utf8) + [0] + Array("note".utf8), [1])])) { (archive: LhaArchive) async throws in
            #expect(archive.entries[0].path == "file" && archive.entries[0].comment == "note")
        }
        // Files without a name, alone and in a folder; empty ones there are the Amiga's folders.
        var unnamed = TestEntry("", [1, 2])
        #expect(try await Self.paths([unnamed, unnamed]) == ["Untitled", "Untitled 2"])
        unnamed.extended = [(2, Array("d".utf8) + [0xFF])]
        #expect(try await Self.paths([unnamed]) == ["d/Untitled"])
        unnamed.contents = []
        try await withArchive(archiveBytes([unnamed])) { (archive: LhaArchive) async throws in
            #expect(archive.entries[0].path == "d" && archive.entries[0].kind == .directory)
        }
    }

    /// A link to nothing, last in an archive: listed, and not made.
    @Test func emptyTarget() async throws {
        try await withArchive(archiveBytes([TestEntry("x", [1]), .link("a", to: "")])) { (archive: LhaArchive) async throws in
            #expect(archive.entries.map(\.path) == ["x", "a"])
            #expect(archive.entries[1].kind == .symbolicLink && archive.entries[1].linkTarget == "")
        }
        try await ExtractionTests.extract(archiveBytes([TestEntry("x", [1]), .link("a", to: "")]), options: ExtractionTests.recording) { tree, summary in
            #expect(Set(tree.keys) == ["x"] && summary.failures.map(\.entry?.index) == [1])
        }
    }

    /// A link is `name|target`, cut into folder and name anywhere.
    @Test func links() async throws {
        var split = TestEntry.link("", to: "")
        split.name = Array("path".utf8)
        split.extended.append((2, Array("sub/link|/abs".utf8).map { $0 == 0x2F ? 0xFF : $0 } + [0xFF]))
        var japanese = TestEntry.link("", to: "")
        japanese.name = Self.folder + [0x7C] + Self.file
        try await withArchive(archiveBytes([.link("a", to: "../b|c"), split, japanese, .folder("a|b")])) { (archive: LhaArchive) async throws in
            #expect(archive.entries.map(\.path) == ["a", "sub/link", "日本語", "a|b"])
            #expect(archive.entries.map(\.linkTarget) == ["../b|c", "/abs/path", "ソース表.txt", nil])
            #expect(archive.entries.map(\.kind) == [.symbolicLink, .symbolicLink, .symbolicLink, .directory])
        }
    }
}
