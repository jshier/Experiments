import Bytes
import BytesCompression
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// XAR archives: what `xar` and bsdtar write, extracted as they extract them; damaged archives and forged TOCs.
@Suite(.diskLifetimes) struct XARArchiveTests {
    /// The archivers and their encodings: Apple's `xar` writes gzip (zlib), bzip2, and none, SHA-1 (by default), SHA-256,
    /// or SHA-512 checksums, and identical files once (`--coalesce-heap`) or as hard links (`--link-same`); bsdtar also
    /// writes LZMA (LZMA_Alone) and xz, and MD5 checksums or none (TOC and members).
    enum Writer: String, CaseIterable, CustomTestStringConvertible {
        case xarGzip = "xar gzip", xarBzip2 = "xar bzip2", xarNone = "xar none", xarSHA256 = "xar gzip sha256", xarSHA512 = "xar none sha512"
        case xarCoalesced = "xar gzip coalesce-heap", xarLinkSame = "xar gzip link-same"
        case bsdtarGzip = "bsdtar gzip", bsdtarBzip2 = "bsdtar bzip2", bsdtarLZMA = "bsdtar lzma", bsdtarXZ = "bsdtar xz", bsdtarNone = "bsdtar none"
        case bsdtarMD5 = "bsdtar gzip md5", bsdtarUnchecked = "bsdtar gzip none"

        var testDescription: String { rawValue }

        /// Archives `names` (in `source`) into `archive`.
        func archive(_ names: [String], in source: URL, to archive: URL) throws {
            let words = rawValue.split(separator: " ")
            let compression = words[1]
            if rawValue.hasPrefix("xar") {
                // An option, or the TOC's checksum and every member's in one style.
                let extra: [String] = switch words.count > 2 ? String(words[2]) : "" {
                case "": []
                case "coalesce-heap", "link-same": ["--\(words[2])"]
                default: ["--toc-cksum=\(words[2])", "--file-cksum=\(words[2])"]
                }
                // Backwards: `--coalesce-heap` writes a wrong checksum after a first file with several attributes (`a.txt`, with the
                // provenance of a tracked process), for `xar` as for any reader.
                try ExternalTool.run("/usr/bin/xar", ["-cf", archive.path, "--compression=\(compression)"] + extra + names.reversed(), in: source)
            } else {
                let checksums = words.count > 2 ? ",xar:checksum=\(words[2]),xar:toc-checksum=\(words[2])" : ""
                try ExternalTool.run(
                    "/usr/bin/bsdtar", ["-cf", archive.path, "--format", "xar", "--options", "xar:compression=\(compression)\(checksums)"] + names, in: source
                )
            }
        }

        /// Whether the archiver can't extract its own archive of a tree whose empty files and FIFOs have extended attributes
        /// (bsdtar: "lzma decompression failed"). In a process macOS tracks, `com.apple.provenance` makes every tree such a tree,
        /// and nothing can remove it.
        var failsOnAttributesOfEmptyFiles: Bool { self == .bsdtarXZ }

        /// The archiver's own extraction of `archive` into `target` (the reference: review 2026-12-12, M5).
        func extract(_ archive: URL, into target: URL) throws {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            if rawValue.hasPrefix("xar") {
                try ExternalTool.run("/usr/bin/xar", ["-xf", archive.path], in: target)
            } else {
                try ExternalTool.run("/usr/bin/bsdtar", ["-xpf", archive.path], in: target)
            }
        }
    }

