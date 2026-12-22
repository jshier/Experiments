import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// Publishing a staging destination as Archive Utility publishes an expansion (``Destination/publishUnwrapped(as:)``),
/// and what the folder it makes looks like: measured against Archive Utility, 2026-11-21 (Disk/RESULTS.md).
@Suite(.diskLifetimes) struct PublishTests {
    static let quarantine = Quarantine(value: Array("0081;673e3000;Safari;11111111-2222-3333-4444-555555555555".utf8))

    private func staging(for final: FilePath, quarantined: Bool = true) throws -> Destination {
        var options = DestinationOptions()
        if quarantined {
            options.quarantine = Self.quarantine
            options.quarantinesDestination = true
        }
        return try Destination.staging(for: final, options: options)
    }

    @Test func movesOutASingleItemUniquelyNamed() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var published: [String] = []
        for round in 0..<3 {
            let staging = try staging(for: directory.filePath("Archive"))
            var writer = FileWriter(staging)
            try withPath("hello.txt") { try writer.writeFile($0, contents: ([UInt8(round)] as [UInt8]).span.bytes, metadata: EntryMetadata(mode: 0o640)) }
            try published.append(staging.publishUnwrapped(as: directory.filePath("Archive")).lastComponent!.string)
        }
        #expect(published == ["hello.txt", "hello 2.txt", "hello 3.txt"])
        // Nothing else is left: no folder, no staging directory.
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).sorted() == ["hello 2.txt", "hello 3.txt", "hello.txt"])
        #expect(try readItem(at: directory.path("hello 3.txt")).contents == [2])
        #expect(try readItem(at: directory.path("hello 3.txt")).mode == 0o640 & ~UInt16(Umask.current))
        #expect(extendedAttribute("com.apple.quarantine", of: directory.path("hello.txt")) == kept(Self.quarantine.value, .extendedAttributes))
    }

    /// A read-only directory can't be renamed into another parent (its `..` changes): it's lent the owner's write bit
    /// for the rename, and has its own mode again after.
    @Test func movesOutAReadOnlyDirectory() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for expected in ["Tree", "Tree 2"] {
            let staging = try staging(for: directory.filePath("Archive"), quarantined: false)
            try withPath("Tree/inner") { try staging.makeDirectory($0) }
            try withPath("Tree") { try staging.finishDirectory($0, metadata: EntryMetadata(mode: 0o555, times: EntryTimes(modification: Timestamp(seconds: 1_500_000_000)))) }
            let published = try staging.publishUnwrapped(as: directory.filePath("Archive"))
            #expect(published == directory.filePath(expected))
            let info = try #require(stat(directory.path(expected)))
            #expect(info.st_mode & 0o7777 == 0o555)
            #expect(info.modificationTimespec.tv_sec == 1_500_000_000)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).sorted() == ["Tree", "Tree 2"])
    }

    /// Locked items (`uchg`, as an archive's flags make them) aren't renamed (`EPERM`): a single file, a read-only
    /// locked directory, and a folder its root entry locked are published with their flags lifted for the rename and
    /// put back after.
    @Test(.needs(.fileFlags)) func publishesLockedItems() async throws {
        let directory = try TemporaryDirectory()
        defer {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.url.path)) ?? [] {
                try? FileFlags.set([], onItemAt: directory.path(name).path(percentEncoded: false))
            }
            directory.remove()
        }
        let locked = FileFlags.immutable.rawValue
        let file = try staging(for: directory.filePath("File"), quarantined: false)
        try await extract([("only.txt", [1, 2, 3])], into: file, metadata: EntryMetadata(flags: locked))
        #expect(try file.publishUnwrapped(as: directory.filePath("File")) == directory.filePath("only.txt"))
        #expect(stat(directory.path("only.txt")).map { $0.fileFlags & locked } == locked)
        let tree = try staging(for: directory.filePath("Tree"), quarantined: false)
        try withPath("Tree/inner") { try tree.makeDirectory($0) }
        try withPath("Tree") { try tree.finishDirectory($0, metadata: EntryMetadata(mode: 0o555, flags: locked)) }
        #expect(try tree.publishUnwrapped(as: directory.filePath("Tree")) == directory.filePath("Tree"))
        #expect(stat(directory.path("Tree")).map { ($0.fileFlags & locked, $0.st_mode & 0o7777) } ?? (0, 0) == (locked, 0o555))
        let folder = try staging(for: directory.filePath("Folder"), quarantined: false)
        try await Extraction.run(into: folder, source: ArraySource([[1], [2]])) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try planner.directory(EntryPath(), metadata: EntryMetadata(flags: locked))
            _ = try await planFile(&planner, "a", index: 0, size: 1)
            _ = try await planFile(&planner, "b", index: 1, size: 1)
        }
        #expect(try folder.publish(as: directory.filePath("Folder")) == directory.filePath("Folder"))
        #expect(stat(directory.path("Folder")).map { $0.fileFlags & locked } == locked)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).sorted() == ["Folder", "Tree", "only.txt"])
    }

    /// Publishing renames within the staging directory's parent: given another parent, it went there anyway and said it
    /// went to the other. Refused now; the same parent by another spelling is that parent.
    @Test func publishesOnlyBesideTheStagingDirectory() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try FileManager.default.createDirectory(at: directory.path("sub"), withIntermediateDirectories: false)
        for unwrapped in [false, true] {
            let staging = try staging(for: directory.filePath("Result"), quarantined: false)
            var writer = FileWriter(staging)
            for name in ["a", "b"] {
                try withPath(name) { try writer.writeFile($0, contents: ([1] as [UInt8]).span.bytes) }
            }
            #expect(throws: DiskError.self) {
                _ = unwrapped ? try staging.publishUnwrapped(as: directory.filePath("sub/Result")) : try staging.publish(as: directory.filePath("sub/Result"))
            }
            let published = unwrapped ? try staging.publishUnwrapped(as: directory.filePath("sub/../Result")) : try staging.publish(as: directory.filePath("sub/../Result"))
            #expect(published.lastComponent?.string == (unwrapped ? "Result 2" : "Result"))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path("sub").path).isEmpty)
    }

    /// Several items go in a folder named after the archive: 0700 and quarantined, as Archive Utility's.
    @Test func publishesSeveralItemsAsAFolder() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for expected in ["Archive", "Archive 2"] {
            let staging = try staging(for: directory.filePath("Archive"))
            var writer = FileWriter(staging)
            for name in ["a.txt", "b.txt"] {
                try withPath(name) { try writer.writeFile($0, contents: ([1] as [UInt8]).span.bytes) }
            }
            let published = try staging.publishUnwrapped(as: directory.filePath("Archive"))
            #expect(published == directory.filePath(expected))
            #expect(stat(directory.path(expected)).map { $0.st_mode & 0o7777 } == 0o700)
            #expect(extendedAttribute("com.apple.quarantine", of: directory.path(expected)) == kept(Self.quarantine.value, .extendedAttributes))
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path(expected).path).sorted() == ["a.txt", "b.txt"])
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).sorted() == ["Archive", "Archive 2"])
    }

    /// A client's reopened destination writes into the staging directory with its own options, keeps its caller's
    /// quarantine, and owns no staging: the caller publishes (or discards) what it wrote.
    @Test func reopenedDestinationsWriteIntoTheStagingDirectory() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let staging = try staging(for: directory.filePath("Archive"))
        var options = DestinationOptions()
        options.existingItems = .replace
        options.permissions = .exact
        options.quarantine = staging.options.quarantine
        let reopened = try staging.reopened(with: options)
        #expect(reopened.path == staging.path && reopened.options == options)
        var writer = FileWriter(reopened)
        for round in 0..<2 {
            // `.replace`: the second write replaces the first.
            try withPath("a.txt") { try writer.writeFile($0, contents: ([UInt8(round)] as [UInt8]).span.bytes, metadata: EntryMetadata(mode: 0o604)) }
        }
        try withPath("b.txt") { try writer.writeFile($0, contents: ([2] as [UInt8]).span.bytes) }
        // Not a staging destination: nothing to publish, and discarding only closes it (what it wrote stays).
        #expect(throws: DiskError.refused("publish: not a staging destination")) { _ = try reopened.publish(as: directory.filePath("Other")) }
        reopened.discard()
        #expect(reopened.root == -1 && staging.root >= 0)
        let published = try staging.publishUnwrapped(as: directory.filePath("Archive"))
        #expect(published == directory.filePath("Archive"))
        let item = try readItem(at: directory.path("Archive/a.txt"))
        #expect(item.contents == [1] && item.mode == 0o604)
        #expect(extendedAttribute("com.apple.quarantine", of: directory.path("Archive/b.txt")) == kept(Self.quarantine.value, .extendedAttributes))
        #expect(extendedAttribute("com.apple.quarantine", of: directory.path("Archive")) == kept(Self.quarantine.value, .extendedAttributes))
    }

    /// An archive with nothing in it still makes its (empty) folder, and a plain destination can't be published.
    @Test func publishesNothingAsAnEmptyFolder() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let staging = try staging(for: directory.filePath("Empty"), quarantined: false)
        #expect(try staging.publishUnwrapped(as: directory.filePath("Empty")) == directory.filePath("Empty"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path("Empty").path).isEmpty)
        let plain = try Destination(directory.filePath("plain"))
        defer { plain.close() }
        #expect(throws: DiskError.self) { _ = try plain.publishUnwrapped(as: directory.filePath("other")) }
    }

    /// An entry for the archive's root (`aa archive -d DIR` writes one) sets the staging directory's mode and times, so
    /// the published folder has them (Archive Utility's 0755 folders for such archives, against 0700 otherwise).
    @Test func aRootEntrySetsTheFoldersModeAndTimes() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.permissions = .exact
        let staging = try Destination.staging(for: directory.filePath("Archive"), options: options)
        let source = ArraySource([[1], [2]])
        let time = EntryTimes(modification: Timestamp(seconds: 1_600_000_000))
        _ = try await Extraction.run(into: staging, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            try withPath("") { path throws(DiskError) in _ = try planner.directory(path, metadata: EntryMetadata(mode: 0o755, times: time)) }
            _ = try await planFile(&planner, "one", index: 0, size: 1)
            _ = try await planFile(&planner, "two", index: 1, size: 1)
        }
        let published = try staging.publishUnwrapped(as: directory.filePath("Archive"))
        let info = try #require(stat(URL(filePath: published.string)))
        #expect(info.st_mode & 0o7777 == 0o755)
        #expect(info.modificationTimespec.tv_sec == 1_600_000_000)
    }

    /// AppleDouble's `com.apple.acl.text` becomes the blob the planner takes, and the file gets the ACL.
    @Test(.needs(.accessControlLists)) func setsAnACLFromItsText() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let text = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete\nuser:FFFFEEEE-DDDD-CCCC-BBBB-AAAA00000000:root:0:allow,file_inherit:read,write\n"
        let textBytes = Array(text.utf8), otherBytes = Array("not an acl".utf8)
        let parsed = AccessControlListBlob(text: textBytes.span.bytes), other = AccessControlListBlob(text: otherBytes.span.bytes)
        let blob = try #require(parsed)
        #expect(other == nil)
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = ArraySource([[1]])
        _ = try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            try withPath("d") { path throws(DiskError) in
                let token = try planner.directory(path, attachments: true)
                try planner.addAccessControlList(blob.bytes.span.bytes, to: token)
            }
            let file = try await planFile(&planner, "f", index: 0, size: 1, attachments: true)
            try planner.addAccessControlList(blob.bytes.span.bytes, to: file)
        }
        for name in ["out/f", "out/d"] {
            let read = try #require(accessControlListText(of: directory.path(name)), "\(name)")
            #expect(read.contains("everyone:12:deny:delete"), "\(name): \(read)")
            #expect(read.contains("root:0:allow,file_inherit:read,write"), "\(name): \(read)")
        }
    }
}

