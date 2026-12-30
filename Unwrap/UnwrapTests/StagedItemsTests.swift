import BytesTesting
import BytesTestSupport
import Darwin
import Disk
import Foundation
import NativeArchives
import System
import Testing
import UniformTypeIdentifiers
import Unwrap

/// What previews and drags leave staged, with the live expander and reader on a small tar (made here with
/// `/usr/bin/tar`): where it is, what's moved out of it, and that nothing of it stays.
@Suite(.ownThreads(timeLimit: .seconds(30))) struct StagedItemsTests {
    /// `Tree.tar` (`a/one.txt`, `a/b/two.txt`, `a/b/three.txt`, `top.txt`, in that order), read, in a folder of the test's.
    private struct Fixture {
        let directory: TemporaryDirectory
        let archive: URL
        let inspector = LiveArchiveInspector()
        let id = UUID()
        let journalFile: URL
        let previews: URL
        /// Where a drag is dropped.
        let drop: URL
        let expander: LiveArchiveExpander

        /// - Parameters:
        ///   - files: Other files, each with its text.
        ///   - names: What `tar` is told to add, in that order.
        ///   - prepare: Called with the folder they're in, before.
        init(
            _ contents: [(path: String, text: String)] = [("a/one.txt", "one\n"), ("a/b/two.txt", "second\n"), ("a/b/three.txt", "third one\n"), ("top.txt", "top\n")],
            names: [String] = ["a/one.txt", "a/b", "top.txt"], prepare: (URL) throws -> Void = { _ in }
        ) async throws {
            directory = try TemporaryDirectory(prefix: "UnwrapTests", resolvingSymbolicLinks: true)
            let files = FileManager.default
            let source = directory.url.appending(path: "source")
            for (path, text) in contents {
                let file = source.appending(path: path)
                try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: file)
            }
            archive = directory.url.appending(path: "Tree.tar")
            try prepare(source)
            try ExternalTool.run("/usr/bin/tar", ["--no-mac-metadata", "-c", "-f", archive.path] + names, in: source)
            drop = directory.url.appending(path: "Dropped", directoryHint: .isDirectory)
            try files.createDirectory(at: drop, withIntermediateDirectories: true)
            previews = directory.url.appending(path: "Previews", directoryHint: .isDirectory)
            journalFile = directory.url.appending(path: "Sweep Folders.json")
            expander = LiveArchiveExpander(journal: SweepJournal(file: journalFile), previewFolder: previews)
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .read)
        }

        func node(_ path: String) throws -> Int32 { try #require(inspector.node(in: id, at: path)) }

        func names(in folder: URL) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted()
        }

        /// Extracts what dragging `paths` takes; the staging folder, its expansion's id, and the items' paths in it.
        func stage(_ paths: [String]) async throws -> (folder: URL, id: UUID, paths: [String?]) {
            let nodes = try paths.map(node)
            let staging = try #require(await inspector.staging(of: id, nodes: nodes))
            let expansion = UUID()
            let outcome = await expander.expand(
                archive, id: expansion, credentials: ArchiveCredentials(), selection: staging.selection, to: .promises(in: drop)
            )
            guard case let .expanded(folder, nil) = outcome else {
                Issue.record("\(outcome)")
                throw CancellationError()
            }
            return (folder, expansion, nodes.map { staging.paths[$0] })
        }

        func remove() {
            inspector.close(id)
            directory.remove()
        }
    }

    @Test func `a preview's file is staged in the app's folder until it's discarded`() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let node = try fixture.node("a/b/two.txt")
        let id = UUID()
        let outcome = await fixture.expander.expand(
            fixture.archive, id: id, credentials: ArchiveCredentials(),
            selection: fixture.inspector.extraction(of: fixture.id, nodes: [node]), to: .preview(node: node, inspector: fixture.id)
        )
        guard case let .expanded(file, nil) = outcome else { return #expect(Bool(false), "\(outcome)") }
        #expect(file.lastPathComponent == "two.txt")
        #expect(try String(contentsOf: file, encoding: .utf8) == "second\n")
        #expect(file.deletingLastPathComponent().deletingLastPathComponent().path == fixture.previews.path)
        // Nothing else came out, and nothing beside the archive.
        #expect(try fixture.names(in: file.deletingLastPathComponent()) == ["two.txt"])
        #expect(try !fixture.names(in: fixture.directory.url).contains("Tree"))
        // A launch after a crash would look there.
        let previews = fixture.previews.path(percentEncoded: false)
        let saved = SweepJournal(file: fixture.journalFile).savedFolders
        #expect(saved.map { URL(filePath: $0).path } == [URL(filePath: previews).path])

        await fixture.expander.discard(id)
        await fixture.expander.discard(id)
        await ArchiveExpansion.waitForRemovals()
        #expect(try fixture.names(in: fixture.previews).isEmpty)
    }

    /// As a crash with the panel open leaves it: named for a process that has ended.
    @Test func `the next launch sweeps a preview left behind`() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let node = try fixture.node("top.txt")
        let id = UUID()
        _ = await fixture.expander.expand(
            fixture.archive, id: id, credentials: ArchiveCredentials(),
            selection: fixture.inspector.extraction(of: fixture.id, nodes: [node]), to: .preview(node: node, inspector: fixture.id)
        )
        let staged = try #require(try fixture.names(in: fixture.previews).first)
        #expect(staged.contains(ProcessMarker.current.name))
        let ended = staged.replacing(ProcessMarker.current.name, with: ProcessMarker.current.name + "0")
        try FileManager.default.copyItem(at: fixture.previews.appending(path: staged), to: fixture.previews.appending(path: ended))

        let file = fixture.directory.url.appending(path: "Ended.json")
        let marker = try #require(ProcessMarker(name: ProcessMarker.current.name + "0"))
        SweepJournal(file: file, process: marker).begin(FilePath(fixture.previews.path(percentEncoded: false)))
        await SweepJournal(file: file).sweepLeftovers()
        await ArchiveExpansion.waitForRemovals()
        // This process's own stays: it's still shown.
        #expect(try fixture.names(in: fixture.previews) == [staged])
        await fixture.expander.discardEverything()
        await ArchiveExpansion.waitForRemovals()
        #expect(try fixture.names(in: fixture.previews).isEmpty)
    }

    @Test func `dragged files and folders arrive where they were dropped`() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        // The archive was downloaded: what comes out of it is quarantined as an expansion's is.
        let quarantine = "0081;00000000;Safari;"
        // Unsafe: C strings and their length, valid for the call.
        #expect(unsafe setxattr(fixture.archive.path, "com.apple.quarantine", quarantine, quarantine.utf8.count, 0, 0) == 0)
        let staged = try await fixture.stage(["a/one.txt", "a/b"])
        #expect(staged.paths == ["one.txt", "b"])
        // On the folder's volume, hidden, until it's moved.
        #expect(staged.folder.deletingLastPathComponent().path == fixture.drop.path)
        #expect(staged.folder.lastPathComponent.hasPrefix("."))

        try await fixture.expander.move(staged.paths[0], stagedBy: staged.id, to: fixture.drop.appending(path: "one 2.txt"))
        try await fixture.expander.move(staged.paths[1], stagedBy: staged.id, to: fixture.drop.appending(path: "b"))
        await fixture.expander.discard(staged.id)
        await ArchiveExpansion.waitForRemovals()
        #expect(try fixture.names(in: fixture.drop) == ["b", "one 2.txt"])
        #expect(try fixture.names(in: fixture.drop.appending(path: "b")) == ["three.txt", "two.txt"])
        #expect(try String(contentsOf: fixture.drop.appending(path: "one 2.txt"), encoding: .utf8) == "one\n")
        for path in ["one 2.txt", "b", "b/two.txt"] {
            // Unsafe: as above, asking only for the size.
            #expect(unsafe getxattr(fixture.drop.appending(path: path).path, "com.apple.quarantine", nil, 0, 0, 0) > 0, "\(path)")
        }
        // Given up: nothing more to move.
        await #expect(throws: PromiseFailure.cancelled) {
            try await fixture.expander.move("one.txt", stagedBy: staged.id, to: fixture.drop.appending(path: "again.txt"))
        }
    }

    @Test func `a locked file and a read-only folder move as they are`() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let staged = try await fixture.stage(["a/one.txt", "a/b"])
        let files = FileManager.default
        try files.setAttributes([.immutable: true], ofItemAtPath: staged.folder.appending(path: "one.txt").path)
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: staged.folder.appending(path: "b").path)
        let file = fixture.drop.appending(path: "one.txt").path, folder = fixture.drop.appending(path: "b").path
        defer {
            try? files.setAttributes([.immutable: false], ofItemAtPath: file)
            try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        }
        try await fixture.expander.move("one.txt", stagedBy: staged.id, to: URL(filePath: file))
        try await fixture.expander.move("b", stagedBy: staged.id, to: URL(filePath: folder))
        #expect(try files.attributesOfItem(atPath: file)[.immutable] as? Bool == true)
        #expect(try files.attributesOfItem(atPath: folder)[.posixPermissions] as? Int == 0o555)
        await fixture.expander.discard(staged.id)
        await ArchiveExpansion.waitForRemovals()
    }

    /// One file in an archive that says nothing of the folder it's in: the file comes, not the folder.
    @Test func `the only file of an archive comes without its folder`() async throws {
        let fixture = try await Fixture([("a/one.txt", "one\n")], names: ["a/one.txt"])
        defer { fixture.remove() }
        let staged = try await fixture.stage(["a/one.txt"])
        #expect(staged.paths == ["one.txt"])
        try await fixture.expander.move(nil, stagedBy: staged.id, to: fixture.drop.appending(path: "one.txt"))
        #expect(try String(contentsOf: fixture.drop.appending(path: "one.txt"), encoding: .utf8) == "one\n")
        await fixture.expander.discard(staged.id)

        let id = UUID()
        let node = try fixture.node("a/one.txt")
        let outcome = await fixture.expander.expand(
            fixture.archive, id: id, credentials: ArchiveCredentials(),
            selection: fixture.inspector.extraction(of: fixture.id, nodes: [node]), to: .preview(node: node, inspector: fixture.id)
        )
        guard case let .expanded(file, nil) = outcome else { return #expect(Bool(false), "\(outcome)") }
        #expect(try String(contentsOf: file, encoding: .utf8) == "one\n")
        await fixture.expander.discard(id)
        await ArchiveExpansion.waitForRemovals()
    }

    /// A Mac keeps the first of two names that differ in case: whoever asks for the second doesn't get the first's contents.
    @Test func `an item dropped for another of its name fails`() async throws {
        let fixture = try await Fixture([("1/Same.txt", "first\n"), ("2/same.txt", "second\n"), ("z", "z\n")], names: ["-s", ",^[12]/,,", "1/Same.txt", "2/same.txt", "z"])
        defer { fixture.remove() }
        let staged = try await fixture.stage(["Same.txt", "same.txt"])
        #expect(staged.paths == ["Same.txt", "same.txt"])
        await #expect(throws: PromiseFailure.self) { try await fixture.expander.move("same.txt", stagedBy: staged.id, to: fixture.drop.appending(path: "same 2.txt")) }
        try await fixture.expander.move("Same.txt", stagedBy: staged.id, to: fixture.drop.appending(path: "Same.txt"))
        #expect(try String(contentsOf: fixture.drop.appending(path: "Same.txt"), encoding: .utf8) == "first\n")
        await fixture.expander.discard(staged.id)
        await ArchiveExpansion.waitForRemovals()
        #expect(try fixture.names(in: fixture.drop) == ["Same.txt"])
    }

    /// As an AppleDouble file is named, but an item.
    @Test func `an item named with a dot and an underscore`() async throws {
        let fixture = try await Fixture([("._note", "note\n"), ("z", "z\n")], names: ["._note", "z"])
        defer { fixture.remove() }
        let staged = try await fixture.stage(["._note"])
        try await fixture.expander.move(nil, stagedBy: staged.id, to: fixture.drop.appending(path: "._note"))
        #expect(try String(contentsOf: fixture.drop.appending(path: "._note"), encoding: .utf8) == "note\n")
        await fixture.expander.discard(staged.id)
        await ArchiveExpansion.waitForRemovals()
    }

    /// Promises kept at once, and the drag given up meanwhile: each item comes or doesn't, and nothing stays.
    @Test func `discarding waits for the moves under way`() async throws {
        let names = (0..<200).map { "f\($0)" }
        let fixture = try await Fixture(names.map { ($0, $0) }, names: names)
        defer { fixture.remove() }
        let staged = try await fixture.stage(names)
        let moved = await withTaskGroup(of: String?.self) { group in
            for (index, name) in names.enumerated() {
                group.addTask {
                    if index == 100 { await fixture.expander.discard(staged.id) }
                    do {
                        try await fixture.expander.move(name, stagedBy: staged.id, to: fixture.drop.appending(path: name))
                        return name
                    } catch { return nil }
                }
            }
            return await group.reduce(into: [String]()) { if let name = $1 { $0.append(name) } }
        }
        await fixture.expander.discard(staged.id)
        await ArchiveExpansion.waitForRemovals()
        #expect(try fixture.names(in: fixture.drop) == moved.sorted())
        #expect(try moved.allSatisfy { try String(contentsOf: fixture.drop.appending(path: $0), encoding: .utf8) == $0 })
    }

    /// An archive's names are its own word: none of them moves a file from outside the staging folder, and nothing there
    /// already is replaced.
    @Test func `only what was extracted moves, and nothing is replaced`() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let staged = try await fixture.stage(["a/one.txt", "a/b"])
        let mine = fixture.drop.appending(path: "mine.txt")
        try Data("mine\n".utf8).write(to: mine)
        try FileManager.default.createSymbolicLink(at: staged.folder.appending(path: "link"), withDestinationURL: fixture.drop)
        let elsewhere = fixture.drop.appending(path: "elsewhere.txt")
        for path in ["../mine.txt", "b/../../mine.txt", "link/mine.txt", mine.path] {
            await #expect(throws: PromiseFailure.self, "\(path)") {
                try await fixture.expander.move(path, stagedBy: staged.id, to: elsewhere)
            }
        }
        await #expect(throws: PromiseFailure.self) {
            try await fixture.expander.move("one.txt", stagedBy: staged.id, to: mine)
        }
        #expect(try String(contentsOf: mine, encoding: .utf8) == "mine\n")
        #expect(!FileManager.default.fileExists(atPath: elsewhere.path))
        await fixture.expander.discard(staged.id)
        await ArchiveExpansion.waitForRemovals()
        #expect(try fixture.names(in: fixture.drop) == ["mine.txt"])
    }

    @Test func `cancelled, a drag's extraction leaves nothing`() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let task = Task {
            // Unstructured and cancelled before it starts: the expansion sees it at its first check.
            withUnsafeCurrentTask { unsafe $0?.cancel() }
            return await fixture.expander.expand(
                fixture.archive, id: UUID(), credentials: ArchiveCredentials(), selection: nil, to: .promises(in: fixture.drop)
            )
        }
        #expect(await task.value == .cancelled)
        await ArchiveExpansion.waitForRemovals()
        #expect(try fixture.names(in: fixture.drop).isEmpty)
    }

    /// A tar is one stream: a file costs everything before it. Folders aren't previewed.
    @Test func `files to preview, with what decoding each takes`() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let nodes = try ["top.txt", "a/b", "a/one.txt"].map(fixture.node)
        let items = await fixture.inspector.previewItems(of: fixture.id, nodes: nodes)
        #expect(items.map(\.name) == ["one.txt", "top.txt"])
        #expect(items.map(\.bytesToDecode) == [4, 4 + 7 + 10 + 4])
        #expect(await fixture.inspector.previewItems(of: fixture.id, nodes: [nodes[1]]).isEmpty)
        #expect(await fixture.inspector.staging(of: UUID(), nodes: nodes) == nil)
        // Everything at the top: the whole archive, each item where it is in it.
        let top = try [fixture.node("a"), fixture.node("top.txt")]
        #expect(await fixture.inspector.staging(of: fixture.id, nodes: top) == StagedSelection(selection: nil, paths: [top[0]: "a", top[1]: "top.txt"]))
    }
}

