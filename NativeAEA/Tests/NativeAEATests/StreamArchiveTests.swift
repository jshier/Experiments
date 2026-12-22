import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// tar and cpio archives, plain and compressed, made by the system's own archivers (`/usr/bin/tar`, bsdtar 3.7;
/// `/usr/bin/cpio`, bsdcpio; `ditto`) and by GNU tar when it's installed: each extracted and compared with the tree it
/// was made from, item by item.
@Suite(.diskLifetimes) struct StreamArchiveTests {
    /// How an archive is made: a tool, its arguments (the archive's path and the tree's name appended), and stdin.
    struct Maker: CustomTestStringConvertible, Sendable {
        let name: String
        let fileName: String
        let tool: String
        let arguments: [String]
        /// cpio reads the names to archive from stdin.
        var namesOnStdin = false
        /// The format holds extended attributes: macOS tar's pax (AppleDouble `._` entries, or `--mac-metadata`'s
        /// records) and `ditto`'s cpio (`._` entries after their files) do; ustar, GNU's formats, and bsdcpio don't.
        var keepsAttributes = false
        /// The tool archives a FIFO without opening it (`ditto` reads it: it would wait forever).
        var takesFIFOs = true

        var testDescription: String { name }

        static func tar(_ name: String, _ ext: String, _ arguments: [String], attributes: Bool) -> Maker {
            Maker(name: name, fileName: "tree.\(ext)", tool: bsdtar, arguments: ["-c"] + arguments + ["-f"], keepsAttributes: attributes)
        }

        static func cpio(_ format: String) -> Maker {
            Maker(name: "cpio \(format)", fileName: "tree-\(format).cpio", tool: "/usr/bin/cpio", arguments: ["-o", "-H", format, "-O"], namesOnStdin: true)
        }
    }

    static let gnuTar = "/opt/homebrew/bin/gtar"

    // (bsdcpio has no `crc` format: newc covers its layout.)
    static let makers: [Maker] = [
        .tar("ustar", "tar", ["--format", "ustar"], attributes: false),
        .tar("pax", "tar", ["--format", "pax"], attributes: true),
        .tar("pax, mac metadata", "tar", ["--format", "pax", "--mac-metadata"], attributes: true),
        .tar("gnutar", "tar", ["--format", "gnutar"], attributes: false),
        .tar("ustar gzip", "tar.gz", ["--format", "ustar", "-z"], attributes: false),
        .tar("pax bzip2", "tbz", ["--format", "pax", "-j"], attributes: true),
        .tar("pax xz", "txz", ["--format", "pax", "-J"], attributes: true),
        .cpio("odc"),
        .cpio("newc"),
        Maker(name: "ditto cpgz", fileName: "tree.cpgz", tool: "/usr/bin/ditto", arguments: ["-c", "-z"], keepsAttributes: true, takesFIFOs: false),
    ] + (FileManager.default.isExecutableFile(atPath: gnuTar) ? [
        Maker(name: "GNU tar gnu", fileName: "tree-gnu.tar", tool: gnuTar, arguments: ["-c", "--format=gnu", "-f"]),
        Maker(name: "GNU tar posix", fileName: "tree-posix.tar", tool: gnuTar, arguments: ["-c", "--format=posix", "-f"]),
    ] : [])

