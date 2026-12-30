import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeArchives
import System
import Testing

/// `ArchiveExpansion.stage`: an extraction left where it was staged; and what decoding one entry takes.
@Suite(.diskLifetimes) struct StagedExpansionTests {
    @Test func `what's staged stays in the folder asked for until it's discarded`() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let source = directory.url.appending(path: "source")
        try FileManager.default.createDirectory(at: source.appending(path: "a"), withIntermediateDirectories: true)
        try Data("one\n".utf8).write(to: source.appending(path: "a/one.txt"))
        try Data("two\n".utf8).write(to: source.appending(path: "two.txt"))
        let archive = directory.url.appending(path: "Tree.tar")
        try ExternalTool.run("/usr/bin/tar", ["-c", "-f", archive.path, "a", "two.txt"], in: source)
        let folder = directory.url.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let staged = try await ArchiveExpansion.stage(FilePath(archive.path), in: FilePath(folder.path))
        let path = staged.directory.path
        #expect(path.removingLastComponent() == FilePath(folder.path))
        #expect(path.lastComponent?.string.hasPrefix(".") == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: path.string).sorted() == ["a", "two.txt"])
        #expect(staged.summary.entries == 3)

        await staged.directory.discard()?.wait()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).sorted() == ["Tree.tar", "elsewhere", "source"])
    }

    /// StuffIt X's files share streams, and the older formats' don't.
    @Test func `how StuffIt archives are decoded`() async throws {
        for (name, groups) in [("archive.org-misc/BirdFluWAVE.sitx", DecodingGroups.stream), ("archive.org-mg-icons/dilbert_icons.sit", .alone)] {
            let archive = try Archive.open(FilePath(TestData.file(set: "stuffit-samples", name: name).path(percentEncoded: false)))
            defer { archive.close() }
            _ = try await archive.catalog()
            #expect(archive.decodingGroups == groups, "\(name)")
        }
    }

    @Test func `bytes decoded for an entry`() {
        let sizes = [5, 0, 7, 11]
        #expect(DecodingGroups.alone.decodedByteCounts(sizes: sizes) == sizes)
        #expect(DecodingGroups.stream.decodedByteCounts(sizes: sizes) == [5, 5, 12, 23])
        #expect(DecodingGroups.groups([1, 1, 2, 1]).decodedByteCounts(sizes: sizes) == [5, 5, 7, 16])
        // Sizes are the archive's word: they add up to no more than there can be.
        #expect(DecodingGroups.stream.decodedByteCounts(sizes: [.max, 1]) == [.max, .max])
    }
}