/// Taken names made unique as Archive Utility makes them, names that are dots and an extension included.
@Suite(.diskLifetimes) struct UniquingTests {
    /// `..gz` taken becomes `..gz 2`, not `. 2.gz` (its base would be `.`); `.zip` (no base) and `...gz` (base `..`)
    /// the same; `notes.txt` stays `notes 2.txt`. Through both publishing paths: the folder (`publish`) and one item
    /// moved out (`publishUnwrapped`).
    @Test(arguments: ["..gz", "...gz", ".zip", "notes.txt"])
    func takenNamesAreUniquedWhole(_ name: String) throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let expected = name == "notes.txt" ? "notes 2.txt" : "\(name) 2"
        for unwrapped in [false, true] {
            let folder = directory.path(unwrapped ? "items" : "folders")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let final = FilePath(folder.appending(path: name).path(percentEncoded: false))
            var published: [String] = []
            for round in 0..<2 {
                let staging = try Destination.staging(for: final)
                var writer = FileWriter(staging)
                try withPath(unwrapped ? name : "inside") { try writer.writeFile($0, contents: ([UInt8(round)] as [UInt8]).span.bytes) }
                let place = unwrapped ? try staging.publishUnwrapped(as: final) : try staging.publish(as: final)
                published.append(place.lastComponent?.string ?? "")
            }
            #expect(published == [name, expected], "\(unwrapped ? "unwrapped" : "folder"): \(published)")
        }
    }
}

