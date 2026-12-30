import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// Names with empty and `.` components, as `tar cf x.tar dir/.` and `find dir/. | cpio -o` write them: they're the same items
/// without them, listed and extracted, in links' targets too.
@Suite(.diskLifetimes) struct DotComponentTests {
    static let names = ["src/.", "src/./a.txt", "src//b.txt", "./src/./sub/./", "src/./sub/.//c.txt", "src/sub/.hidden", "src/./link", ".//d.txt", "e/.", "src/./."]
    static let expected = ["src", "src/a.txt", "src/b.txt", "src/sub", "src/sub/c.txt", "src/sub/.hidden", "src/link", "d.txt", "e", "src"]

    static func isFolder(_ name: String) -> Bool { name.hasSuffix("/.") || name.hasSuffix("/") }

    /// The names' archive: folders, files that hold their names, a symbolic link whose target stays as it is.
    static func bytes(_ format: Duplicates.Format) -> [UInt8] {
        var tar: [UInt8] = [], cpio = CpioBuilder()
        for name in names {
            if isFolder(name) {
                tar += TarEdgeTests.entry(name, type: "5", mode: 0o755)
                cpio.directory(name)
            } else if name.hasSuffix("link") {
                tar += TarEdgeTests.entry(name, type: "2", mode: 0o755, link: ".//sub/./c.txt")
                cpio.link(name, to: ".//sub/./c.txt")
            } else {
                tar += TarEdgeTests.entry(name, Array(name.utf8))
                cpio.file(name, Array(name.utf8))
            }
        }
        cpio.end()
        return format == .tar ? tar + TarEdgeTests.end : cpio.bytes
    }

    /// What `archive` lists, and its tree beside bsdtar's.
    static func check(_ archive: URL, lists expected: [String], in directory: TemporaryDirectory) async throws {
        let opened = try StreamArchive(path: FilePath(archive.path(percentEncoded: false)))
        defer { opened.close() }
        var listed: [String] = []
        try await opened.forEachEntry { listed.append($0.path) }
        #expect(listed == expected)
        let theirs = directory.url.appending(path: "theirs")
        try FileManager.default.createDirectory(at: theirs, withIntermediateDirectories: true)
        try ExternalTool.run(bsdtar, ["-x", "-f", archive.path, "-C", theirs.path])
        let ours = try await TarEdgeTests.extract(opened, in: directory)
        let tree = try readTree(ours, including: [.contents, .hardLinks]), reference = try readTree(theirs, including: [.contents, .hardLinks])
        #expect(tree.keys.sorted() == reference.keys.sorted())
        for (path, item) in reference { #expect(tree[path] == item, "\(path)") }
    }

    @Test(arguments: [Duplicates.Format.tar, .cpio]) func areTheItemsWithoutThem(_ format: Duplicates.Format) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try Duplicates.write(Self.bytes(format), "dots", format, in: directory.url)
        try await Self.check(archive, lists: Self.expected, in: directory)
    }

    /// Hard links by name (tar), the target spelled in another way than the file, and in pax records and long names.
    @Test func hardLinksAndLongNames() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let folder = String(repeating: "folder/./", count: 20), clean = String(repeating: "folder/", count: 20)
        var bytes = TarEdgeTests.entry("a/./f", Array("linked".utf8)) + TarEdgeTests.entry("a//g", type: "1", link: "./a/.//f")
        bytes += TarEdgeTests.entry("h", type: "1", link: "a/./g")
        bytes += TarEdgeTests.pax([("path", Array((folder + "f").utf8))]) + TarEdgeTests.entry("f", Array("deep".utf8))
        bytes += TarEdgeTests.pax([("path", Array((folder + "g").utf8)), ("linkpath", Array(("./" + folder + "f").utf8))]) + TarEdgeTests.entry("g", type: "1")
        let archive = directory.url.appending(path: "links.tar")
        try Data(bytes + TarEdgeTests.end).write(to: archive)
        try await Self.check(archive, lists: ["a/f", "a/g", "h", clean + "f", clean + "g"], in: directory)
    }

    /// The commands that write them.
    @Test func ordinaryCommands() async throws {
        let directory = try TemporaryDirectory(resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let source = directory.url.appending(path: "dir/sub")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("one".utf8).write(to: source.appending(path: "one.txt"))
        let tar = directory.url.appending(path: "dir.tar"), cpio = directory.url.appending(path: "dir.cpio")
        try ExternalTool.run(bsdtar, ["-c", "-f", tar.path, "--format", "ustar", "dir/."], in: directory.url)
        _ = try ExternalTool.run("/usr/bin/cpio", ["-o", "-H", "newc", "-O", cpio.path], in: directory.url, input: Array("dir/.\ndir/./sub\ndir/./sub/one.txt\n".utf8))
        for archive in [tar, cpio] {
            try await Self.check(archive, lists: ["dir", "dir/sub", "dir/sub/one.txt"], in: directory)
            try FileManager.default.removeItem(at: directory.url.appending(path: "theirs"))
        }
    }

    /// Two spellings of one name are one item: the policy decides.
    @Test(arguments: [Duplicates.Format.tar, .cpio]) func twoSpellingsAreDuplicates(_ format: Duplicates.Format) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = Duplicates.bytes([.file("a/b", Duplicates.first), .file("a/./b", Duplicates.second)], as: format)
        let archive = try Duplicates.write(bytes, "twice", format, in: directory.url)
        for (policy, kept) in [(DuplicatePolicy.keepFirst, Duplicates.first), (.keepLast, Duplicates.second)] {
            let out = directory.url.appending(path: "\(policy)")
            _ = try await Duplicates.extract(archive, format, into: out, policy: policy)
            #expect(try [UInt8](Data(contentsOf: out.appending(path: "a/b"))) == kept)
        }
        await #expect(throws: AEAError.self) {
            _ = try await Duplicates.extract(archive, format, into: directory.url.appending(path: "fail"), policy: .fail, stops: true)
        }
    }

    /// `..` is refused wherever it is, and so is cpio's absolute name; tar's loses its `/` as before.
    @Test func unsafeNamesStayRefused() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let names: [(Duplicates.Format, String)] = [(.tar, "a/./../../b"), (.cpio, "a/./../../b"), (.tar, "../b"), (.cpio, "/a/./b"), (.cpio, "/b")]
        for (index, (format, name)) in names.enumerated() {
            let archive = try Duplicates.write(Duplicates.bytes([.file(name, [1])], as: format), "unsafe-\(index)", format, in: directory.url)
            let out = directory.url.appending(path: "out-\(index)")
            await #expect(throws: AEAError.self, "\(name)") {
                _ = try await Duplicates.extract(archive, format, into: out, policy: .keepFirst, stops: true)
            }
        }
        let absolute = try Duplicates.write(Duplicates.bytes([.file("/a/./b", [1])], as: .tar), "absolute", .tar, in: directory.url)
        _ = try await Duplicates.extract(absolute, .tar, into: directory.url.appending(path: "absolute"), policy: .keepFirst)
        #expect(FileManager.default.fileExists(atPath: directory.url.appending(path: "absolute/a/b").path))
    }
}
