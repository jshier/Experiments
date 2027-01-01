import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Synchronization
import Testing

/// A file whose parts its source writes in any order (`FileOutput.takesAnyOrder()`, `write(_:at:)`).
@Suite(.diskLifetimes) struct AnyOrderTests {
    /// Writes `data` in parts, the last first or shuffled, if the file takes them so; else whole.
    private final class Source: ContentSource {
        let files: [[UInt8]]
        let partSize: Int
        /// The parts of a file, by their numbers, in the order they're written.
        let order: @Sendable (Int) -> [Int]
        let taken: Mutex<[Int: Bool]> = Mutex([:])

        init(_ files: [[UInt8]], partSize: Int, order: @escaping @Sendable (Int) -> [Int]) {
            (self.files, self.partSize, self.order) = (files, partSize, order)
        }

        func write(_ index: Int, to output: inout FileOutput) async throws(EntryError<DecodingFailure>) {
            do throws(DiskError) {
                try await writeParts(of: index, to: &output)
            } catch {
                throw .disk(error)
            }
        }

        func release(_: Int) {}

        private func writeParts(of index: Int, to output: inout FileOutput) async throws(DiskError) {
            let data = files[index], inAnyOrder = output.takesAnyOrder()
            taken.withLock { $0[index] = inAnyOrder }
            guard inAnyOrder else { return try await output.write(data.span.bytes) }
            for part in order((data.count + partSize - 1) / partSize) {
                let start = part * partSize
                try await output.write(data.span.bytes.extracting(start..<min(data.count, start + partSize)), at: start)
            }
        }
    }

    private static func run(_ source: Source, into directory: TemporaryDirectory, sizes: [Int]? = nil, storage: Storage = .plain, existing: ExistingItemPolicy = .fail) async throws -> ExtractionReport<DecodingFailure> {
        var settings = ExtractionSettings()
        settings.stagingCapacity = 64 << 10
        settings.stopsOnFirstFailure = false
        var options = DestinationOptions()
        options.existingItems = existing
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        return try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<Source>) throws(DiskError) in
            for (index, file) in source.files.enumerated() {
                try await withPathAsync("f\(index)") { path throws(DiskError) in
                    _ = try await planner.file(path, size: sizes?[index] ?? file.count, contents: index, storage: storage, tag: index)
                }
            }
        }
    }

    /// Sizes around what's gathered first, which are written in order, and larger ones, last part first and shuffled.
    @Test(arguments: [false, true]) func partsInAnyOrder(isShuffled: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let sizes = [0, 1, 64 << 10, (64 << 10) + 1, 300_001, 1 << 20]
        let files = sizes.enumerated().map { testBytes($1, seed: UInt64($0) + 1, compressible: false) }
        let source = Source(files, partSize: 30_000) { count in
            var generator = SplitMix64(seed: 3)
            return isShuffled ? (0..<count).shuffled(using: &generator) : (0..<count).reversed()
        }
        let report = try await Self.run(source, into: directory)
        #expect(report.failures.isEmpty && report.files == files.count)
        for (index, file) in files.enumerated() {
            #expect(try readItem(at: directory.path("out/f\(index)")).contents == file, "\(sizes[index])")
            #expect(source.taken.withLock { $0[index] } == (sizes[index] > 64 << 10), "\(sizes[index])")
        }
        // What a source that has to choose first is told.
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        #expect(destination.leavesGaps)
    }

    /// A file that's short of a part, one with a part past its end, and one with a part twice: each fails, and isn't left behind.
    @Test func refusesTheWrongParts() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let data = testBytes(200_000, seed: 1, compressible: false)
        for (name, order, size) in [("short", [3, 1, 0], 200_000), ("past the end", [3, 2, 1, 0], 199_999), ("twice", [0, 1, 2, 3, 3], 200_000)] {
            let report = try await Self.run(Source([data], partSize: 50_000) { _ in order }, into: directory, sizes: [size])
            #expect(report.failures.map(\.tag) == [0], "\(name)")
            #expect(!FileManager.default.fileExists(atPath: directory.path("out/f0").path), "\(name)")
        }
    }

    /// A file that may be stored compressed is written in order; one that's there and kept takes its parts, and drops them.
    @Test func compressedAndKept() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let data = testBytes(300_000, seed: 1, compressible: true)
        let kept = Source([data], partSize: 30_000) { (0..<$0).reversed() }
        try FileManager.default.createDirectory(at: directory.path("out"), withIntermediateDirectories: true)
        try Data("there".utf8).write(to: directory.path("out/f0"))
        #expect(try await Self.run(kept, into: directory, existing: .skip).failures.isEmpty)
        #expect(try Data(contentsOf: directory.path("out/f0")) == Data("there".utf8))
        try FileManager.default.removeItem(at: directory.path("out/f0"))
        let compressed = Source([data], partSize: 30_000) { (0..<$0).reversed() }
        #expect(try await Self.run(compressed, into: directory, storage: .compressed(.appleArchive)).failures.isEmpty)
        #expect(try readItem(at: directory.path("out/f0")).contents == data)
        #expect(compressed.taken.withLock { $0[0] } == false)
    }
}