    /// A tree with what XAR records: files (empty, small, larger than a piece, compressible and not), folders, a
    /// symbolic link, a hard link, a FIFO, extended attributes and a resource fork, modes, and a name the TOC escapes
    /// (`&amp;`, `&lt;`) with non-ASCII in it. From the plan's review (2026-12-12): names with a newline and a tab, `hidden` and `nodump` flags, two empty files hard linked (an original
    /// without data), and identical files (one copy in the heap with `--coalesce-heap`, hard links with `--link-same`).
    static func makeTree(at root: URL) throws -> [String] {
        let manager = FileManager.default
        try manager.createDirectory(at: root.appending(path: "dir/sub"), withIntermediateDirectories: true)
        var random = SplitMix64(seed: 0x5841_5221)
        try Data("hello, xar\n".utf8).write(to: root.appending(path: "a.txt"))
        try Data().write(to: root.appending(path: "empty"))
        try Data("escaped\n".utf8).write(to: root.appending(path: Self.escapedName))
        // 1.5 MiB: more than one piece, half text, half noise.
        var large = [UInt8](repeating: 0, count: 3 << 19)
        for index in large.indices {
            large[index] = index < large.count / 2 ? UInt8(0x61 + index % 23) : UInt8(truncatingIfNeeded: random.next())
        }
        try Data(large).write(to: root.appending(path: "dir/large.bin"))
        try Data((0..<5_000).map { _ in UInt8(truncatingIfNeeded: random.next()) }).write(to: root.appending(path: "dir/sub/noise"))
        try manager.createSymbolicLink(atPath: root.appending(path: "dir/link").path, withDestinationPath: "../a.txt")
        try manager.linkItem(at: root.appending(path: "dir/sub/noise"), to: root.appending(path: "dir/hard"))
        try ExternalTool.run("/usr/bin/mkfifo", [root.appending(path: "pipe").path])
        try ExternalTool.run("/usr/bin/xattr", ["-w", "com.example.note", "a note", root.appending(path: "a.txt").path])
        // bsdtar writes a non-ASCII name in base64, here with an attribute of its own (review 2026-12-12: an attribute's
        // name was read as the last name's encoding).
        try ExternalTool.run("/usr/bin/xattr", ["-w", "com.example.escaped", "abc", root.appending(path: escapedName).path])
        try ExternalTool.run("/usr/bin/xattr", ["-wx", "com.apple.ResourceFork", "00 01 02 03 04 05 06 07", root.appending(path: "dir/large.bin").path])
        try manager.setAttributes([.posixPermissions: 0o640], ofItemAtPath: root.appending(path: "a.txt").path)
        try manager.setAttributes([.posixPermissions: 0o750], ofItemAtPath: root.appending(path: "dir/sub").path)
        let odd = root.appending(path: "odd")
        try manager.createDirectory(at: odd, withIntermediateDirectories: true)
        for name in ["new\nline", "tab\there"] {
            try Data(name.utf8).write(to: odd.appending(path: name))
        }
        try Data().write(to: odd.appending(path: "e1"))
        try manager.linkItem(at: odd.appending(path: "e1"), to: odd.appending(path: "e2"))
        try Data("same contents\n".utf8).write(to: odd.appending(path: "same1"))
        try Data("same contents\n".utf8).write(to: odd.appending(path: "same2"))
        try Data("hidden\n".utf8).write(to: odd.appending(path: "hidden"))
        try Data("nodump\n".utf8).write(to: odd.appending(path: "nodump"))
        try ExternalTool.run("/usr/bin/chflags", ["hidden", odd.appending(path: "hidden").path])
        try ExternalTool.run("/usr/bin/chflags", ["nodump", odd.appending(path: "nodump").path])
        return ["a.txt", "empty", "dir", "pipe", escapedName, "odd"]
    }

    static let escapedName = "R&D <caf\u{E9}> \u{6F22}.txt"

    @Test(.systemTools("xattr"), arguments: Writer.allCases) func extractsAsTheToolDoes(_ writer: Writer) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = directory.path("source")
        let names = try Self.makeTree(at: source)
        let file = directory.path("tree.xar")
        try writer.archive(names, in: source, to: file)
        // Without the reference where the tool can't make one, the source below is what's compared.
        let reference = directory.path("reference")
        let hasReference = !(writer.failsOnAttributesOfEmptyFiles && SystemAttributes.isProvenanceTracked(scratchDirectory: directory.url))
        if hasReference { try writer.extract(file, into: reference) }

        let archive = try XARArchive(path: FilePath(file.path))
        defer { archive.close() }
        let ours = directory.path("ours")
        let summary = try await archive.extract(to: FilePath(ours.path))
        #expect(summary.failures.isEmpty)
        let parts: TreeParts = [.contents, .attributes, .hardLinks, .modification, .flags]
        let extracted = try readTree(ours, including: parts)
        if hasReference {
            let expected = try readTree(reference, including: parts)
            #expect(extracted == expected, "\(writer): \(Self.difference(extracted, expected))")
        }
        // `xar` archives `nodump` (bsdtar writes `<flags/>`, and neither archives `hidden`: flags are compared with the
        // tool's own extraction, above).
        if writer.rawValue.hasPrefix("xar") { #expect(extracted["odd/nodump"]?.flags == FileFlags.noDump.rawValue) }
        // And the source's contents, links, and attributes (its times aren't the archive's to second precision;
        // `--link-same` makes identical files links).
        let sourceParts: TreeParts = writer == .xarLinkSame ? [.contents, .attributes] : [.contents, .attributes, .hardLinks]
        let original = try readTree(source, including: sourceParts)
        let ourTree = try readTree(ours, including: sourceParts)
        #expect(ourTree == original, "\(writer): \(Self.difference(ourTree, original))")

        // Listing and verifying.
        let entries = archive.entries
        #expect(Set(entries.map(\.path)).isSuperset(of: ["a.txt", "empty", "dir", "dir/large.bin", "dir/link", "dir/hard", "dir/sub/noise", "pipe"]))
        #expect(entries.first { $0.path == "dir/link" }?.linkTarget == "../a.txt")
        #expect(entries.contains { $0.path.unicodeScalars.elementsEqual(Self.escapedName.decomposedStringWithCanonicalMapping.unicodeScalars) || $0.path == Self.escapedName })
        #expect(entries.first { $0.path == "dir/large.bin" }?.size == 3 << 19)
        #expect(try await archive.verify().isEmpty)
        let large = try #require(entries.first { $0.path == "dir/large.bin" })
        #expect(try archive.contents(of: large) == Array(Data(contentsOf: source.appending(path: "dir/large.bin"))))
    }