/// Publishing on every volume type, images made with `hdiutil`.
@Suite(.bulk, .diskLifetimes) struct PublishBulkTests {
    /// A single item named with a non-ASCII character, composed and decomposed, is moved out on every volume: FAT lists
    /// a composed name decomposed but renames it only through the composed spelling (step 7's matrix found 7z's `é.txt`
    /// failing there).
    @Test(.needs(.diskImages), .timeLimit(.minutes(1)), arguments: TestVolume.FileSystem.allCases)
    func movesOutANonASCIIItem(_ fileSystem: TestVolume.FileSystem) throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let volume = try TestVolume(fileSystem, in: directory.url)
        defer { volume.remove() }
        let final = FilePath(volume.path("Archive").path(percentEncoded: false))
        // Each spelling twice: the second of each is a taken name (`EEXIST` first, then `NAME 2` through the spelling
        // that renames: FAT renames only through the one that made the item).
        for (round, name) in ["\u{E9}.txt", "\u{E9}.txt", "e\u{301}.txt", "e\u{301}.txt"].enumerated() {
            let staging = try Destination.staging(for: final)
            var writer = FileWriter(staging)
            try withPath(name) { try writer.writeFile($0, contents: ([UInt8(round)] as [UInt8]).span.bytes, metadata: EntryMetadata(mode: 0o644)) }
            let published = try staging.publishUnwrapped(as: final)
            let item = try #require(published.lastComponent?.string, "\(fileSystem): \(published)")
            // The volume decides whether the second is `é 2.txt` (one name) or `é.txt` (two).
            #expect(item.decomposedStringWithCanonicalMapping.hasPrefix("e\u{301}"), "\(fileSystem): \(item)")
            #expect(try readItem(at: URL(filePath: published.string)).contents == [UInt8(round)], "\(fileSystem): \(item)")
        }
    }
}