    /// The tree every archive holds, under `directory/source/Tree`: every kind of entry, a file of several 1 MiB
    /// blocks with a short last one, a path past ustar's 100 bytes, an extended attribute.
    static func makeTree(in directory: URL, fifo: Bool) throws -> [String] {
        let tree = directory.appending(path: "source/Tree")
        let long = "sub/" + String(repeating: "deep-directory-name/", count: 4) + String(repeating: "x", count: 40) + ".txt"
        try FileManager.default.createDirectory(at: tree.appending(path: long).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("hello\n".utf8).write(to: tree.appending(path: "hello.txt"))
        try Data().write(to: tree.appending(path: "empty.txt"))
        try Data(SampleBytes.mixed(3 * (1 << 20) + 17, seed: 9)).write(to: tree.appending(path: "big.bin"))
        try Data("deep\n".utf8).write(to: tree.appending(path: long))
        try Data("café\n".utf8).write(to: tree.appending(path: "café.txt"))
        try FileManager.default.createSymbolicLink(atPath: tree.appending(path: "link").path, withDestinationPath: "hello.txt")
        #expect(link(tree.appending(path: "hello.txt").path, tree.appending(path: "hard.txt").path) == 0)
        if fifo { #expect(mkfifo(tree.appending(path: "fifo").path, 0o644) == 0) }
        try Data("noted\n".utf8).write(to: tree.appending(path: "attr.txt"))
        // Where Disk writes attributes (a Mac): elsewhere the archives hold none and none is expected.
        if TestDisk.current.has(.extendedAttributes) {
            #expect(throws: Never.self) {
                try ExtendedAttributes.set("com.example.note", to: Array("a note".utf8), onItemAt: tree.appending(path: "attr.txt").path)
            }
        }
        // Every path, parents first, for cpio's stdin.
        return ["Tree", "Tree/hello.txt", "Tree/empty.txt", "Tree/big.bin", "Tree/café.txt", "Tree/link", "Tree/hard.txt", "Tree/attr.txt"]
            + (fifo ? ["Tree/fifo"] : [])
            + (1...6).map { "Tree/" + long.split(separator: "/").prefix($0).joined(separator: "/") }
    }

    @Test(.systemTools("ditto"), arguments: makers)
    func extractsAsTheSourceTree(_ maker: Maker) async throws {
        let directory = try TemporaryDirectory(prefix: "StreamArchiveTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let names = try Self.makeTree(in: directory.url, fifo: maker.takesFIFOs)
        let source = directory.url.appending(path: "source")
        let archive = directory.url.appending(path: maker.fileName)
        if maker.namesOnStdin {
            _ = try ExternalTool.run(maker.tool, maker.arguments + [archive.path], in: source, input: Array((names.joined(separator: "\n") + "\n").utf8))
        } else if maker.tool == "/usr/bin/ditto" {
            _ = try ExternalTool.run(maker.tool, maker.arguments + ["Tree", archive.path], in: source)
        } else {
            _ = try ExternalTool.run(maker.tool, maker.arguments + [archive.path, "Tree"], in: source)
        }

        let opened = try StreamArchive(path: FilePath(archive.path(percentEncoded: false)))
        defer { opened.close() }
        #expect(opened.kind == (maker.tool == "/usr/bin/cpio" || maker.tool == "/usr/bin/ditto" ? .cpio : .tar))
        var listed: [String] = []
        try await opened.forEachEntry { listed.append($0.path) }
        #expect(listed.contains { $0.hasSuffix("big.bin") }, "\(listed)")
        try await opened.verify()

        let out = directory.url.appending(path: "out")
        let destination = try Destination(FilePath(out.path(percentEncoded: false)))
        defer { destination.close() }
        let statistics = try await opened.extract(into: destination)
        #expect(statistics.unreleasedBuffers == 0)
        // ditto's cpgz holds the tree's contents (no `Tree` directory).
        let root = maker.tool == "/usr/bin/ditto" ? out : out.appending(path: "Tree")
        let parts: TreeParts = maker.keepsAttributes ? [.contents, .attributes, .hardLinks] : [.contents, .hardLinks]
        let expected = try readTree(source.appending(path: "Tree"), including: parts)
        let extracted = try readTree(root, including: parts)
        #expect(extracted.keys.sorted() == expected.keys.sorted(), "\(maker.name)")
        for (path, item) in expected {
            #expect(extracted[path] == item, "\(maker.name): \(path)")
        }
    }

    /// A tar cut anywhere fails (or, cut between entries, ends early) without trapping; a header whose checksum is
    /// wrong fails.
    @Test func cutAndDamagedTarsFail() async throws {
        let directory = try TemporaryDirectory(prefix: "StreamArchiveTests")
        defer { directory.remove() }
        let tree = directory.url.appending(path: "Small")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        for index in 0..<3 {
            try Data(SampleBytes.text(700 + index * 300, seed: UInt64(index))).write(to: tree.appending(path: "f\(index).txt"))
        }
        let archive = directory.url.appending(path: "small.tar")
        _ = try ExternalTool.run(bsdtar, ["-c", "--format", "ustar", "-f", archive.path, "Small"], in: directory.url)
        let bytes = try [UInt8](Data(contentsOf: archive))
        let cut = directory.url.appending(path: "cut.tar")
        for length in stride(from: 513, to: bytes.count, by: 97) {
            try Data(bytes[..<length]).write(to: cut)
            let opened = try StreamArchive(path: FilePath(cut.path(percentEncoded: false)))
            defer { opened.close() }
            // Cut inside an entry: a failure; between entries: what's there. Never a trap.
            _ = try? await opened.verify()
        }
        var damaged = bytes
        damaged[512 + 10] ^= 0x01 // The second entry's header (the first file's, after the directory's).
        try Data(damaged).write(to: cut)
        let opened = try StreamArchive(path: FilePath(cut.path(percentEncoded: false)))
        defer { opened.close() }
        await #expect(throws: AEAError.self) { _ = try await opened.verify() }
    }

    @Test func otherFilesAreRefused() throws {
        let directory = try TemporaryDirectory(prefix: "StreamArchiveTests")
        defer { directory.remove() }
        let file = directory.url.appending(path: "notes.tar")
        try Data(String(repeating: "not a tar ", count: 100).utf8).write(to: file)
        #expect(throws: AEAError.self) { _ = try StreamArchive(path: FilePath(file.path(percentEncoded: false))) }
    }
}