    /// A name with a control character other than tab and newline: both tools write it as is, which XML 1.0 can't hold,
    /// and then can't read their own archive ("PCDATA invalid Char value 1"). This reads it: the bytes are unambiguous
    /// (the plan's review, 2026-12-12).
    @Test(.systemTools("xar"), arguments: [Writer.xarGzip, .bsdtarGzip]) func rawControlCharacters(_ writer: Writer) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = directory.path("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: source.appending(path: "a\u{1}b"))
        let file = directory.path("control.xar")
        try writer.archive(["a\u{1}b"], in: source, to: file)
        #expect(throws: (any Error).self) { try writer.extract(file, into: directory.path("reference")) }
        let archive = try XARArchive(path: FilePath(file.path))
        defer { archive.close() }
        #expect(archive.entries.map(\.path) == ["a\u{1}b"])
        let ours = directory.path("ours")
        #expect(try await archive.extract(to: FilePath(ours.path)).failures.isEmpty)
        #expect(try readTree(ours, including: [.contents])["a\u{1}b"]?.contents == Array("x".utf8))
    }

    /// The keys that differ, for a failure's message.
    static func difference(_ lhs: [String: TreeItem], _ rhs: [String: TreeItem]) -> String {
        Set(lhs.keys).union(rhs.keys).sorted().filter { lhs[$0] != rhs[$0] }
            .map { "\($0): \(lhs[$0].map(String.init(describing:)) ?? "-") vs \(rhs[$0].map(String.init(describing:)) ?? "-")" }
            .joined(separator: "; ")
    }

    /// A changed byte in a member's data fails it (its archived checksum), and the others extract; in the TOC, the
    /// archive doesn't open; cut short, members past the end fail.
    @Test(.systemTools("xattr")) func damage() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = directory.path("source")
        let names = try Self.makeTree(at: source)
        let file = directory.path("tree.xar")
        try Writer.xarGzip.archive(names, in: source, to: file)
        let bytes = try Array(Data(contentsOf: file))
        let archive = try XARArchive(path: FilePath(file.path))
        let large = try #require(archive.entries.first { $0.path == "dir/large.bin" })
        archive.close()
        let tocEnd = 28 + Int(bytes[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
        // Most of the heap is the large file's data, so the heap's middle is in it, whatever `xar` puts after it.
        let middle = (tocEnd + bytes.count) / 2

        // The TOC's last compressed byte.
        var damaged = bytes
        damaged[tocEnd - 1] ^= 0x40
        let tocFile = directory.path("toc.xar")
        try Data(damaged).write(to: tocFile)
        #expect(throws: XARError.self) { _ = try XARArchive(path: FilePath(tocFile.path)) }

        // The large file's data.
        damaged = bytes
        damaged[middle] ^= 0x01
        let dataFile = directory.path("data.xar")
        try Data(damaged).write(to: dataFile)
        let opened = try XARArchive(path: FilePath(dataFile.path))
        defer { opened.close() }
        let failures = try await opened.verify()
        #expect(failures.count == 1)
        #expect(failures.first.map { [.checksumMismatch($0.path, .archived), .decoding(.invalidValue, $0.path)].contains($0.error) } != nil)
        var options = XARExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let summary = try await opened.extract(to: FilePath(directory.path("partial").path), options: options)
        #expect(summary.failures.count == 1)
        #expect(FileManager.default.fileExists(atPath: directory.path("partial/a.txt").path))

        // Cut inside the large file's data: members past the cut fail.
        let cutFile = directory.path("cut.xar")
        try Data(bytes[..<middle]).write(to: cutFile)
        let cut = try XARArchive(path: FilePath(cutFile.path))
        defer { cut.close() }
        #expect(try await cut.verify().contains { $0.path == large.path })
    }
}

/// Forged archives: a TOC written here, its checksum (SHA-1, at heap offset 0), and a heap.
struct XARForgeryTests {
    /// An archive of `files` (the TOC's `<file>` elements) and `heap` (after the checksum's 20 bytes: members'
    /// offsets start at 20).
    static func archive(_ files: String, heap: [UInt8] = [], algorithm: UInt32 = 1, checksumStyle: String = "sha1") throws -> [UInt8] {
        let checksum = algorithm == 0 ? "" : "<checksum style=\"\(checksumStyle)\"><offset>0</offset><size>20</size></checksum>"
        let toc = Array("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<xar><toc>\(checksum)\(files)</toc></xar>".utf8)
        var compressor = try Compressor(for: .deflate(.zlib))
        let compressed = try compressor.compressAll(toc.span.bytes)
        var bytes = Array("xar!".utf8)
        bytes.append(UInt16(28), as: Byte2.self, .bigEndian)
        bytes.append(UInt16(1), as: Byte2.self, .bigEndian)
        bytes.append(UInt64(compressed.count), as: Byte8.self, .bigEndian)
        bytes.append(UInt64(toc.count), as: Byte8.self, .bigEndian)
        bytes.append(algorithm, as: Byte4.self, .bigEndian)
        bytes += compressed
        if algorithm != 0 { bytes += SHA1.hash(compressed.span.bytes).span.bytes.withUnsafeBytes { Array($0) } }
        return bytes + heap
    }

