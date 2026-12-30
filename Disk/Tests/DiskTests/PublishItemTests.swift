import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// Moving a staging directory's items out one by one, each to where the caller says (``Destination/publishItem(at:as:)``),
/// and what stops a rename or a removal, lifted for it and put back.
@Suite(.diskLifetimes) struct PublishItemTests {
    /// A staging directory with these files, each holding its own path.
    private func staged(_ files: [String], in directory: TemporaryDirectory) throws -> Destination {
        let staging = try Destination.staging(for: directory.filePath("Archive"))
        var writer = FileWriter(staging)
        for file in files {
            let parts = file.split(separator: "/")
            for count in 1..<max(parts.count, 1) {
                let folder = parts.prefix(count).joined(separator: "/")
                if stat(URL(filePath: staging.path.appending(folder).string)) == nil { try withPath(folder) { try staging.makeDirectory($0) } }
            }
            try withPath(file) { try writer.writeFile($0, contents: Array(file.utf8).span.bytes, metadata: EntryMetadata()) }
        }
        return staging
    }

    private func contents(_ url: URL) throws -> String { try String(decoding: Data(contentsOf: url), as: UTF8.self) }
    private func names(_ directory: TemporaryDirectory) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: directory.url.path).sorted() }
    private func isMissing(_ error: DiskError) -> Bool { if case .system(_, _, .noSuchFileOrDirectory) = error { true } else { false } }

    @Test func movesEachWhereItsTold() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let staging = try staged(["a.txt", "folder/b.txt", "folder/deep/c.txt", "rest.txt"], in: directory)
        try withPath("a.txt") { try staging.publishItem(at: $0, as: directory.filePath("a 2.txt")) }
        try withPath("folder/b.txt") { try staging.publishItem(at: $0, as: directory.filePath("b.txt")) }
        try withPath("folder/deep") { try staging.publishItem(at: $0, as: directory.filePath("deep")) }
        #expect(try contents(directory.path("a 2.txt")) == "a.txt")
        #expect(try contents(directory.path("b.txt")) == "folder/b.txt")
        #expect(try contents(directory.path("deep/c.txt")) == "folder/deep/c.txt")
        // Gone from there; the rest goes with the directory.
        for path in ["a.txt", "folder/deep", "nothing", "nowhere/a"] {
            let error = #expect(throws: DiskError.self) { try withPath(path) { try staging.publishItem(at: $0, as: directory.filePath("x")) } }
            #expect(error.map(isMissing) == true, "\(path)")
        }
        await staging.discard()?.wait()
        #expect(try names(directory) == ["a 2.txt", "b.txt", "deep"])
    }

    /// What's there stays, whichever kind it is, and so does the item.
    @Test func neverReplaces() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let staging = try staged(["a.txt", "folder/b.txt"], in: directory)
        try Data("mine".utf8).write(to: directory.path("file"))
        try FileManager.default.createDirectory(at: directory.path("empty"), withIntermediateDirectories: false)
        for (item, taken) in [("a.txt", "file"), ("a.txt", "empty"), ("folder", "empty"), ("folder", "file")] {
            #expect(throws: DiskError.exists(directory.filePath(taken).string)) { try withPath(item) { try staging.publishItem(at: $0, as: directory.filePath(taken)) } }
        }
        #expect(try contents(directory.path("file")) == "mine")
        try withPath("a.txt") { try staging.publishItem(at: $0, as: directory.filePath("a.txt")) }
        await staging.discard()?.wait()
        #expect(try names(directory) == ["a.txt", "empty", "file"])
    }

    /// Of many items sent to one name at once, one gets it, and the others stay staged.
    @Test func oneWinsAName() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<64).map { "\($0)" }
        let staging = try staged(files, in: directory)
        let final = directory.filePath("name")
        let winners = await withTaskGroup(of: String?.self) { group in
            for file in files {
                group.addTask { (try? withPath(file) { path throws(DiskError) in try staging.publishItem(at: path, as: final) }) == nil ? nil : file }
            }
            return await group.reduce(into: [String]()) { if let file = $1 { $0.append(file) } }
        }
        #expect(winners.count == 1)
        #expect(try contents(directory.path("name")) == winners.first)
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path.string).count == 63)
        await staging.discard()?.wait()
    }

    /// A link the archive made isn't followed on the way to an item, and nothing goes to another folder than the staging directory's.
    @Test func staysWhereItIs() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let outside = directory.path("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try Data("private".utf8).write(to: outside.appending(path: "secret"))
        let staging = try staged(["a.txt"], in: directory)
        try FileManager.default.createSymbolicLink(atPath: staging.path.appending("link").string, withDestinationPath: outside.path)
        #expect(throws: DiskError.self) { try withPath("link/secret") { try staging.publishItem(at: $0, as: directory.filePath("x")) } }
        #expect(throws: DiskError.self) { try withPath("a.txt") { try staging.publishItem(at: $0, as: directory.filePath("outside/a.txt")) } }
        #expect(throws: DiskError.self) { try staging.publishItem(at: EntryPath(), as: directory.filePath("x")) }
        // The link itself is an item.
        try withPath("link") { try staging.publishItem(at: $0, as: directory.filePath("link")) }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: directory.path("link").path) == outside.path)
        await staging.discard()?.wait()
        #expect(try contents(outside.appending(path: "secret")) == "private")
        #expect(try names(directory) == ["link", "outside"])
    }

    /// `Same.txt` was extracted, and `same.txt` dropped for it: asked for by the other's name, it's missing, not the other.
    @Test(.needs(.caseInsensitiveNames)) func anotherSpellingIsAnotherItem() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let staging = try staged(["Same.txt", "caf\u{E9}"], in: directory)
        let error = #expect(throws: DiskError.self) { try withPath("same.txt") { try staging.publishItem(at: $0, as: directory.filePath("same.txt")) } }
        #expect(error.map(isMissing) == true)
        try withPath("Same.txt") { try staging.publishItem(at: $0, as: directory.filePath("Same.txt")) }
        // A normalization isn't another name.
        try withPath("cafe\u{301}") { try staging.publishItem(at: $0, as: directory.filePath("cafe")) }
        await staging.discard()?.wait()
        #expect(try names(directory) == ["Same.txt", "cafe"])
    }

    /// Locked, read-only, and unreadable items move, and are so again after, taken names or not.
    @Test(.needs(.fileFlags)) func locksAreLiftedAndPutBack() async throws {
        let directory = try TemporaryDirectory()
        defer {
            for name in ["file", "folder", "closed"] {
                try? FileFlags.set([], onItemAt: directory.path(name).path(percentEncoded: false))
                _ = chmod(directory.path(name).path, 0o700)
            }
            directory.remove()
        }
        let staging = try staged(["file", "folder/inner", "closed/inner"], in: directory)
        let locked = FileFlags.immutable.rawValue
        let file = staging.path.appending("file").string
        #expect(chmod(file, 0o400) == 0)
        try FileFlags.set(.immutable, onItemAt: file)
        try withPath("folder") { try staging.finishDirectory($0, metadata: EntryMetadata(mode: 0o555, flags: locked)) }
        try withPath("closed") { try staging.finishDirectory($0, metadata: EntryMetadata(mode: 0o000)) }
        for name in ["file", "folder", "closed"] {
            try Data().write(to: directory.path("taken"))
            #expect(throws: DiskError.exists(directory.filePath("taken").string)) { try withPath(name) { try staging.publishItem(at: $0, as: directory.filePath("taken")) } }
            try withPath(name) { try staging.publishItem(at: $0, as: directory.filePath(name)) }
        }
        let found = ["file", "folder", "closed"].map { name in stat(directory.path(name)).map { ($0.fileFlags & locked, $0.st_mode & 0o7777) } ?? (99, 99) }
        #expect(found[0] == (locked, 0o400) && found[1] == (locked, 0o555) && found[2] == (0, 0o000))
        await staging.discard()?.wait()
        #expect(try names(directory) == ["closed", "file", "folder", "taken"])
    }

    /// macOS gives a home folder's folders an ACL that denies deleting them, and archives keep it: such an item is moved, alone
    /// or with others, and is as it was; one that isn't wanted can be removed.
    @Test(.needs(.accessControlLists)) func itemsNobodyMayDelete() async throws {
        let directory = try TemporaryDirectory()
        defer {
            _ = try? ExternalTool.run("/bin/chmod", ["-R", "-N", directory.url.path], in: directory.url)
            directory.remove()
        }
        func deny(_ names: [String], in staging: Destination) throws {
            try ExternalTool.run("/bin/chmod", ["+a", "group:everyone deny delete,delete_child"] + names, in: URL(filePath: staging.path.string))
        }
        let staging = try staged(["Pictures/a", "Music/b", "note", "Unwanted/inner/c"], in: directory)
        try deny(["Pictures", "Music", "note", "Unwanted/inner/c", "Unwanted/inner", "Unwanted"], in: staging)
        let list = try #require(accessControlListText(of: URL(filePath: staging.path.appending("Pictures").string)))
        for name in ["Pictures", "note"] {
            try withPath(name) { try staging.publishItem(at: $0, as: directory.filePath(name)) }
            #expect(accessControlListText(of: directory.path(name)) == list, "\(name)")
        }
        // The item stays when its name is taken, with its ACL.
        #expect(throws: DiskError.exists(directory.filePath("note").string)) { try withPath("Music") { try staging.publishItem(at: $0, as: directory.filePath("note")) } }
        #expect(accessControlListText(of: URL(filePath: staging.path.appending("Music").string)) == list)
        await staging.discard()?.wait()
        #expect(try names(directory) == ["Pictures", "note"])

        // Alone in an archive, or with others in a folder that has one itself.
        let single = try staged(["Movies/m"], in: directory)
        try deny(["Movies"], in: single)
        #expect(try single.publishUnwrapped(as: directory.filePath("Archive")) == directory.filePath("Movies"))
        #expect(accessControlListText(of: directory.path("Movies")) == list)
        let several = try staged(["1", "2"], in: directory)
        try deny(["."], in: several)
        #expect(try several.publishUnwrapped(as: directory.filePath("Archive")) == directory.filePath("Archive"))
        #expect(accessControlListText(of: directory.path("Archive")) == list)
        #expect(try names(directory) == ["Archive", "Movies", "Pictures", "note"])
    }
}
