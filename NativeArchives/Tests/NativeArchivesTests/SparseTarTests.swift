import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import Testing

/// Sparse files in a tar through the archive layer: listed at their size, read with their holes as zeros, by themselves
/// and through a hard link.
@Suite(.diskLifetimes) struct SparseTarTests {
    /// `big`: a file of 40 MiB with 5 bytes in the middle and 3 at the end, and `same`, a hard link to it, as the system's
    /// `tar` archives them (the holes are larger than APFS fills).
    static func archive(in directory: TemporaryDirectory) throws -> Archive {
        let source = directory.path("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let file = source.appending(path: "big")
        #expect(FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        try handle.seek(toOffset: 20 << 20)
        try handle.write(contentsOf: Data("first".utf8))
        try handle.seek(toOffset: (40 << 20) - 3)
        try handle.write(contentsOf: Data("end".utf8))
        try handle.close()
        try FileManager.default.linkItem(at: file, to: source.appending(path: "same"))
        let path = directory.path("sparse.tar").path(percentEncoded: false)
        // macOS's `tar` looks for holes unasked; Linux's is GNU's.
        #if canImport(Darwin)
        let flags = "-cf"
        #else
        let flags = "-cSf"
        #endif
        try ExternalTool.run(#require(ExternalTool.systemTool("tar")), [flags, path, "big", "same"], in: source, environment: ExternalTool.withoutMacMetadata)
        let size = try #require(FileManager.default.attributesOfItem(atPath: path)[.size] as? Int)
        #expect(size < 1 << 20)
        return try Archive.open(FilePath(path))
    }

    @Test(.systemTools("tar"), .needs(.sparseFiles), .needs(.hardLinks)) func readAndExtracted() async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTar", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try Self.archive(in: directory)
        defer { archive.close() }
        let catalog = try await archive.catalog()
        #expect(catalog.map(\.size) == [40 << 20, 0])
        #expect(try await archive.verify().isEmpty)
        for name in ["big", "same"] {
            for (range, expected) in [((20 << 20) - 2..<(20 << 20) + 6, "\0\0first\0"), ((40 << 20) - 4..<Int.max, "\0end"), (0..<3, "\0\0\0")] {
                var recorder = ContentsLinkRegressionTests.Recorder()
                _ = try await archive.read(ContentRequest(.selection(EntrySelection([name])), range: range), into: &recorder)
                #expect(recorder.events.map(\.bytes) == [Array(expected.utf8)], "\(name), \(range)")
            }
        }
        let original = try Data(contentsOf: directory.path("source/big"))
        var recorder = ContentsLinkRegressionTests.Recorder()
        _ = try await archive.read(ContentRequest(.selection(EntrySelection(["same"]))), into: &recorder)
        let same = recorder.events.map(\.bytes) == [Array(original)]
        #expect(same)

        let out = directory.path("out")
        let destination = try Destination(FilePath(out.path(percentEncoded: false)))
        defer { destination.close() }
        let progress = ExtractionProgress()
        var options = ArchiveOptions()
        options.disk.progress = progress
        let summary = try await archive.extract(into: destination, options: options)
        #expect(summary.fileBytes == 40 << 20 && progress.fractionCompleted == 1 && progress.bytes < 1 << 20)
        let extracted = try Data(contentsOf: out.appending(path: "same")) == original
        #expect(extracted)
        #expect(try #require(flushedByteCount(ofFileAt: out.appending(path: "big").path(percentEncoded: false))) <= 65_536)
    }
}