    /// A member stored as is at `offset` (of the heap), `size` bytes.
    static func file(_ name: String, id: Int, offset: Int = 20, size: Int = 0, length: Int? = nil, encoding: String = "application/octet-stream", type: String = "file", nameAttributes: String = "", typeAttributes: String = "", inner: String = "") -> String {
        let data = size == 0 && length == nil ? "" : "<data><offset>\(offset)</offset><size>\(size)</size><length>\(length ?? size)</length><encoding style=\"\(encoding)\"/></data>"
        return "<file id=\"\(id)\"><name\(nameAttributes)>\(name)</name><type\(typeAttributes)>\(type)</type>\(data)\(inner)</file>"
    }

    static func open(_ bytes: [UInt8], in directory: TemporaryDirectory, maximumTOCSize: Int = XARArchive.defaultMaximumTOCSize) throws(XARError) -> XARArchive {
        let url = directory.path("forged-\(UInt32.random(in: 0...UInt32.max)).xar")
        do {
            try Data(bytes).write(to: url)
        } catch {
            fatalError("can't write \(url.path): \(error)")
        }
        return try XARArchive(path: FilePath(url.path), maximumTOCSize: maximumTOCSize)
    }

    @Test func names() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // A base64 name (`aGVsbG8=` is `hello`), and names that can't be made: each fails alone.
        let files = Self.file("aGVsbG8=", id: 1, offset: 20, size: 2, nameAttributes: " enctype=\"base64\"")
            + Self.file("../escape", id: 2) + Self.file("a/b", id: 3) + Self.file("..", id: 4) + Self.file("", id: 5)
            + Self.file("dir", id: 6, type: "directory", inner: Self.file("ok", id: 7) + Self.file(".", id: 8))
        let archive = try Self.open(Self.archive(files, heap: Array("hi".utf8)), in: directory)
        defer { archive.close() }
        #expect(archive.entries.map(\.path) == ["hello", "../escape", "a/b", "..", "", "dir", "dir/ok", "dir/."])
        #expect(try await archive.verify().map(\.path) == ["../escape", "a/b", "..", "", "dir/."])
        var options = XARExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let target = directory.path("out")
        let summary = try await archive.extract(to: FilePath(target.path), options: options)
        #expect(summary.failures.count == 5)
        #expect(try Data(contentsOf: target.appending(path: "hello")) == Data("hi".utf8))
        #expect(FileManager.default.fileExists(atPath: target.appending(path: "dir/ok").path))
        #expect(!FileManager.default.fileExists(atPath: directory.path("escape").path))
    }

