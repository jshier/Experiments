import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeArchives
import NativeZip
import Testing

/// A ZIP's symbolic link whose target can't be read (its CRC wrong, cut short, encrypted with another password): listed
/// as a link without a target, followed nowhere, and read with its error.
@Suite(.diskLifetimes) struct UnreadableLinkTests {
    /// What's wrong with the link `a` in ``archive(_:in:)``.
    enum Damage: CaseIterable {
        /// A target of the same length its CRC doesn't match: another path the archive has.
        case wrongCRC
        /// A recorded size larger than the data.
        case cutShort
        /// Encrypted, with a password that isn't the one given.
        case wrongPassword
    }

    /// `e`, `a` → `x` (damaged), `x/f`, `y/f`, `z`.
    static func archive(_ damage: Damage?, in directory: TemporaryDirectory) throws -> Archive {
        let url = directory.url.appending(path: "T.zip")
        let path = FilePath(url.path(percentEncoded: false))
        guard damage != .wrongPassword else {
            let source = directory.url.appending(path: "source")
            for folder in ["x", "y"] {
                try FileManager.default.createDirectory(at: source.appending(path: folder), withIntermediateDirectories: true)
                try Data(folder.utf8).write(to: source.appending(path: "\(folder)/f"))
            }
            for file in ["e", "z"] {
                try Data(file.utf8).write(to: source.appending(path: file))
            }
            try FileManager.default.createSymbolicLink(atPath: source.appending(path: "a").path, withDestinationPath: "x")
            let zip = try #require(ExternalTool.systemTool("zip"))
            // Entries may have different passwords, and opening the archive checks the first encrypted one's.
            try ExternalTool.run(zip, ["-q", "-P", "guess", path.string, "e"], in: source)
            try ExternalTool.run(zip, ["-q", "-y", "-P", "sesame", path.string, "a"], in: source)
            try ExternalTool.run(zip, ["-q", path.string, "x/f", "y/f", "z"], in: source)
            #expect(try ZipArchive(path: path).entries.map { $0.isEncrypted && $0.kind == .symlink } == [false, true, false, false, false])
            return try Archive.open(path, credentials: ArchiveCredentials(values: [.password: "guess"]))
        }
        var bytes = ContentsLinkRegressionTests.zip([.file("e", "e"), .link("a", "x"), .file("x/f", "x"), .file("y/f", "y"), .file("z", "z")])
        // The link is second: its local entry after `e`'s (a 30-byte header, a name, and a byte), and its directory entry.
        let local = 32, data = local + 31, central = bytes.count - 22 - (46 * 4 + 1 + 3 + 3 + 1)
        #expect(bytes[data] == UInt8(ascii: "x") && Array(bytes[central..<(central + 4)]) == [0x50, 0x4B, 1, 2])
        switch damage {
        case .wrongCRC: bytes[data] = UInt8(ascii: "y")
        case .cutShort:
            bytes[local + 22] = 9
            bytes[central + 24] = 9
        case .wrongPassword, nil: break
        }
        try Data(bytes).write(to: url)
        return try Archive.open(path)
    }

    @Test(.systemTools("zip"), arguments: Damage.allCases) func isALinkWithoutATarget(_ damage: Damage) async throws {
        let directory = try TemporaryDirectory(prefix: "UnreadableLink", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try Self.archive(damage, in: directory)
        defer { archive.close() }
        // The listing goes on past it.
        let catalog = try await archive.catalog()
        #expect(catalog.map(\.path.description) == ["e", "a", "x/f", "y/f", "z"])
        #expect(catalog[1].kind == .symbolicLink)
        #expect(catalog[1].linkTarget == nil, "\(String(describing: catalog[1].linkTarget))")
        #expect(LinkResolver(catalog).target(ofLink: 1) == nil)

        // Read, followed or not, it gives its error, and never another entry's contents.
        for followsLinks in [true, false] {
            var recorder = ContentsLinkRegressionTests.Recorder()
            let outcome: String
            do {
                let request = ContentRequest(.selection(EntrySelection(["a"])), followsLinks: followsLinks)
                let result = try await archive.read(request, into: &recorder)
                #expect(result.unmatched.isEmpty)
                outcome = recorder.events.first?.check ?? "nothing given"
            } catch {
                outcome = "failed \(error)"
            }
            #expect(outcome.hasPrefix("failed"), "follows \(followsLinks): \(outcome)")
            #expect(recorder.events.allSatisfy { $0.path == "a" }, "\(recorder.events)")
        }

        // A path through it names nothing.
        let (through, missing) = try await ContentsLinkRegressionTests.read(archive, ["a/f"])
        #expect(through.events.isEmpty, "\(through.events)")
        #expect(missing.unmatched.map(\.selector.description) == ["a/f"])

        // Nor does it for an extraction, which says so and extracts the rest.
        let out = directory.path("out")
        var options = ArchiveOptions()
        options.selection = EntrySelection(["a/f", "z"])
        let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
        #expect(summary.unmatched.map(\.selector.description) == ["a/f"])
        #expect(summary.unmatched.first?.storedPath == nil, "\(summary.unmatched)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path) == ["z"])
    }

    /// The link's bytes, read for its error, are among those expected: progress ends at its total at most.
    @Test(arguments: [Damage.wrongCRC, .cutShort]) func isInTheProgressTotal(_ damage: Damage) async throws {
        let directory = try TemporaryDirectory(prefix: "UnreadableLink", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try Self.archive(damage, in: directory)
        defer { archive.close() }
        var options = ContentOptions()
        let progress = ExtractionProgress()
        options.progress = progress
        var recorder = ContentsLinkRegressionTests.Recorder()
        try await archive.read(ContentRequest(.selection(.all)), options: options, into: &recorder)
        // Four files of a byte each, and the target's size as recorded.
        #expect(progress.expectedBytes == (damage == .wrongCRC ? 5 : 13))
        #expect(progress.bytes <= progress.expectedBytes, "\(progress.bytes) of \(progress.expectedBytes) bytes")
        #expect(progress.entries == progress.expectedEntries)
    }

    /// The same archive undamaged: the link is followed.
    @Test func isFollowedWhenItCanBeRead() async throws {
        let directory = try TemporaryDirectory(prefix: "UnreadableLink", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try Self.archive(nil, in: directory)
        defer { archive.close() }
        #expect(try await archive.catalog()[1].linkTarget?.description == "x")
        let (recorder, result) = try await ContentsLinkRegressionTests.read(archive, ["a/f"])
        #expect(recorder.bytes(of: "x/f") == [Array("x".utf8)] && result.unmatched.isEmpty)
    }
}
