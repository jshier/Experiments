import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// The times an archive has for its entries: given to everything that's extracted, or to nothing (`restoresTimestamps`).
@Suite(.diskLifetimes) struct RestoredTimesTests {
    /// A file of each kind of writing, and everything that isn't a file, all dated in 2001.
    @Test(arguments: [true, false])
    func everythingOrNothingIsDated(_ restores: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let then = Timestamp(seconds: 1_000_000_000)
        let metadata = EntryMetadata(mode: 0o644, times: EntryTimes(modification: then, creation: then)), folder = EntryMetadata(mode: 0o755, times: metadata.times)
        let files = [testBytes(300, seed: 1, compressible: true), testBytes(60_000, seed: 2, compressible: true), testBytes(1_300_000, seed: 3, compressible: false)]
        let large = testBytes(900_000, seed: 4, compressible: true)
        let source = ArraySource(files, pieces: [Array(large[..<500_000]), Array(large[500_000...])])
        var settings = ExtractionSettings()
        settings.restoresTimestamps = restores
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        // Times are whole seconds here and there: a second's room.
        let started = Date().timeIntervalSince1970 - 1
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            try withPath("d") { path throws(DiskError) in _ = try planner.directory(path, metadata: folder) }
            try withPath("d/empty") { path throws(DiskError) in _ = try planner.directory(path, metadata: folder) }
            _ = try await planFile(&planner, "d/plain", index: 0, size: files[0].count, metadata: metadata)
            _ = try await planFile(&planner, "d/compressed", index: 1, size: files[1].count, metadata: metadata, storage: .compressed(.compressing(.lzbitmap)))
            let token = try await planFile(&planner, "d/streamed", index: 2, size: files[2].count, metadata: metadata, hardLinked: true)
            let pieces = try await withPathAsync("d/pieces") { path async throws(DiskError) in
                try await planner.beginLargeFile(path, size: large.count, metadata: metadata, first: large.span.bytes, minimumPieceSize: 400_000)
            }
            try await planner.piece(-1, of: pieces, at: 0, count: 500_000)
            try await planner.piece(-2, of: pieces, at: 500_000, count: 400_000)
            try withPath("d/link") { path throws(DiskError) in _ = try planner.symbolicLink(path, target: Array("plain".utf8).span.bytes, metadata: metadata) }
            try withPath("d/hard") { path throws(DiskError) in try planner.hardLink(path, to: token) }
            try withPath("d/copy") { path throws(DiskError) in try planner.fileCopy(path, of: token, metadata: metadata) }
            try withPath("d/fifo") { path throws(DiskError) in try planner.specialFile(path, .fifo, metadata: metadata) }
        }
        #expect(report.failures.isEmpty, "\(report.failures)")
        for name in ["d", "d/empty", "d/plain", "d/compressed", "d/streamed", "d/pieces", "d/link", "d/hard", "d/copy", "d/fifo"] {
            var info = stat()
            try #require(lstat(directory.path("out/\(name)").path, &info) == 0, "\(name)")
            if restores {
                #expect(info.st_mtimespec.tv_sec == 1_000_000_000, "\(name)")
            } else {
                #expect(Double(info.st_mtimespec.tv_sec) >= started, "\(name): \(info.st_mtimespec.tv_sec)")
            }
        }
        // Nothing else depends on it.
        #expect(try readItem(at: directory.path("out/d/plain")).contents == files[0])
        #expect(try readItem(at: directory.path("out/d/pieces")).contents == large)
        #expect(try readItem(at: directory.path("out/d/compressed")).mode & 0o777 == 0o644 & ~Int(Umask.current))
    }

    /// What was at an entry's path before the extraction: in a folder that was there, in one the extraction made, and with components
    /// stripped.
    @Test(arguments: [0, 1])
    func itemsFromBefore(_ stripped: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try FileManager.default.createDirectory(at: directory.path("out/old"), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: directory.path("out/old/there"))
        try FileManager.default.createSymbolicLink(at: directory.path("out/way"), withDestinationURL: directory.path("out/old"))
        let prefix = stripped == 1 ? "top/" : ""
        var settings = ExtractionSettings()
        settings.strippedComponents = stripped
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = ArraySource([[7]])
        _ = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            func existing(_ path: String) throws(DiskError) -> Destination.ExistingItem? {
                try withPath(prefix + path) { path throws(DiskError) in try planner.existingItem(at: path) }
            }
            #expect(try existing("old/there")?.size == 3)
            #expect(try existing("old/there")?.kind == .file)
            #expect(try existing("old")?.kind == .directory)
            #expect(try existing("old/missing") == nil)
            #expect(try existing("new/a") == nil)
            try withPath(prefix + "new") { path throws(DiskError) in _ = try planner.directory(path) }
            try withPath(prefix + "old") { path throws(DiskError) in _ = try planner.directory(path) }
            _ = try await planFile(&planner, prefix + "new/a", index: 0, size: 1)
            #expect(try existing("new/a") == nil)
            #expect(try existing("new/b") == nil)
            // The archive lists the folder too, but it isn't the extraction's.
            #expect(try existing("old/there")?.size == 3)
            #expect(throws: DiskError.self) { _ = try existing("way/there") }
            if stripped == 1 { #expect(try withPath("top") { path throws(DiskError) in try planner.existingItem(at: path) } == nil) }
        }
    }
}
