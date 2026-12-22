import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Testing

/// One-byte files whose writes all wait until `count` of them have begun.
final class MeetingSource: ContentSource, Sendable {
    let count: Int
    let begun = Watched(0)

    init(_ count: Int) {
        self.count = count
    }

    func write(_: Int, to output: inout FileOutput) async throws(EntryError<DecodingFailure>) {
        let count = count
        begun.update { $0 += 1 }
        await begun.until { $0 >= count }
        do throws(DiskError) {
            let byte: [UInt8] = [1]
            try await output.write(byte.span.bytes)
        } catch {
            throw .disk(error)
        }
    }

    func release(_: Int) {}
}

/// How many writers an extraction starts (from the work expected, and as files are queued) and how much each prepares before making it.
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

    /// Writers start as files are queued: every file's write waits here until all the files' writes have begun, which
    /// takes a writer for each. The planner queues them all at once, or each only once the one before it is being
    /// written (so every writer started is one a job found busy).
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [(1, false), (2, false), (8, false), (8, true)])
    func aWriterForEveryWaitingFile(_ count: Int, _ oneAtATime: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = MeetingSource(count)
        var settings = ExtractionSettings()
        settings.writers = count
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<MeetingSource>) throws(DiskError) in
            for index in 0..<count {
                _ = try await planFile(&planner, "f\(index)", index: index, size: 1)
                if oneAtATime { await source.begun.until { $0 > index } }
            }
        }
        #expect(report.files == count && report.writersStarted == count)
    }

    /// An extraction of no files or one, its size not told, starts the first writer, and the one that waits for more.
    @Test(.ownThreads(timeLimit: .minutes(1))) func noWriterWithoutWork() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = MeetingSource(1)
        var settings = ExtractionSettings()
        settings.writers = 24
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let none = try await Extraction.run(into: destination, source: source, settings: settings) { (_: inout Planner<MeetingSource>) throws(DiskError) in }
        #expect(none.files == 0 && none.writersStarted == 1)
        let one = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<MeetingSource>) throws(DiskError) in
            _ = try await planFile(&planner, "f", index: 0, size: 1)
        }
        #expect(one.files == 1 && one.writersStarted <= 2)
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
