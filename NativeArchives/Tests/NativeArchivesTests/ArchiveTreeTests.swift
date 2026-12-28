import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeArchives
import Testing

/// The inspector's tree: what extraction writes, node by node, built at once or in batches, and selections from nodes.
@Suite(.diskLifetimes) struct ArchiveTreeTests {
    typealias Member = ArchiveMember

    static let nfc = Array("caf\u{E9}".utf8), nfd = Array("cafe\u{301}".utf8)

    /// Every case extraction treats specially, in an order that tests them (an AppleDouble file before its file, as
    /// macOS's tar writes, and one after, as `ditto` writes a ZIP's).
    static let members: [Member] = [
        .folder("a"),
        .file("a/._f", "xattrs"),
        .file("a/f", "hello"),
        .file("a/f", "again!"),
        .file("a/f/x", "shadowed"),
        .link("l", "a"),
        .file("l/y", "shadowed"),
        .hardLink("h", "a/f"),
        .file("b/c/d", "123"),
        .file("__MACOSX/a/._f", "xattrs"),
        .file("x/../z", "dots"),
        .bytes(name: nfc + Array("/n".utf8), contents: Array("1".utf8)),
        .bytes(name: nfd + Array("/m".utf8), contents: Array("22".utf8)),
        .file("._orphan", "o"),
    ]

    /// The catalog of a tar of `members` (the archive closed).
    static func catalog(_ members: [Member]) async throws -> ArchiveCatalog {
        let directory = try TemporaryDirectory(prefix: "ArchiveTree")
        defer { directory.remove() }
        let path = directory.url.appending(path: "a.tar")
        try Data(TarBuilder.tar(members)).write(to: path)
        let archive = try Archive.open(FilePath(path.path(percentEncoded: false)))
        defer { archive.close() }
        return try await archive.catalog()
    }

    /// The tree as text: each shown node (indented by depth) with its kind and totals, then the counts aside.
    static func dump(_ tree: ArchiveTree) -> [String] {
        var lines: [String] = []
        var stack: [(ArchiveTree.Node, Int)] = tree.children(of: ArchiveTree.root).reversed().map { ($0, 0) }
        while let (node, depth) = stack.popLast() {
            let kind = tree.kind(of: node).map { "\($0)" } ?? "implied"
            lines.append(
                "\(String(repeating: "  ", count: depth))\(tree.name(of: node)) \(kind) entry=\(tree.entry(of: node) ?? -1) size=\(tree.size(of: node)) "
                    + "total=\(tree.totalSize(of: node)) stored=\(tree.totalStoredSize(of: node) ?? -1) count=\(tree.totalCount(of: node)) "
                    + "unknown=\(tree.unknownSizeCount(of: node)) children=\(tree.childCount(of: node)) path=\(tree.path(of: node))"
            )
            stack.append(contentsOf: tree.children(of: node).reversed().map { ($0, depth + 1) })
        }
        let root = ArchiveTree.root
        lines.append(
            "root total=\(tree.totalSize(of: root)) count=\(tree.totalCount(of: root)) duplicates=\(tree.duplicateCount) "
                + "shadowed=\(tree.shadowedCount) attachments=\(tree.attachmentCount) entries=\(tree.entryCount)"
        )
        return lines
    }

    /// `catalog`'s tree appended `size` rows at a time.
    static func tree(_ catalog: ArchiveCatalog, batchesOf size: Int) -> ArchiveTree {
        var tree = ArchiveTree()
        for start in stride(from: 0, to: catalog.count, by: size) {
            tree.append(CatalogBatch(catalog, range: start..<min(start + size, catalog.count)))
        }
        return tree
    }