    /// Extended attributes: an attribute's name is read in its own encoding (a plain one after a base64 file name), and
    /// its value decoded and checked as data is.
    @Test func attributes() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let attribute = "<ea id=\"0\"><name>com.example.x</name><offset>20</offset><size>2</size><length>2</length>"
            + "<encoding style=\"application/octet-stream\"/></ea>"
        let files = Self.file("aGVsbG8=", id: 1, nameAttributes: " enctype=\"base64\"", inner: attribute)
        let archive = try Self.open(Self.archive(files, heap: Array("hi".utf8)), in: directory)
        defer { archive.close() }
        let target = directory.path("out")
        let summary = try await archive.extract(to: FilePath(target.path))
        #expect(summary.failures.isEmpty)
        let tree = try readTree(target, including: [.contents, .attributes])
        #expect(tree["hello"]?.attributes?["com.example.x"] == TestDisk.current.kept(Array("hi".utf8), .extendedAttributes))
    }

    @Test func hardLinks() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // A link before its original (planned last), in a folder (its path made again); a link to no original; two
        // originals with one id (they extract, a link to them fails: review 2026-12-12); a link to a symbolic link.
        let files = Self.file("dir", id: 10, type: "directory", inner: Self.file("early", id: 3, type: "hardlink", typeAttributes: " link=\"1\""))
            + Self.file("original", id: 1, offset: 20, size: 4, type: "hardlink", typeAttributes: " link=\"original\"")
            + Self.file("dangling", id: 4, type: "hardlink", typeAttributes: " link=\"9\"")
            + Self.file("twinA", id: 5, type: "hardlink", typeAttributes: " link=\"original\"")
            + Self.file("twinB", id: 5, type: "hardlink", typeAttributes: " link=\"original\"")
            + Self.file("toTwin", id: 6, type: "hardlink", typeAttributes: " link=\"5\"")
            // An empty original: no data element (review 2026-12-12, H3).
            + Self.file("emptyOriginal", id: 7, type: "hardlink", typeAttributes: " link=\"original\"")
            + Self.file("emptyLink", id: 8, type: "hardlink", typeAttributes: " link=\"7\"")
            + Self.file("symlink", id: 11, type: "symlink", typeAttributes: " link=\"original\"", inner: "<link type=\"file\">original</link>")
            + Self.file("toSymlink", id: 12, type: "hardlink", typeAttributes: " link=\"11\"")
        let archive = try Self.open(Self.archive(files, heap: Array("data".utf8)), in: directory)
        defer { archive.close() }
        var options = XARExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let target = directory.path("out")
        let summary = try await archive.extract(to: FilePath(target.path), options: options)
        // In the TOC's order, whichever finished first.
        #expect(summary.failures.map(\.path) == ["dangling", "toTwin", "toSymlink"])
        #expect(try await archive.verify().map(\.path) == ["dangling", "toTwin", "toSymlink"])
        let tree = try readTree(target, including: [.contents, .hardLinks])
        #expect(tree["dir/early"]?.contents == Array("data".utf8))
        #expect(tree["dir/early"]?.hardLinks == ["dir/early", "original"])
        #expect(tree["twinA"] != nil && tree["twinB"] != nil)
        // A link's contents are its original's; a link that fails, fails.
        let entries = archive.entries
        #expect(try archive.contents(of: #require(entries.first { $0.path == "dir/early" })) == Array("data".utf8))
        #expect(throws: XARError.self) { _ = try archive.contents(of: #require(entries.first { $0.path == "dangling" })) }
        #expect(tree["emptyLink"]?.hardLinks == ["emptyLink", "emptyOriginal"])
    }

    /// Members beneath one that fails aren't listed, as extraction doesn't make them; and the failures'
    /// paths are held to the TOC's limit (review 2026-12-12: a 26 KB TOC listed 180 MB of paths).
    @Test func failuresAreBounded() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // A folder that fails (its name), with members beneath it that would fail too.
        let beneath = Self.file("..", id: 1, type: "directory", inner: Self.file(".", id: 2) + Self.file("a/b", id: 3) + Self.file("ok", id: 4))
        let archive = try Self.open(Self.archive(beneath + Self.file("fine", id: 5)), in: directory)
        defer { archive.close() }
        #expect(try await archive.verify().map(\.path) == [".."])
        var options = XARExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        #expect(try await archive.extract(to: FilePath(directory.path("out").path), options: options).failures.map(\.path) == [".."])

        // 2,000 failing members 100 folders deep: 1.9 MB of paths from a TOC well under 1 MiB.
        var deep = ""
        for depth in 0..<100 {
            deep += "<file id=\"\(1_000 + depth)\"><name>dddddddd</name><type>directory</type>"
        }
        deep += String(repeating: "<file><name>.</name><type>file</type></file>", count: 2_000) + String(repeating: "</file>", count: 100)
        let wide = try Self.open(Self.archive(deep), in: directory, maximumTOCSize: 1 << 20)
        defer { wide.close() }
        await #expect(throws: XARError.limitExceeded("list of failures")) { _ = try await wide.verify() }
        await #expect(throws: XARError.limitExceeded("list of failures")) {
            _ = try await wide.extract(to: FilePath(directory.path("wide").path), options: options)
        }
    }

    /// Escaped names, unbalanced XML, a link to itself, an original without an id.
    @Test func escapesAndStructure() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = Self.file("R&amp;D &#60;&#xE9;&#233;&gt;", id: 1) + Self.file("\u{FC}ber", id: 2)
            + Self.file("self", id: 3, type: "hardlink", typeAttributes: " link=\"3\"")
            + "<file><name>noID</name><type link=\"original\">hardlink</type></file>"
        let archive = try Self.open(Self.archive(files), in: directory)
        defer { archive.close() }
        #expect(archive.entries.map(\.path) == ["R&D <\u{E9}\u{E9}>", "\u{FC}ber", "self", "noID"])
        #expect(try await archive.verify().map(\.path) == ["self"])
        var options = XARExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let target = directory.path("out")
        #expect(try await archive.extract(to: FilePath(target.path), options: options).failures.map(\.path) == ["self"])
        #expect(try Set(readTree(target, including: []).keys.map { $0.precomposedStringWithCanonicalMapping }) == ["R&D <\u{E9}\u{E9}>", "\u{FC}ber", "noID"])

        // Unbalanced: an element never closed, one closed twice, closed by another's name.
        for xml in ["<file id=\"1\"><name>a</name>", Self.file("a", id: 1) + "</file>", "<file id=\"1\"><name>a</type></file>"] {
            #expect(throws: XARError.self, "\(xml)") { _ = try Self.open(Self.archive(xml), in: directory) }
        }
    }

    /// The review's probes (2026-12-12), kept: a member inside a file, links to what isn't a file, the header's
    /// checksum algorithm against the TOC's, names split by comments, children of kinds not made, members through a
    /// symbolic link, and huge claims against progress.
    @Test func reviewProbes() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = XARExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let hi = Array("hi".utf8)

        // A member inside a file: the file extracts, its "child" can't.
        let inFile = try Self.open(Self.archive(Self.file("f", id: 1, offset: 20, size: 2, inner: Self.file("c", id: 2, offset: 20, size: 2)), heap: hi), in: directory)
        defer { inFile.close() }
        let inFileTarget = directory.path("inFile")
        #expect(try await inFile.extract(to: FilePath(inFileTarget.path), options: options).failures.map(\.path) == ["f/c"])
        #expect(try readTree(inFileTarget, including: [.contents])["f"]?.contents == hi)

        // Hard links to a FIFO, a symbolic link, a folder: the originals are made, the links fail.
        let nonFiles = Self.file("pipe", id: 1, type: "fifo", typeAttributes: " link=\"original\"")
            + Self.file("toPipe", id: 2, type: "hardlink", typeAttributes: " link=\"1\"")
            + "<file id=\"3\"><name>sym</name><type link=\"original\">symlink</type><link>/etc/hosts</link></file>"
            + Self.file("toSym", id: 4, type: "hardlink", typeAttributes: " link=\"3\"")
            + Self.file("dir", id: 5, type: "directory", typeAttributes: " link=\"original\"")
            + Self.file("toDir", id: 6, type: "hardlink", typeAttributes: " link=\"5\"")
        let links = try Self.open(Self.archive(nonFiles), in: directory)
        defer { links.close() }
        let linksTarget = directory.path("links")
        let linkFailures = try await links.extract(to: FilePath(linksTarget.path), options: options).failures
        #expect(linkFailures.map(\.path) == ["toPipe", "toSym", "toDir"])
        #expect(linkFailures.allSatisfy { $0.error == .invalidArchive("hard link (its original isn't a file)") })
        #expect(try Set(readTree(linksTarget, including: []).keys) == ["pipe", "sym", "dir"])

        // The header says no checksum while the TOC has one, wrong: as bsdtar, the header's word is taken.
        var noChecksum = try Self.archive(Self.file("a", id: 1))
        noChecksum[27] = 0
        noChecksum[noChecksum.count - 1] ^= 1
        #expect(try Self.open(noChecksum, in: directory).entries.map(\.path) == ["a"])

        // Names split by comments, plain and base64 ("aGVsbG8=" is "hello").
        let split = try Self.open(Self.archive(Self.file("ab<!-- x -->cd", id: 1) + Self.file("aGVs<!-- x -->bG8=", id: 2, nameAttributes: " enctype=\"base64\"")), in: directory)
        defer { split.close() }
        #expect(split.entries.map(\.path) == ["abcd", "hello"])

        // Children of a socket, an unknown type, a member without a type: none is made, nothing fails.
        let skippedKinds = Self.file("sock", id: 1, type: "socket", inner: Self.file("a", id: 2, offset: 20, size: 2))
            + Self.file("weird", id: 3, type: "whiteout", inner: Self.file("b", id: 4, offset: 20, size: 2))
            + "<file id=\"5\"><name>untyped</name>" + Self.file("c", id: 6, offset: 20, size: 2) + "</file>"
        let skipped = try Self.open(Self.archive(skippedKinds, heap: hi), in: directory)
        defer { skipped.close() }
        let skippedTarget = directory.path("skipped")
        let skippedSummary = try await skipped.extract(to: FilePath(skippedTarget.path), options: options)
        #expect(skippedSummary.failures.isEmpty)
        #expect(skippedSummary.report.skipped == 6)
        #expect(!FileManager.default.fileExists(atPath: skippedTarget.path(percentEncoded: false) + "/sock"))
        #expect(try readTree(skippedTarget, including: []).isEmpty)

        // Members beneath a symbolic link to outside, or a folder named as a link before it: nothing lands outside.
        let outside = directory.path("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let through = "<file id=\"1\"><name>s</name><type>symlink</type><link>\(outside.path)</link>" + Self.file("x", id: 2, offset: 20, size: 2) + "</file>"
            + "<file id=\"3\"><name>t</name><type>symlink</type><link>\(outside.path)</link></file>"
            + Self.file("t", id: 4, type: "directory", inner: Self.file("y", id: 5, offset: 20, size: 2))
            + "<file id=\"6\"><name>u</name><type>symlink</type><link>\(outside.path)</link></file>"
            + Self.file("orig", id: 7, offset: 20, size: 2, type: "hardlink", typeAttributes: " link=\"original\"")
            + "<file id=\"8\"><name>u</name><type>directory</type>" + Self.file("z", id: 9, type: "hardlink", typeAttributes: " link=\"7\"") + "</file>"
        let symbolic = try Self.open(Self.archive(through, heap: hi), in: directory)
        defer { symbolic.close() }
        for existing in [ExistingItemPolicy.fail, .replace] {
            var linkOptions = options
            linkOptions.existingItems = existing
            _ = try await symbolic.extract(to: FilePath(directory.path("through-\(existing)").path), options: linkOptions)
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty, "\(existing)")
        }

        // 2^60 bytes claimed of 2 stored, five times: progress expects what 2 bytes can inflate to, not 5 × 2^60.
        let huge = (1...5).map { "<file id=\"\($0)\"><name>h\($0)</name><type>file</type><data><offset>20</offset><size>\(1 << 60)</size><length>2</length><encoding style=\"application/x-gzip\"/></data></file>" }.joined()
        let claims = try Self.open(Self.archive(huge, heap: hi), in: directory)
        defer { claims.close() }
        var claimOptions = options
        let progress = ExtractionProgress()
        claimOptions.disk.progress = progress
        #expect(try await claims.extract(to: FilePath(directory.path("claims").path), options: claimOptions).failures.count == 5)
        #expect(progress.expectedBytes <= 5 * 2 * 1_032)
    }

    /// Members' checksums wrong (archived: before decoding; extracted: after), a gigabyte claimed of a few bytes.
    @Test func checksumsAndClaims() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var compressor = try Compressor(for: .deflate(.zlib))
        let zlib = try compressor.compressAll(Array("data".utf8).span.bytes)
        let plain = String(hexadecimal: SHA1.hash(Array("data".utf8).span.bytes).span.bytes)
        let packed = String(hexadecimal: SHA1.hash(zlib.span.bytes).span.bytes)
        let wrong = String(repeating: "0", count: 40)
        func member(_ name: String, id: Int, offset: Int, length: Int, size: Int, zlib: Bool, archived: String, extracted: String) -> String {
            let style = zlib ? "application/x-gzip" : "application/octet-stream"
            return "<file id=\"\(id)\"><name>\(name)</name><type>file</type><data><offset>\(offset)</offset><length>\(length)</length>"
                + "<size>\(size)</size><encoding style=\"\(style)\"/><archived-checksum style=\"SHA1\">\(archived)</archived-checksum>"
                + "<extracted-checksum style=\"sha1\">\(extracted)</extracted-checksum></data></file>"
        }
        let zlibAt = 24
        let files = member("fine", id: 1, offset: 20, length: 4, size: 4, zlib: false, archived: plain, extracted: plain)
            + member("archived", id: 2, offset: 20, length: 4, size: 4, zlib: false, archived: wrong, extracted: plain)
            + member("extracted", id: 3, offset: zlibAt, length: zlib.count, size: 4, zlib: true, archived: packed, extracted: wrong)
            + member("hugeStored", id: 4, offset: 20, length: 4, size: 1 << 30, zlib: false, archived: plain, extracted: plain)
            + member("hugeZlib", id: 5, offset: zlibAt, length: zlib.count, size: 1 << 30, zlib: true, archived: packed, extracted: plain)
            + member("zlibFine", id: 6, offset: zlibAt, length: zlib.count, size: 4, zlib: true, archived: packed, extracted: plain)
        let archive = try Self.open(Self.archive(files, heap: Array("data".utf8) + zlib), in: directory)
        defer { archive.close() }
        let expected: [XARError] = [.checksumMismatch("archived", .archived), .checksumMismatch("extracted", .extracted), .sizeMismatch("hugeStored"), .sizeMismatch("hugeZlib")]
        #expect(try await archive.verify().map(\.error) == expected)
        var options = XARExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let target = directory.path("out")
        #expect(try await archive.extract(to: FilePath(target.path), options: options).failures.map(\.error) == expected)
        let tree = try readTree(target, including: [.contents])
        #expect(tree["fine"]?.contents == Array("data".utf8) && tree["zlibFine"]?.contents == Array("data".utf8))
    }

    /// Members checked at once, largest first: the failures in the TOC's order, as one at a time gives them, and only a
    /// folder's where what's beneath it fails too.
    @Test func parallelVerification() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let mebibyte = 1 << 20
        // (A size other than the stored bytes' is one that doesn't match.)
        func attribute(size: Int) -> String {
            "<ea id=\"0\"><name>a</name><offset>20</offset><size>\(size)</size><length>2</length><encoding style=\"application/octet-stream\"/></ea>"
        }
        func file(_ index: Int, id: Int) -> String {
            let size = mebibyte + 1_000 * (index * 7 % 10)
            return Self.file("f\(index)", id: id, size: size, length: index % 3 == 0 ? size - 1 : size)
        }
        let members = (0..<10).map { file($0, id: $0 + 1) }.joined()
        let folders = "<file id=\"20\"><name>bad</name><type>directory</type>\(attribute(size: 3))\(file(0, id: 21))\(file(1, id: 22))</file>"
            + "<file id=\"30\"><name>good</name><type>directory</type>\(attribute(size: 2))\(file(3, id: 31))\(file(4, id: 32))</file>"
        let archive = try Self.open(Self.archive(folders + members, heap: [UInt8](repeating: 7, count: 2 * mebibyte)), in: directory)
        defer { archive.close() }
        let paths = ["bad", "good/f3", "f0", "f3", "f6", "f9"]
        for workers in [1, 2, 8] {
            let failures = try await archive.verify(workers: workers)
            #expect(failures.map(\.path) == paths, "\(workers) workers")
            #expect(failures.map(\.error) == paths.map(XARError.sizeMismatch), "\(workers) workers")
            #expect(failures.map(\.index) == [0, 4, 6, 9, 12, 15], "\(workers) workers")
            await #expect(throws: XARError.cancelled) {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.cancelAll()
                    group.addTask { _ = try await archive.verify(workers: workers) }
                    try await group.waitForAll()
                }
            }
        }
    }

    /// Cancelled before it starts, verification and extraction throw `.cancelled` (never partial results that look clean).
    @Test func cancellation() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try Self.open(Self.archive(Self.file("a", id: 1) + Self.file("b", id: 2)), in: directory)
        defer { archive.close() }
        let target = FilePath(directory.path("out").path)
        let errors = await withTaskGroup(of: XARError?.self) { group in
            group.cancelAll()
            group.addTask {
                do throws(XARError) {
                    _ = try await archive.verify()
                    return nil
                } catch {
                    return error
                }
            }
            group.addTask {
                do throws(XARError) {
                    _ = try await archive.extract(to: target)
                    return nil
                } catch {
                    return error
                }
            }
            return await group.reduce(into: [XARError?]()) { $0.append($1) }
        }
        #expect(errors == [.cancelled, .cancelled])
    }

    @Test func dataAndEncodings() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = Self.file("past", id: 1, offset: 20, size: 100)
            + Self.file("short", id: 2, offset: 20, size: 5, length: 4)
            + Self.file("unknown", id: 3, offset: 20, size: 4, encoding: "application/x-zippy")
            + Self.file("fine", id: 4, offset: 20, size: 4)
        let archive = try Self.open(Self.archive(files, heap: Array("data".utf8)), in: directory)
        defer { archive.close() }
        let failures = try await archive.verify()
        #expect(failures.map(\.path) == ["past", "short", "unknown"])
        #expect(failures.map(\.error) == [.truncated("the data of 'past'"), .sizeMismatch("short"), .unsupportedEncoding("application/x-zippy", "unknown")])
    }

    @Test func tableOfContents() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // No checksum when the header says none; a style this can't compute; a missing checksum.
        #expect(try Self.open(Self.archive(Self.file("a", id: 1), algorithm: 0), in: directory).entries.count == 1)
        #expect(throws: XARError.unsupported("table of contents checksum crc32")) {
            _ = try Self.open(Self.archive(Self.file("a", id: 1), checksumStyle: "crc32"), in: directory)
        }
        var forged = try Self.archive(Self.file("a", id: 1))
        forged[forged.count - 1] ^= 1
        #expect(throws: XARError.checksumMismatch("", .tableOfContents)) { _ = try Self.open(forged, in: directory) }
        // Nested past the depth limit.
        let deep = String(repeating: "<file><name>d</name><type>directory</type>", count: 600) + String(repeating: "</file>", count: 600)
        #expect(throws: XARError.self) { _ = try Self.open(Self.archive(deep), in: directory) }
        // A TOC of empty members compresses ~1000:1: its catalog is held to the limit.
        let many = String(repeating: "<file/>", count: 200_000)
        #expect(throws: XARError.limitExceeded("table of contents")) {
            _ = try Self.open(Self.archive(many), in: directory, maximumTOCSize: 2 << 20)
        }
        // Not XAR; another version.
        #expect(throws: XARError.notAXARArchive) { _ = try Self.open(Array("PK\u{3}\u{4}".utf8) + [UInt8](repeating: 0, count: 60), in: directory) }
        var version = try Self.archive(Self.file("a", id: 1))
        version[7] = 2
        #expect(throws: XARError.unsupportedVersion(2)) { _ = try Self.open(version, in: directory) }
        // A decoded size past what deflate can expand its compressed TOC to.
        var claim = try Self.archive(Self.file("a", id: 1))
        let compressedSize = claim[8..<16].reduce(0) { $0 << 8 | Int($1) }
        let claimed = compressedSize * 1_032 + 1_025
        for index in 0..<8 {
            claim[16 + index] = UInt8(truncatingIfNeeded: claimed >> (8 * (7 - index)))
        }
        #expect(throws: XARError.invalidArchive("table of contents' sizes \(compressedSize)/\(claimed)")) { _ = try Self.open(claim, in: directory) }
    }
}

