import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// What a review of these tests found wrong in Disk (2027-01-01), each a case that failed.
@Suite(.diskLifetimes) struct HardCaseTests {
    /// A file far down in folders the archive doesn't list (an entry of 1,000 bytes: any archive can name one). Making each folder's parent first
    /// went as deep as the path, past the 512 KB stack of the task's thread.
    @Test(arguments: [1, 2, 100, 500]) func aFileFarDown(_ levels: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let path = String(repeating: "a/", count: levels) + "f"
        let report = try await Extraction.run(into: destination, source: ArraySource([[1]])) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try await planFile(&planner, path, index: 0, size: 1)
        }
        #expect(report.files == 1)
    }

    /// A source may end with an empty write (a decoder's last call that gives nothing), whatever the file's size: whole, gathered, or streamed.
    @Test(arguments: [0, 100, 2_000_000]) func anEmptyWriteAtTheEnd(_ count: Int) async throws {
        final class Source: ContentSource, Sendable {
            let bytes: [UInt8]
            init(_ bytes: [UInt8]) { self.bytes = bytes }
            func write(_: Int, to output: inout FileOutput) async throws(EntryError<Never>) {
                let bytes = bytes
                do throws(DiskError) {
                    for range in [0..<(bytes.count / 2), (bytes.count / 2)..<bytes.count, bytes.count..<bytes.count] {
                        try await output.write(bytes.span.bytes.extracting(range))
                    }
                } catch { throw .disk(error) }
            }

            func release(_: Int) {}
        }
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let report = try await Extraction.run(into: destination, source: Source([UInt8](repeating: 1, count: count))) { (planner: inout Planner<Source>) throws(DiskError) in
            _ = try await planFile(&planner, "f", index: 0, size: count)
        }
        #expect(report.files == 1)
    }
}

extension HardCaseTests {
    /// A folder that's locked (`UF_IMMUTABLE`) and closed to its owner (mode 0) is discarded with the staging directory it's in: it can't be opened
    /// to clear its flag, nor its mode changed while it has it.
    @Test(arguments: [(UInt16(0o000), false), (0o755, true), (0o000, true)]) func aLockedAndClosedFolderIsDiscarded(_ mode: UInt16, _ isLocked: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let staging = try Destination.staging(for: directory.filePath("Archive"))
        _ = try await Extraction.run(into: staging, source: ArraySource([[1]])) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            try withPath("folder") { path throws(DiskError) in _ = try planner.directory(path, metadata: EntryMetadata(mode: mode, flags: isLocked ? FileFlags.immutable.rawValue : 0)) }
            _ = try await planFile(&planner, "folder/file", index: 0, size: 1)
        }
        await staging.discard()?.wait()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path(percentEncoded: false)).isEmpty)
    }

    /// An entry that fails without stopping the rest takes the attributes that follow it, and nothing comes of them: a source that adds them
    /// needn't ask how the entry did.
    @Test(.needs(.extendedAttributes)) func attributesOfAFailedEntry() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try FileManager.default.createDirectory(at: directory.path("out"), withIntermediateDirectories: true)
        try Data("there".utf8).write(to: directory.path("out/way"))
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let blob = WriterAttributeTests.blob([("com.example.note", [1, 2, 3])])
        let report = try await Extraction.run(into: destination, source: ArraySource([[1]]), settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            // Both beneath a file that's in their way.
            let folder = try withPath("way/folder") { path throws(DiskError) in try planner.directory(path, attachments: true) }
            try planner.addExtendedAttributes(blob.span.bytes, to: folder)
            let link = try withPath("way/link") { path throws(DiskError) in try planner.symbolicLink(path, target: Array("x".utf8).span.bytes, attachments: true) }
            try planner.addExtendedAttributes(blob.span.bytes, to: link)
            _ = try await planFile(&planner, "after", index: 0, size: 1)
        }
        #expect(report.failures.count == 2, "\(report.failures)")
        #expect(report.files == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path("out").path(percentEncoded: false)).sorted() == ["after", "way"])
    }
}
