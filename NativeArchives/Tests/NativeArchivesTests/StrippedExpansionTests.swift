import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import Testing

/// Finder-like extraction of a selection through ``ArchiveExpansion``: `options.selection` with
/// `options.disk.strippedComponents` re-roots the selected items beside the archive, one as itself, several in a folder
/// named for the archive.
@Suite(.diskLifetimes) struct StrippedExpansionTests {
    /// `Top/a/b/` holding `c/file.txt` (with an extended attribute: an AppleDouble `._file.txt` in the tar, a field in
    /// the `.aar`), `x`, `hard` (a hard link to `x`), `rel` (a symbolic link to `x`), and `y/z`, archived as `name` in
    /// `directory/work` by `tar` or `aa`; nothing else is left there.
    private static func archive(_ name: String, in directory: TemporaryDirectory) throws -> FilePath {
        let source = directory.path("source-\(name)")
        let b = source.appending(path: "Top/a/b")
        try FileManager.default.createDirectory(at: b.appending(path: "c"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b.appending(path: "y"), withIntermediateDirectories: true)
        try Data("deep\n".utf8).write(to: b.appending(path: "c/file.txt"))
        try ExtendedAttributes.set("com.example.t", to: Array("v".utf8), onItemAt: b.appending(path: "c/file.txt").path(percentEncoded: false))
        try Data("x\n".utf8).write(to: b.appending(path: "x"))
        try FileManager.default.linkItem(at: b.appending(path: "x"), to: b.appending(path: "hard"))
        try FileManager.default.createSymbolicLink(atPath: b.appending(path: "rel").path(percentEncoded: false), withDestinationPath: "x")
        try Data("z\n".utf8).write(to: b.appending(path: "y/z"))
        let work = directory.path("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let archive = work.appending(path: name)
        if name.hasSuffix(".tar") {
            try ExternalTool.run(#require(ExternalTool.systemTool("tar")), ["-cf", archive.path(percentEncoded: false), "Top"], in: source)
        } else {
            try ExternalTool.run(#require(ExternalTool.systemTool("aa")), ["archive", "-d", source.path(percentEncoded: false), "-o", archive.path(percentEncoded: false)])
        }
        try FileManager.default.removeItem(at: source)
        return FilePath(archive.path(percentEncoded: false))
    }

    /// Expands `selectors` of `archive`, stripping `strip` components: what was published, and what's beside the archive.
    private static func expand(_ archive: FilePath, _ selectors: [String], strip: Int) async throws -> (published: String, tree: [String: TreeItem]) {
        var options = ArchiveOptions()
        options.selection = EntrySelection(selectors, scope: .subtrees)
        options.disk.strippedComponents = strip
        let result = try await ArchiveExpansion.expand(archive, options: options, copiesQuarantine: false)
        let work = URL(filePath: archive.removingLastComponent().string)
        let tree = try readTree(work, including: [.contents, .attributes, .hardLinks]).filter { $0.key != archive.lastComponent?.string }
        return (result.path.lastComponent?.string ?? "", tree)
    }

    /// One deep file: published as itself beside the archive, its attribute with it.
    @Test(.systemTools("tar", "aa"), .needs(.extendedAttributes), arguments: ["Tree.tar", "Tree.aar"])
    func oneDeepFileComesOutAsItself(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let path = try Self.archive(name, in: directory)
        let (published, tree) = try await Self.expand(path, ["Top/a/b/c/file.txt"], strip: 4)
        #expect(published == "file.txt")
        #expect(Set(tree.keys) == ["file.txt"], "\(tree.keys.sorted())")
        #expect(tree["file.txt"]?.contents == Array("deep\n".utf8))
        #expect(tree["file.txt"]?.attributes?["com.example.t"] == Array("v".utf8))
    }

    /// Several items across folders: a folder named for the archive, re-rooted at their common parent; the hard link
    /// stays one file with its data, the symbolic link's relative target as stored.
    @Test(.systemTools("tar", "aa"), arguments: ["Tree.tar", "Tree.aar"])
    func severalItemsComeOutInAFolder(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let path = try Self.archive(name, in: directory)
        let (published, tree) = try await Self.expand(path, ["Top/a/b/x", "Top/a/b/hard", "Top/a/b/rel", "Top/a/b/y"], strip: 3)
        #expect(published == "Tree")
        #expect(Set(tree.keys) == ["Tree", "Tree/x", "Tree/hard", "Tree/rel", "Tree/y", "Tree/y/z"], "\(tree.keys.sorted())")
        #expect(tree["Tree/x"]?.hardLinks == ["Tree/hard", "Tree/x"])
        #expect(tree["Tree/hard"]?.contents == Array("x\n".utf8))
        #expect(tree["Tree/rel"]?.linkTarget == "x")
        #expect(tree["Tree/y/z"]?.contents == Array("z\n".utf8))
    }

    /// A selected folder: published as itself.
    @Test(.systemTools("tar", "aa"), arguments: ["Tree.tar", "Tree.aar"])
    func aSelectedFolderComesOutAsItself(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let path = try Self.archive(name, in: directory)
        let (published, tree) = try await Self.expand(path, ["Top/a/b/y"], strip: 3)
        #expect(published == "y")
        #expect(Set(tree.keys) == ["y", "y/z"], "\(tree.keys.sorted())")
    }
}
