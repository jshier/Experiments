import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// Re-rooted extraction (``ExtractionSettings/strippedComponents``): items deep in an archive come out beside it, as
/// Finder extracts a selection, published by the top-level names counted after stripping.
@Suite(.diskLifetimes, .timeLimit(.minutes(1))) struct StripTests {
    /// What landed beside the archive: the published item's name, the report, and every path in the directory.
    struct Expanded {
        var published: String
        var report: ExtractionReport<DecodingFailure>
        var tree: [String: TreeItem]
    }

    /// Extracts `steps` into a staging directory for `Archive` in `directory`, stripping `strip` components, and
    /// publishes it unwrapped.
    func expand(_ steps: [Step], files: [[UInt8]], strip: Int, in directory: TemporaryDirectory) async throws -> Expanded {
        let final = directory.filePath("Archive")
        let staging = try Destination.staging(for: final, options: DestinationOptions())
        var settings = duplicateSettings(.keepLast, stops: true)
        settings.strippedComponents = strip
        let report = try await extract(steps, source: GatedSource(files), into: staging, settings: settings)
        let published = try staging.publishUnwrapped(as: final, topLevel: report.topLevelNames)
        let tree = try readTree(directory.url, including: [.contents, .attributes, .hardLinks])
        return Expanded(published: published.lastComponent?.string ?? "", report: report, tree: tree)
    }

    @Test func strippedStartDropsLeadingComponents() {
        func start(_ path: String, _ components: Int) -> Int? {
            EntryPath.strippedStart(of: Array(path.utf8).span.bytes, components: components)
        }
        #expect(start("a/b/c", 0) == 0 && start("a/b/c", 1) == 2 && start("a/b/c", 2) == 4)
        #expect(start("a/b/c", 3) == nil && start("a/b/c", 4) == nil && start("", 0) == nil && start("", 1) == nil)
        #expect(start("abc", 1) == nil && start("abc", -1) == 0)
    }

    /// One deep file: it comes out as itself, its folders skipped (not made, not failures).
    @Test func deepSingleFilePublishesItself() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let steps: [Step] = [
            .directory("a", mode: 0o755), .directory("a/b", mode: 0o755), .directory("a/b/c", mode: 0o755), .file("a/b/c/file.txt", 0),
        ]
        let result = try await expand(steps, files: [Array("deep".utf8)], strip: 3, in: directory)
        #expect(result.published == "file.txt")
        #expect(result.report.topLevelNames.isSingle && result.report.topLevelNames.first == Array("file.txt".utf8))
        #expect(Set(result.tree.keys) == ["file.txt"])
        #expect(result.tree["file.txt"]?.contents == Array("deep".utf8))
        #expect(result.report.files == 1 && result.report.directories == 0 && result.report.failures.isEmpty && result.report.skipped == 0)
    }

    /// Two items across folders: a folder named for the archive, holding them re-rooted at their common parent.
    @Test func itemsAcrossFoldersComeOutInAFolder() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let steps: [Step] = [.directory("a", mode: 0o755), .directory("a/b", mode: 0o755), .file("a/b/x", 0), .file("a/b/y/z", 1)]
        let result = try await expand(steps, files: [Array("x".utf8), Array("z".utf8)], strip: 2, in: directory)
        #expect(result.published == "Archive")
        #expect(Set(result.tree.keys) == ["Archive", "Archive/x", "Archive/y", "Archive/y/z"])
        #expect(result.tree["Archive/y/z"]?.contents == Array("z".utf8))
    }

    /// A selected folder: published as itself, with its contents.
    @Test func selectedFolderPublishesItself() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let steps: [Step] = [
            .directory("a", mode: 0o755), .directory("a/b", mode: 0o755), .directory("a/b/folder", mode: 0o750),
            .file("a/b/folder/f1", 0), .directory("a/b/folder/sub", mode: 0o755), .file("a/b/folder/sub/f2", 1),
        ]
        let result = try await expand(steps, files: [Array("1".utf8), Array("2".utf8)], strip: 2, in: directory)
        #expect(result.published == "folder")
        #expect(Set(result.tree.keys) == ["folder", "folder/f1", "folder/sub", "folder/sub/f2"])
        #expect(result.tree["folder"]?.mode == 0o750)
    }

    /// Hard links inside the selection, by token and by path: their targets are stripped as the entries are. A file
    /// stripped to nothing that a selected link names is still written (hidden) for the link, and the hidden copy goes.
    @Test func hardLinksInsideAStrippedSelection() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let steps: [Step] = [
            .file("a/b/data", 0, hardLinked: true), .hardLink("a/b/link", to: 0), .hardLinkPath("a/b/byPath", target: "a/b/data"),
            .file("a/out", 1, hardLinked: true), .hardLink("a/b/fromOut", to: 3),
        ]
        let result = try await expand(steps, files: [Array("data".utf8), Array("out".utf8)], strip: 2, in: directory)
        #expect(result.published == "Archive")
        #expect(Set(result.tree.keys) == ["Archive", "Archive/data", "Archive/link", "Archive/byPath", "Archive/fromOut"])
        #expect(result.tree["Archive/data"]?.hardLinks == ["Archive/byPath", "Archive/data", "Archive/link"])
        #expect(result.tree["Archive/fromOut"]?.contents == Array("out".utf8))
        #expect(result.report.failures.isEmpty)
        #expect(noProbeLeft(directory.url))
    }

    /// An AppleDouble `._file`'s attributes (attachments by path) follow their file's stripped path; one for a folder
    /// stripped away goes nowhere.
    @Test func appleDoubleAttachmentsFollowTheirStrippedFile() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let steps: [Step] = [
            .directory("a", mode: 0o755), .file("a/b/file", 0), .attachments("a/b/file", attribute: Array("v".utf8)),
            .attachments("a/b", attribute: Array("gone".utf8)),
        ]
        let result = try await expand(steps, files: [Array("f".utf8)], strip: 2, in: directory)
        #expect(result.published == "file")
        #expect(Set(result.tree.keys) == ["file"])
        #expect(result.tree["file"]?.attributes?["com.example.t"] == kept(Array("v".utf8), .extendedAttributes))
    }

    /// A symbolic link's target is left as stored: a relative one stays relative.
    @Test func symbolicLinkTargetStaysAsStored() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let steps: [Step] = [.file("a/b/c/x", 0), .link("a/b/c/l", target: "x"), .link("a/b/up", target: "../b/c/x")]
        let result = try await expand(steps, files: [Array("x".utf8)], strip: 2, in: directory)
        #expect(result.published == "Archive")
        #expect(result.tree["Archive/c/l"]?.linkTarget == "x" && result.tree["Archive/up"]?.linkTarget == "../b/c/x")
    }

    /// An entry no deeper than the strip is skipped, the rest extracted.
    @Test func entryShallowerThanTheStripIsSkipped() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let steps: [Step] = [.file("a/short", 0), .link("a/l", target: "x"), .file("a/b/c/long", 1), .device(Array("a/dev".utf8))]
        let result = try await expand(steps, files: [Array("s".utf8), Array("l".utf8)], strip: 2, in: directory)
        #expect(result.published == "c")
        #expect(Set(result.tree.keys) == ["c", "c/long"])
        #expect(result.report.files == 1 && result.report.symbolicLinks == 0 && result.report.failures.isEmpty)
    }

    /// Of every kind of entry, those with nothing left of their paths are passed over, done in the progress, what was given for them given
    /// back; an entry that other names need is still there for them.
    @Test func everyKindOfEntryStrippedAway() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let large = SampleTree.runs(150_000), progress = ExtractionProgress(), attribute = WriterAttributeTests.blobs[0]
        let source = ArraySource([[1], [2, 3]], pieces: [large, large])
        var settings = ExtractionSettings()
        settings.strippedComponents = 2
        settings.progress = progress
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try await planFile(&planner, "a/small", index: 0, size: 1)
            try withPath("a/other") { path throws(DiskError) in try planner.specialFile(path, .fifo) }
            try withPath("a/b/kept") { file throws(DiskError) in
                try withPath("a/other") { path throws(DiskError) in try planner.hardLink(path, toPath: file) }
                try withPath("a/other") { path throws(DiskError) in try planner.fileCopy(path, ofPath: file) }
            }
            for (number, name) in ["a/large", "a/b/large"].enumerated() {
                let file = try await withPathAsync(name) { path async throws(DiskError) in
                    try await planner.beginLargeFile(path, size: large.count, first: RawSpan(), minimumPieceSize: large.count, attachments: true, hardLinked: number == 1)
                }
                try planner.addExtendedAttributes(attribute.span.bytes, to: file.entry)
                try await planner.piece(-1 - number, of: file, at: 0, count: large.count)
            }
            _ = try await planFile(&planner, "a/b/kept", index: 1, size: 2)
        }
        #expect(report.failures.isEmpty && report.files == 2 && report.hardLinks == 0 && report.specialFiles == 0, "\(report)")
        #expect(source.releaseCount == 4 && progress.entries == 7 && progress.bytes == 3 + 2 * large.count, "\(source.releaseCount), \(progress.read())")
        #expect(try readTree(directory.path("out")).mapValues(\.contents) == ["large": large, "kept": [2, 3]])
    }

    /// No stripping: as before.
    @Test func noStripLeavesPaths() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let steps: [Step] = [.file("a/b/x", 0), .file("a/b/y/z", 1)]
        let result = try await expand(steps, files: [Array("x".utf8), Array("z".utf8)], strip: 0, in: directory)
        #expect(result.published == "a")
        #expect(Set(result.tree.keys) == ["a", "a/b", "a/b/x", "a/b/y", "a/b/y/z"])
    }
}
