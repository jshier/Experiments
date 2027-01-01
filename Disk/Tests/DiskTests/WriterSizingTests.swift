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

/// How many files' sources run at once: as many as there are writers, as soon as there are files for them, whatever work was expected. (How
/// many writers a format's totals ask for: `FormatHelpersTests.scheduling`.)
@Suite(.diskLifetimes) struct WriterSizingTests {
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

    /// Each file's source waits here until every file's has begun, so all must run at once: planned together, or each only once the one
    /// before it is being written.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [(1, false), (2, false), (8, false), (8, true)])
    func everySourceRunsAtOnce(_ count: Int, _ oneAtATime: Bool) async throws {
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
        #expect(report.files == count)
    }
}
