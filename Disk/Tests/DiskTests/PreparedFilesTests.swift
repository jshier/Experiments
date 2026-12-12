import BytesTestSupport
import Darwin
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// Small whole files prepared by a writer and made together on a file system lane (`PreparedFiles`): each one's
/// failure is its own, a later job that waits for one doesn't wait forever, and large files' turns go on around them.
@Suite(.diskLifetimes) struct PreparedFilesTests {
    /// Small files, some at paths something is at already (made with `O_EXCL`: they fail) and some whose source fails
    /// after its last write (never made): each failure names its own entry and tag, and every other file is made.
    @Test(arguments: [1, 4])
    func failuresInABatchAreTheirOwn(_ writers: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let entries = (0..<40).map { ("d/f\($0)", testBytes(100 + $0 * 61, seed: UInt64($0), compressible: $0 % 3 != 0)) }
        let taken: Set = [7, 23], failing: Set = [11, 30]
        try FileManager.default.createDirectory(at: directory.path("out/d"), withIntermediateDirectories: true)
        for index in taken {
            try Data([9]).write(to: directory.path("out/d/f\(index)"))
        }
        var settings = ExtractionSettings()
        settings.writers = writers
        settings.stopsOnFirstFailure = false
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = ArraySource(entries.map(\.1), failingAfterWriting: failing)
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for (index, entry) in entries.enumerated() {
                _ = try await planFile(&planner, entry.0, index: index, size: entry.1.count, storage: .compressed(.appleArchive), tag: 1_000 + index)
            }
        }
        let failed = Dictionary(uniqueKeysWithValues: report.failures.map { ($0.tag, $0) })
        #expect(Set(failed.keys) == Set(taken.union(failing).map { 1_000 + $0 }), "\(report.failures)")
        for index in taken {
            #expect(failed[1_000 + index]?.path == "d/f\(index)")
            #expect(failed[1_000 + index]?.error == .disk(.exists("d/f\(index)")))
            #expect(try readItem(at: directory.path("out/d/f\(index)")).contents == [9])
        }
        for index in failing {
            #expect(failed[1_000 + index]?.path == "d/f\(index)")
            #expect(failed[1_000 + index]?.error == .source(DecodingFailure(file: index)))
            #expect(!FileManager.default.fileExists(atPath: directory.path("out/d/f\(index)").path))
        }
        #expect(report.files == entries.count - taken.count - failing.count && source.releaseCount == entries.count)
        for (index, entry) in entries.enumerated() where !taken.contains(index) && !failing.contains(index) {
            #expect(try readItem(at: directory.path("out/\(entry.0)")).contents == entry.1, "\(entry.0)")
        }
    }

    /// A later entry at a small file's path (`.keepLast`) waits for the earlier one to be made; the writer holding it
    /// prepared makes it before taking a job that may wait (with one writer, it waited for itself). A hard link to a
    /// prepared file links the file made.
    @Test(.timeLimit(.minutes(1)), arguments: [1, 3])
    func laterEntriesWaitForPreparedOnes(_ writers: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var files = [testBytes(500, seed: 1, compressible: true), testBytes(700, seed: 2, compressible: true)]
        files += (0..<30).map { testBytes(200 + $0, seed: UInt64(10 + $0), compressible: $0 % 2 == 0) }
        var settings = ExtractionSettings()
        settings.writers = writers
        settings.duplicates = .keepLast
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = ArraySource(files)
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try await planFile(&planner, "x", index: 0, size: files[0].count, storage: .compressed(.appleArchive))
            var linked: EntryToken?
            for index in 2..<files.count {
                let token = try await planFile(&planner, "f\(index)", index: index, size: files[index].count, hardLinked: index == 5)
                if index == 5 { linked = token }
                // Soon after the first, before its writer has prepared as many as it keeps.
                if index == 4 { _ = try await planFile(&planner, "x", index: 1, size: files[1].count, storage: .compressed(.appleArchive)) }
            }
            if let linked { try withPath("link") { path throws(DiskError) in try planner.hardLink(path, to: linked) } }
        }
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(source.releaseCount == files.count)
        #expect(try readItem(at: directory.path("out/x")).contents == files[1])
        for index in 2..<files.count {
            #expect(try readItem(at: directory.path("out/f\(index)")).contents == files[index])
        }
        #expect(try readItem(at: directory.path("out/link")).contents == files[5])
    }

    /// Small files before, between, and after a large file's pieces: a writer holding prepared files makes them before
    /// a piece (whose turn may wait for another writer), and every piece's turn passes on.
    @Test(.timeLimit(.minutes(1)), arguments: [(1, true), (2, true), (3, false)])
    func preparedFilesAroundLargeFileTurns(_ writers: Int, _ compressible: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let size = 1_500_000 + 3
        let bytes = testBytes(size, seed: 5, compressible: compressible)
        let pieceSize = 100_000
        let pieces = stride(from: 0, to: size, by: pieceSize).map { Array(bytes[$0..<min(size, $0 + pieceSize)]) }
        let small = (0..<60).map { testBytes(300 + $0 * 7, seed: UInt64(100 + $0), compressible: $0 % 2 == 0) }
        let source = ArraySource(small, pieces: pieces)
        var settings = ExtractionSettings()
        settings.writers = writers
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for index in 0..<20 {
                _ = try await planFile(&planner, "a/f\(index)", index: index, size: small[index].count, storage: .compressed(.appleArchive))
            }
            let file = try await withPathAsync("big") { path async throws(DiskError) in
                try await planner.beginLargeFile(path, size: size, metadata: EntryMetadata(mode: 0o644), storage: .compressed(.appleArchive),
                                                 first: bytes.span.bytes, minimumPieceSize: pieceSize)
            }
            var offset = 0
            for index in pieces.indices {
                try await planner.piece(-1 - index, of: file, at: offset, count: pieces[index].count)
                offset += pieces[index].count
                if index == pieces.count / 2 {
                    // Small files planned while the large file is in its pieces (its slot still open).
                    for small in 20..<40 {
                        _ = try await planFile(&planner, "b/f\(small)", index: small, size: 300 + small * 7, storage: .compressed(.appleArchive))
                    }
                }
            }
            for index in 40..<60 {
                _ = try await planFile(&planner, "c/f\(index)", index: index, size: small[index].count, storage: .compressed(.appleArchive))
            }
        }
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(report.files == small.count + 1)
        #expect(try readItem(at: directory.path("out/big")).contents == bytes)
        for index in small.indices {
            let folder = index < 20 ? "a" : index < 40 ? "b" : "c"
            #expect(try readItem(at: directory.path("out/\(folder)/f\(index)")).contents == small[index])
        }
    }
}
