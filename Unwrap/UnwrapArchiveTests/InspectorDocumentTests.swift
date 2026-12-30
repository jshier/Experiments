import BytesTesting
import BytesTestSupport
import CoreGraphics
import Foundation
import NativeArchives
import System
import Testing
import Unwrap

/// The live reader on a real tar (made here with `/usr/bin/tar`): what extracting items chosen in the inspector takes,
/// and what that expansion leaves beside the archive (one item as itself; several in a folder named for the archive).
@Suite(.ownThreads(timeLimit: .seconds(30))) struct InspectorDocumentTests {
    /// `a/b/c/file.txt`, `a/b/c/cat.txt`, `a/b/x.txt`, `a/b/y/z.txt`, `top.txt`, in `Tree.tar`.
    private static func makeTar(in directory: URL) throws -> URL {
        let source = directory.appending(path: "source")
        for (path, text) in [("a/b/c/file.txt", "deep\n"), ("a/b/c/cat.txt", "cat\n"), ("a/b/x.txt", "x\n"), ("a/b/y/z.txt", "z\n"), ("top.txt", "top\n")] {
            let file = source.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        let archive = directory.appending(path: "Tree.tar")
        try ExternalTool.run("/usr/bin/tar", ["-c", "-f", archive.path, "a", "top.txt"], in: source)
        try FileManager.default.removeItem(at: source)
        return archive
    }

    @Test func `the selection is re-rooted at the items' common folder`() async throws {
        try await withTemporaryDirectory { directory in
            let archive = try Self.makeTar(in: directory)
            let inspector = LiveArchiveInspector()
            let id = UUID()
            defer { inspector.close(id) }
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .read)
            func node(_ path: String) throws -> Int32 { try #require(inspector.node(in: id, at: path)) }

            // One deep file: its three folders are stripped.
            let one = try #require(await inspector.extraction(of: id, nodes: [node("a/b/c/file.txt")]))
            #expect(one.strippedComponents == 3)
            #expect(one.itemCount == 1)
            #expect(one.entries.selectors == [ArchivePath("a/b/c/file.txt")])

            // Siblings: their parent's two.
            let siblings = try #require(await inspector.extraction(of: id, nodes: [node("a/b/x.txt"), node("a/b/y")]))
            #expect(siblings.strippedComponents == 2)
            #expect(siblings.itemCount == 2)

            // Items in different top-level folders: nothing stripped.
            let apart = try #require(await inspector.extraction(of: id, nodes: [node("a/b/c/file.txt"), node("top.txt")]))
            #expect(apart.strippedComponents == 0)

            // Nothing chosen, or everything at the top: the whole archive.
            #expect(await inspector.extraction(of: id, nodes: []) == nil)
            let everything = try [node("a"), node("top.txt")]
            #expect(await inspector.extraction(of: id, nodes: everything) == nil)
        }
    }

    @Test func `one item comes out as itself, several in a folder named for the archive`() async throws {
        try await withTemporaryDirectory { directory in
            let archive = try Self.makeTar(in: directory)
            let inspector = LiveArchiveInspector()
            let id = UUID()
            defer { inspector.close(id) }
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .read)
            let expander = LiveArchiveExpander(journal: nil)

            let one = try await inspector.extraction(of: id, nodes: [#require(inspector.node(in: id, at: "a/b/c/file.txt"))])
            let file = directory.appending(path: "file.txt")
            #expect(await expander.expand(archive, id: UUID(), credentials: ArchiveCredentials(), selection: one) == .expanded(file))
            #expect(try String(contentsOf: file, encoding: .utf8) == "deep\n")

            let nodes = try ["a/b/x.txt", "a/b/y"].map { try #require(inspector.node(in: id, at: $0)) }
            let several = await inspector.extraction(of: id, nodes: nodes)
            let folder = directory.appending(path: "Tree")
            #expect(await expander.expand(archive, id: UUID(), credentials: ArchiveCredentials(), selection: several) == .expanded(folder))
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["x.txt", "y"])
            #expect(try String(contentsOf: folder.appending(path: "y/z.txt"), encoding: .utf8) == "z\n")
        }
    }

    /// A stored name's `.` component is no folder: the reader drops it, so it isn't in the tree, nor counted in what's stripped.
    @Test func `dot components aren't stripped folders`() async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source")
            try FileManager.default.createDirectory(at: source.appending(path: "a/b"), withIntermediateDirectories: true)
            try Data("dotted\n".utf8).write(to: source.appending(path: "a/b/x.txt"))
            try Data("other\n".utf8).write(to: source.appending(path: "other.txt"))
            let archive = directory.appending(path: "Dots.tar")
            // Another entry, so choosing the file isn't choosing everything (no selection at all).
            try ExternalTool.run("/usr/bin/tar", ["-c", "-f", archive.path, "a/./b/x.txt", "other.txt"], in: source)
            try FileManager.default.removeItem(at: source)

            let inspector = LiveArchiveInspector()
            let id = UUID()
            defer { inspector.close(id) }
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .read)
            let node = try #require(inspector.node(in: id, at: "a/b/x.txt"))
            let selection = try #require(await inspector.extraction(of: id, nodes: [node]))
            #expect(selection.strippedComponents == 2)
            let file = directory.appending(path: "x.txt")
            let expander = LiveArchiveExpander(journal: nil)
            #expect(await expander.expand(archive, id: UUID(), credentials: ArchiveCredentials(), selection: selection) == .expanded(file))
            #expect(try String(contentsOf: file, encoding: .utf8) == "dotted\n")
        }
    }

    @Test func `runs of siblings come from the tree, in archive order`() async throws {
        try await withTemporaryDirectory { directory in
            let archive = try Self.makeTar(in: directory)
            let inspector = LiveArchiveInspector()
            let id = UUID()
            defer { inspector.close(id) }
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .read)
            func node(_ path: String) throws -> Int32 { try #require(inspector.node(in: id, at: path)) }
            let folder = try node("a/b")
            // (`tar` adds a folder's items in the order the file system lists them, not by name.)
            let all = await inspector.nodes(of: id, in: SiblingRun(folder: folder))
            #expect(try Set(all) == Set(["a/b/c", "a/b/x.txt", "a/b/y"].map(node)))
            try #require(all.count == 3)
            // Either way round, ends included.
            let forward = await inspector.nodes(of: id, in: SiblingRun(folder: folder, first: all[1], last: all[2]))
            let backward = await inspector.nodes(of: id, in: SiblingRun(folder: folder, first: all[2], last: all[1]))
            #expect(forward == Array(all[1...2]) && backward == forward)
            // An end that isn't a child of the folder: nothing.
            #expect(try await inspector.nodes(of: id, in: SiblingRun(folder: folder, first: node("top.txt"))).isEmpty)
            // Once its window closed, the document is gone, and a new read makes none.
            inspector.close(id)
            #expect(await inspector.nodes(of: id, in: SiblingRun(folder: folder)).isEmpty)
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .cancelled)
            #expect(inspector.node(in: id, at: "a/b") == nil)
        }
    }

    // MARK: Search

    /// AppleDouble files before, after, and without the file they describe, searched for as entries arrive in batches of every size: those merged into
    /// their file aren't matches, though they were shown until it came.
    @Test func `a search doesn't count what's merged into other files`() async throws {
        try await withTemporaryDirectory { directory in
            let names = ["a/._cat.txt", "b/x.txt", "a/cat.txt", "a/b/cat.txt", "a/b/._cat.txt", "b/._cat.txt"]
            for name in names {
                let file = directory.appending(path: name)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("cat\n".utf8).write(to: file)
            }
            // (As they're named, in this order: without the ones `tar` makes itself.)
            try ExternalTool.run("/usr/bin/env", ["COPYFILE_DISABLE=1", "/usr/bin/tar", "-c", "-f", "Cats.tar"] + names, in: directory)
            let archive = try await Archive.open(at: FilePath(directory.appending(path: "Cats.tar").path))
            defer { archive.close() }
            let catalog = try await archive.catalog()
            #expect(catalog.count == names.count)
            for size in 1...names.count {
                var tree = ArchiveTree()
                var search = TreeSearch(query: SearchQuery("CAT"), generation: 1, nodeCount: tree.nodeCount)
                var counts: [Int] = []
                for start in stride(from: 0, to: names.count, by: size) {
                    let count = tree.nodeCount
                    tree.append(CatalogBatch(catalog, range: start..<min(start + size, names.count)))
                    search.follow(tree, grownFrom: count)
                    counts.append(search.count)
                }
                #expect(search.summary(in: tree) == SearchSummary(query: "CAT", matches: 3, folder: ArchiveTree.root), "\(size): \(counts)")
                if size == 1 { #expect(counts == [1, 1, 1, 2, 2, 3]) }
            }
        }
    }

    @Test func `search finds names containing the query, and the folder to show them in`() async throws {
        try await withTemporaryDirectory { directory in
            let archive = try Self.makeTar(in: directory)
            let inspector = LiveArchiveInspector()
            let id = UUID()
            defer { inspector.close(id) }
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .read)
            func node(_ path: String) throws -> Int32 { try #require(inspector.node(in: id, at: path)) }

            // Case-insensitive; one file: shown in its folder.
            #expect(try await inspector.search(of: id, for: "FILE") == SearchSummary(query: "FILE", matches: 1, folder: node("a/b/c")))
            #expect(try await inspector.matches(of: id) == [node("a/b/c/file.txt")])
            // Files in different folders: their deepest common folder (here the top).
            #expect(await inspector.search(of: id, for: ".txt") == SearchSummary(query: ".txt", matches: 5, folder: 0))
            #expect(try await Set(inspector.matches(of: id)) == Set(["a/b/c/file.txt", "a/b/c/cat.txt", "a/b/x.txt", "a/b/y/z.txt", "top.txt"].map(node)))
            // A folder that matches and holds a match: shown in its own folder; selecting it covers both.
            #expect(try await inspector.search(of: id, for: "c") == SearchSummary(query: "c", matches: 2, folder: node("a/b")))
            #expect(try await inspector.matches(of: id) == [node("a/b/c")])
            #expect(await inspector.search(of: id, for: "nothing") == SearchSummary(query: "nothing", matches: 0, folder: nil))
            // Empty: no search.
            #expect(await inspector.search(of: id, for: "") == nil)
            #expect(await inspector.matches(of: id).isEmpty)
        }
    }

    /// Non-ASCII names and queries compare as Foundation's case-insensitive search does: by canonical equivalence, so a
    /// decomposed query finds a precomposed name.
    @Test func `non-ASCII names match case-insensitively and by canonical equivalence`() async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source")
            try FileManager.default.createDirectory(at: source.appending(path: "Café"), withIntermediateDirectories: true)
            try Data("x\n".utf8).write(to: source.appending(path: "Café/menu.txt"))
            try Data("y\n".utf8).write(to: source.appending(path: "plain.txt"))
            let archive = directory.appending(path: "Names.tar")
            try ExternalTool.run("/usr/bin/tar", ["-c", "-f", archive.path, "Café", "plain.txt"], in: source)
            try FileManager.default.removeItem(at: source)

            let inspector = LiveArchiveInspector()
            let id = UUID()
            defer { inspector.close(id) }
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .read)
            #expect(await inspector.search(of: id, for: "CAFÉ")?.matches == 1)
            #expect(await inspector.search(of: id, for: "cafe\u{301}")?.matches == 1)
            // An ASCII query against a non-ASCII name goes through Foundation too.
            #expect(await inspector.search(of: id, for: "CAF")?.matches == 1)
            #expect(await inspector.search(of: id, for: "cafe")?.matches == 0)
        }
    }

    /// Reading again (after a password, say) keeps the search: the new tree's nodes are matched as they arrive.
    @Test func `a search outlives a read starting over`() async throws {
        try await withTemporaryDirectory { directory in
            let archive = try Self.makeTar(in: directory)
            let inspector = LiveArchiveInspector()
            let id = UUID()
            defer { inspector.close(id) }
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .read)
            #expect(await inspector.search(of: id, for: "z")?.matches == 1)
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .read)
            #expect(try await inspector.matches(of: id) == [#require(inspector.node(in: id, at: "a/b/y/z.txt"))])
        }
    }

    // MARK: Outline

    @Test func `the outline lists what's open, and the path to the zoom`() async throws {
        try await withTemporaryDirectory { directory in
            let archive = try Self.makeTar(in: directory)
            let inspector = LiveArchiveInspector()
            let id = UUID()
            defer { inspector.close(id) }
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .read)
            func node(_ path: String) throws -> Int32 { try #require(inspector.node(in: id, at: path)) }
            func listed(_ rows: [OutlineRow]) -> [String] {
                rows.map { String(repeating: "  ", count: $0.depth) + $0.name + ($0.isMatch ? " *" : "") }
            }

            // The top, closed.
            #expect(await listed(inspector.outline(of: id)) == ["a", "top.txt"])
            // A folder the person opened.
            #expect(try await listed(inspector.outline(of: id, expanding: [node("a")])) == ["a", "  b", "top.txt"])
            // Zoomed into `a/b`: it and its folders are open. (`tar` lists a folder's items in the file system's order.)
            let zoomed = try await inspector.outline(of: id, zoom: node("a/b"))
            #expect(listed(zoomed).prefix(2) == ["a", "  b"])
            #expect(Set(listed(zoomed).dropFirst(2).dropLast()) == ["    c", "    x.txt", "    y"])
            #expect(listed(zoomed).last == "top.txt")
            let b = try #require(zoomed.first { $0.name == "b" })
            #expect(b.kind == .item(isFolder: true, isExpanded: true, hasChildren: true))
            #expect(b.bytes == 13)

            // Searching: only matches and the folders holding them, open.
            _ = await inspector.search(of: id, for: "c")
            #expect(await Set(listed(inspector.outline(of: id))) == ["a", "  b", "    c *", "      cat.txt *"])
        }
    }

    @Test func `a folder's items past a thousand are one row`() async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source")
            try FileManager.default.createDirectory(at: source.appending(path: "many"), withIntermediateDirectories: true)
            for index in 0..<1005 {
                try Data().write(to: source.appending(path: "many/\(index)"))
            }
            try Data("x\n".utf8).write(to: source.appending(path: "other.txt"))
            let archive = directory.appending(path: "Many.tar")
            try ExternalTool.run("/usr/bin/tar", ["-c", "-f", archive.path, "many", "other.txt"], in: source)
            try FileManager.default.removeItem(at: source)

            let inspector = LiveArchiveInspector()
            let id = UUID()
            defer { inspector.close(id) }
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .read)
            let many = try #require(inspector.node(in: id, at: "many"))
            let rows = await inspector.outline(of: id, expanding: [many])
            // `many`, its first thousand, the rest in one row, then `other.txt`.
            #expect(rows.count == 1003)
            let more = rows[1001]
            #expect(more.id == -1 - many && more.count == 5 && more.kind == .more(folder: many))
            #expect(rows.last?.name == "other.txt")
        }
    }

    /// A run of small items opens into its members, and the smallest of those into a run again, starting where it did:
    /// each run is its own (it once found its parent's layout and opened it forever, a stack overflow while zooming).
    @Test func `a small item inside runs within runs has its own place`() async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            // Archive order: 200 ten-byte files, twenty of 5,000, then 4 MB. At zoom 1 the first 220 are one run (each under
            // the 12-point side, together under the 24-fold cut); opened (near 2.7×), the 5,000-byte files stand alone and
            // the ten-byte ones are a run again, from the same first file.
            var names: [String] = []
            for index in 0..<200 {
                let name = String(format: "a%03d", index)
                try Data(repeating: 1, count: 10).write(to: source.appending(path: name))
                names.append(name)
            }
            for index in 0..<20 {
                let name = String(format: "b%02d", index)
                try Data(repeating: 2, count: 5000).write(to: source.appending(path: name))
                names.append(name)
            }
            try Data(repeating: 3, count: 4 << 20).write(to: source.appending(path: "big"))
            let archive = directory.appending(path: "Runs.tar")
            try ExternalTool.run("/usr/bin/tar", ["-c", "-f", archive.path] + names + ["big"], in: source)
            try FileManager.default.removeItem(at: source)

            let inspector = LiveArchiveInspector()
            let id = UUID()
            defer { inspector.close(id) }
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .read)
            let size = CGSize(width: 400, height: 300)
            let total = Double(200 * 10 + 20 * 5000 + (4 << 20))
            for (path, bytes) in [("a050", 10.0), ("a000", 10.0), ("b07", 5000.0)] {
                let node = try #require(inspector.node(in: id, at: path))
                let rect = try #require(await inspector.worldRect(of: id, node: node, in: size))
                // Its own share of the view, inside it.
                let expected = bytes / total * Double(size.width * size.height)
                #expect(abs(Double(rect.width * rect.height) - expected) / expected < 0.01, "\(path): \(rect)")
                #expect(CGRect(origin: .zero, size: size).insetBy(dx: -0.001, dy: -0.001).contains(rect), "\(path): \(rect)")
            }
        }
    }
}
