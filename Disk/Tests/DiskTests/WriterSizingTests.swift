import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Testing

/// How many writers an extraction starts (from the work expected) and how much each prepares before making it.
@Suite(.diskLifetimes) struct WriterSizingTests {
    /// One writer per entry and per MiB of bytes, never more than asked, at least one; unknown work starts them all.
    @Test func writersFromExpectedWork() {
        var settings = ExtractionSettings()
        settings.writers = 24
        #expect(Extraction.usefulWriters(settings) == 24)
        var work = ExpectedWork()
        settings.expectedWork = work
        #expect(Extraction.usefulWriters(settings) == 1)
        work.addEntry(fileBytes: 32_768)
        settings.expectedWork = work
        #expect(Extraction.usefulWriters(settings) == 1)
        work.addEntry(fileBytes: nil)
        work.addEntry(fileBytes: 5 << 20)
        settings.expectedWork = work
        #expect(Extraction.usefulWriters(settings) == 3 + 5)
        work.addEntry(fileBytes: 1 << 30)
        settings.expectedWork = work
        #expect(Extraction.usefulWriters(settings) == 24)
        work.addEntry(fileBytes: .max)
        settings.expectedWork = work
        #expect(Extraction.usefulWriters(settings) == 24)
        settings.writers = 0
        #expect(Extraction.usefulWriters(settings) == 1)
    }

    /// Work expected too low costs only parallelism: every file is still written.
    @Test(arguments: [0, 1, 3])
    func expectedWorkTooLow(_ entries: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<60).map { (path: "d\($0 % 4)/f\($0)", bytes: testBytes(100 + $0 * 37, seed: UInt64($0), compressible: $0.isMultiple(of: 2))) }
        var settings = ExtractionSettings()
        settings.writers = 8
        settings.fileSystemWidth = 2
        var work = ExpectedWork()
        for _ in 0..<entries {
            work.addEntry(fileBytes: 10)
        }
        settings.expectedWork = work
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        try await extract(files, into: destination, options: settings, storage: .compressed(.appleArchive))
        let tree = try readTree(directory.path("out"), including: [.contents])
        for file in files {
            #expect(tree[file.path]?.contents == file.bytes, "\(file.path)")
        }
    }

    /// Prepared batches of any size, down to one file and no bytes (each file made alone), make every file.
    @Test(arguments: [(1, 0), (2, 4_096), (16, 512 << 10), (64, 4 << 20)])
    func preparedBatchSizes(_ files: Int, _ bytes: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let entries = (0..<150).map { (path: "d\($0 % 5)/f\($0)", bytes: testBytes(200 + $0 * 211, seed: UInt64($0) + 9, compressible: $0 % 3 != 0)) }
        for storage in [Storage.plain, .compressed(.appleArchive)] {
            var settings = ExtractionSettings()
            settings.writers = 3
            settings.fileSystemWidth = 2
            settings.preparedFiles = files
            settings.preparedBytes = bytes
            let out = storage == .plain ? "plain" : "compressed"
            let destination = try Destination(directory.filePath(out))
            defer { destination.close() }
            try await extract(entries, into: destination, options: settings, storage: storage)
            let tree = try readTree(directory.path(out), including: [.contents])
            for entry in entries {
                #expect(tree[entry.path]?.contents == entry.bytes, "\(out) \(entry.path)")
            }
        }
    }
}