/// 20,000 files in 200 folders, written by `xar`, extracted as `xar -x` extracts them, verified, and listed.
@Suite(.bulk, .diskLifetimes) struct XARBulkTests {
    @Test func twentyThousandFiles() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = directory.path("source")
        var random = SplitMix64(seed: 0x5841_5232)
        for folder in 0..<200 {
            let folderURL = source.appending(path: "f\(folder)")
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            for file in 0..<100 {
                // Empty, text, and noise of varied sizes.
                let size = file % 10 == 0 ? 0 : Int(random.next() % 3_000)
                let bytes = file % 3 == 0 ? (0..<size).map { _ in UInt8(truncatingIfNeeded: random.next()) } : (0..<size).map { UInt8(0x61 + ($0 + file) % 26) }
                try Data(bytes).write(to: folderURL.appending(path: "file \(file) &<\u{E9}>.txt"))
            }
        }
        let file = directory.path("tree.xar")
        try XARArchiveTests.Writer.xarGzip.archive((0..<200).map { "f\($0)" }, in: source, to: file)
        let reference = directory.path("reference")
        try XARArchiveTests.Writer.xarGzip.extract(file, into: reference)

        let archive = try XARArchive(path: FilePath(file.path))
        defer { archive.close() }
        #expect(archive.entries.count == 20_200)
        #expect(try await archive.verify().isEmpty)
        let ours = directory.path("ours")
        let summary = try await archive.extract(to: FilePath(ours.path))
        #expect(summary.failures.isEmpty)
        let parts: TreeParts = [.contents, .modification]
        let expected = try readTree(reference, including: parts)
        #expect(expected.count == 20_200)
        #expect(try readTree(ours, including: parts) == expected)
    }
}