    @Test func nodesFollowExtraction() async throws {
        let catalog = try await Self.catalog(Self.members)
        let tree = ArchiveTree(catalog)
        let names = tree.children(of: ArchiveTree.root).map { tree.name(of: $0).description }
        #expect(names == ["a", "l", "h", "b", "x", "caf\u{E9}", "._orphan"], "\(Self.dump(tree))")
        // A run from a middle child: it and the siblings after it.
        let run = try tree.siblings(from: #require(tree.node(at: ArchivePath("b")))).map { tree.name(of: $0).description }
        #expect(run == ["b", "x", "caf\u{E9}", "._orphan"])
        let a = try #require(tree.node(at: ArchivePath("a")))
        let f = try #require(tree.node(at: ArchivePath("a/f")))
        #expect(tree.kind(of: f) == .file && tree.size(of: f) == 5 && tree.entry(of: f) == 2)
        #expect(tree.children(of: a).map { $0 } == [f] && tree.totalCount(of: a) == 2 && tree.totalSize(of: a) == 5)
        // Merged into `a/f`: no node, nor for the `__MACOSX` folders that only held one.
        #expect(tree.node(at: ArchivePath("a/._f")) == nil && tree.node(at: ArchivePath("__MACOSX")) == nil)
        // Links have no bytes; the hard link's are its data entry's.
        let l = try #require(tree.node(at: ArchivePath("l"))), h = try #require(tree.node(at: ArchivePath("h")))
        #expect(tree.kind(of: l) == .symbolicLink && tree.size(of: l) == 0 && tree.kind(of: h) == .hardLink && tree.size(of: h) == 0)
        // Implied folders: no entry, the totals of what's under them.
        let b = try #require(tree.node(at: ArchivePath("b")))
        #expect(tree.entry(of: b) == nil && tree.isFolder(b) && tree.totalCount(of: b) == 1 && tree.totalSize(of: b) == 3)
        // `..` is a component like any other, as claims take it; the name stays as stored.
        let z = try #require(tree.node(at: ArchivePath("x/../z")))
        #expect(tree.name(of: z).description == "z" && tree.path(of: z).description == "x/../z")
        // One folder for both normalization forms, each child named as stored.
        let cafe = try #require(tree.node(at: ArchivePath(bytes: Self.nfc)))
        #expect(tree.node(at: ArchivePath(bytes: Self.nfd)) == cafe && tree.childCount(of: cafe) == 2 && tree.totalSize(of: cafe) == 3)
        let stored = tree.children(of: cafe).map { Array(tree.path(of: $0).description.utf8) }
        #expect(stored == [Self.nfc + Array("/n".utf8), Self.nfd + Array("/m".utf8)])
        // An AppleDouble file whose entry never comes is a file.
        #expect(tree.node(at: ArchivePath("._orphan")).map { tree.size(of: $0) } == 1)
        #expect(tree.duplicateCount == 1 && tree.shadowedCount == 2 && tree.attachmentCount == 2)
        // a, a/f, l, h, b/c/d, x/../z, café/n, café/m, ._orphan.
        #expect(tree.totalCount(of: ArchiveTree.root) == 9 && tree.totalSize(of: ArchiveTree.root) == 5 + 3 + 4 + 1 + 2 + 1)
        #expect(tree.parent(of: f) == a && tree.parent(of: a) == ArchiveTree.root && tree.parent(of: ArchiveTree.root) == nil)
    }

    /// Batches of any size give the tree the whole catalog gives.
    @Test(arguments: [1, 2, 3, 5, 1024])
    func appendingInBatchesEqualsBuildingAtOnce(size: Int) async throws {
        let catalog = try await Self.catalog(Self.members)
        #expect(Self.dump(Self.tree(catalog, batchesOf: size)) == Self.dump(ArchiveTree(catalog)))
    }

    /// An AppleDouble file before its entry is shown until the entry comes, then merged; the folders only it implied go
    /// with it.
    @Test func earlyAppleDoubleFilesMergeWhenTheirEntryComes() async throws {
        let members: [Member] = [.file("__MACOSX/p/._q", "ad"), .file("s/._t", "ad"), .file("p/q", "q"), .file("s/t", "t")]
        let catalog = try await Self.catalog(members)
        for size in [1, 2, 4] {
            let tree = Self.tree(catalog, batchesOf: size)
            #expect(Self.dump(tree) == Self.dump(ArchiveTree(catalog)))
            #expect(tree.children(of: ArchiveTree.root).map { tree.name(of: $0).description } == ["s", "p"], "\(Self.dump(tree))")
            #expect(tree.attachmentCount == 2 && tree.totalCount(of: ArchiveTree.root) == 2 && tree.totalSize(of: ArchiveTree.root) == 2)
        }
        // Halfway, the early ones are shown.
        var half = ArchiveTree()
        half.append(CatalogBatch(catalog, range: 0..<2))
        let early = try #require(half.node(at: ArchivePath("__MACOSX/p/._q")))
        #expect(half.isShown(early) && half.totalCount(of: ArchiveTree.root) == 2)
        half.append(CatalogBatch(catalog, range: 2..<4))
        #expect(!half.isShown(early) && half.isShown(ArchiveTree.root))
    }

    // MARK: Selections

    /// The entries extraction takes for `nodes` (by their paths), their names sorted.
    static func extracted(_ paths: [[UInt8]], in catalog: ArchiveCatalog, tree: ArchiveTree) throws -> (selected: [String], sources: [String])? {
        let nodes = try paths.map { try #require(tree.node(at: ArchivePath(bytes: $0)), "\(String(decoding: $0, as: UTF8.self))") }
        guard let selection = tree.selection(for: nodes) else { return nil }
        let choice = catalog.extractionChoice(selection)
        #expect(choice.unmatched.isEmpty)
        return (choice.selected.map { catalog[$0].path.description }.sorted(), choice.sources.map { catalog[$0].path.description }.sorted())
    }

    @Test func selectionsTakeExactlyTheEntriesUnderTheNodes() async throws {
        let catalog = try await Self.catalog(Self.members)
        let tree = ArchiveTree(catalog)
        func check(_ paths: [String], _ selected: [String], sources: [String] = [], sourceLocation: SourceLocation = #_sourceLocation) throws {
            let got = try Self.extracted(paths.map { Array($0.utf8) }, in: catalog, tree: tree)
            #expect(got?.selected == selected.sorted(), sourceLocation: sourceLocation)
            #expect(got?.sources == sources, sourceLocation: sourceLocation)
        }
        // The folder and its file with both AppleDouble files, not the duplicate or the shadowed entry.
        try check(["a"], ["a", "a/f", "a/._f", "__MACOSX/a/._f"])
        try check(["a/f"], ["a/f", "a/._f", "__MACOSX/a/._f"])
        // The hard link brings its data.
        try check(["h"], ["h"], sources: ["a/f"])
        try check(["l"], ["l"])
        try check(["x"], ["x/../z"])
        try check(["b/c", "x/.."], ["b/c/d", "x/../z"])
        // Both normalization forms, each as stored, from either form of the folder.
        let expected = ["caf\u{E9}/n", "cafe\u{301}/m"]
        #expect(try Self.extracted([Self.nfd], in: catalog, tree: tree)?.selected == expected.sorted())
        // A node under another chosen one adds nothing.
        try check(["a", "a/f"], ["a", "a/f", "a/._f", "__MACOSX/a/._f"])
        // Everything: no selection.
        #expect(tree.selection(for: [ArchiveTree.root]) == nil)
        #expect(tree.selection(for: tree.children(of: ArchiveTree.root)) == nil)
    }

    /// A folder named like an AppleDouble file is its own node, and choosing the file it names doesn't bring it.
    @Test func foldersNamedLikeAppleDoubleFilesStandAlone() async throws {
        let catalog = try await Self.catalog([.file("b", "b"), .folder("._b"), .file("._b/inside", "i")])
        let tree = ArchiveTree(catalog)
        let folder = try #require(tree.node(at: ArchivePath("._b")))
        #expect(tree.isFolder(folder) && tree.totalCount(of: folder) == 2)
        let got = try Self.extracted([Array("b".utf8)], in: catalog, tree: tree)
        #expect(got?.selected == ["b"])
    }

    /// Extracting with a node's selection writes what's under it, through a stream walk.
    @Test func extractingASelectionWritesTheNodes() async throws {
        let directory = try TemporaryDirectory(prefix: "ArchiveTree")
        defer { directory.remove() }
        let path = directory.url.appending(path: "a.tar")
        try Data(TarBuilder.tar(Self.members)).write(to: path)
        let archive = try Archive.open(FilePath(path.path(percentEncoded: false)))
        defer { archive.close() }
        let tree = try await ArchiveTree(archive.catalog())
        let nodes = try ["a/f", "h", "b"].map { try #require(tree.node(at: ArchivePath($0))) }
        var options = ArchiveOptions()
        options.selection = tree.selection(for: nodes)
        let out = directory.url.appending(path: "out")
        let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
        #expect(summary.unmatched.isEmpty)
        let made = try FileManager.default.subpathsOfDirectory(atPath: out.path(percentEncoded: false)).sorted()
        // `a/._f` isn't a real AppleDouble file (its bytes aren't one), so it's written as itself, as extraction does.
        #expect(made.filter { !$0.contains("._") } == ["a", "a/f", "b", "b/c", "b/c/d", "h"], "\(made)")
        #expect(try String(contentsOf: out.appending(path: "a/f"), encoding: .utf8) == "hello")
        // (Its bytes are the later duplicate's, "again!": the stream walk links to the last `a/f`, where the catalog's
        // `LinkResolver.dataEntry` names the first. Extraction's behaviour, not the tree's; reported.)
        #expect(FileManager.default.fileExists(atPath: out.appending(path: "h").path(percentEncoded: false)))
    }
}