/// Which rows a drag carries.
@Suite struct OutlineDragTests {
    private static func row(_ id: Int32, depth: Int, folder: Bool = false, name: String = "Name.txt") -> OutlineRow {
        OutlineRow(
            id: id, depth: depth, name: name, bytes: 1, count: 1, fill: 0, isMatch: false,
            kind: id < 0 ? .more(folder: 1) : .item(isFolder: folder, isExpanded: folder, hasChildren: folder)
        )
    }

    private static let rows = [
        row(1, depth: 0, folder: true), row(2, depth: 1), row(3, depth: 1, folder: true), row(4, depth: 2), row(-2, depth: 1), row(5, depth: 0),
    ]

    @Test func `the selection when a selected row is dragged, else that row`() {
        #expect(OutlineRow.dragged(from: Self.rows[1], in: Self.rows, selection: [2, 5]).map(\.id) == [2, 5])
        #expect(OutlineRow.dragged(from: Self.rows[1], in: Self.rows, selection: [4, 5]).map(\.id) == [2])
        #expect(OutlineRow.dragged(from: Self.rows[4], in: Self.rows, selection: []).isEmpty)
    }

    @Test func `what's in a dragged folder comes with it`() {
        #expect(OutlineRow.dragged(from: Self.rows[0], in: Self.rows, selection: [1, 2, 4, 5]).map(\.id) == [1, 5])
        #expect(OutlineRow.dragged(from: Self.rows[3], in: Self.rows, selection: [2, 3, 4]).map(\.id) == [2, 3])
    }

    @Test func `promises are of files or folders, by their names`() {
        #expect(Self.row(1, depth: 0, folder: true, name: "Some.app").promisedType == .folder)
        #expect(Self.row(1, depth: 0, name: "a/deep/photo.png").promisedType == .png)
        #expect(Self.row(1, depth: 0, name: "a/deep/photo.png").fileName == "photo.png")
        // A file named as a package's folder would be, or nothing known.
        #expect(Self.row(1, depth: 0, name: "Some.app").promisedType.conforms(to: .data))
        #expect(Self.row(1, depth: 0, name: "README").promisedType == .data)
        #expect(Self.row(1, depth: 0, name: "..").fileName == "Item")
    }
}
