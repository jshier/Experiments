import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// Cancelling midway: the extraction stops promptly, every content is released once, no descriptor is left open, and
/// nothing is left half-written (finished files stay; a file being written is removed).
@Suite(.diskLifetimes) struct CancellationTests {
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 50, 400])
    func cancellingStopsEverything(_ cancelAfter: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<2_000).map { testBytes(2_000 + $0 % 7_000, seed: UInt64($0), compressible: $0 % 2 == 0) }
        let source = ArraySource(files, yields: 4)
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let planned = RelaxedCounter()
        // The planner stops after `cancelAfter` files until the cancellation is sent: cancelled midway, every time.
        let reached = AsyncLatch(count: 1), cancelled = AsyncLatch(count: 1)
        let task = Task(executorPreference: OwnThreads.executor) {
            try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                for index in files.indices {
                    planned.add()
                    _ = try await planFile(&planner, "d\(index % 10)/f\(index)", index: index, size: files[index].count, storage: .compressed(.compressing(.zlib, level: 1)))
                    if index + 1 == cancelAfter {
                        reached.arrive()
                        await cancelled.wait()
                    }
                }
            }
        }
        await reached.wait()
        task.cancel()
        cancelled.arrive()
        let result = await task.result
        guard case let .failure(error) = result, case .disk(.cancelled)? = error as? ExtractionError<DiskError, DecodingFailure> else {
            Issue.record("expected cancellation, got \(result)")
            return
        }
        #expect(source.releaseCount == planned.value)
        // Only the destination's own, until it's closed: the extraction closed everything it opened.
        #expect(OpenFiles.paths(under: directory.url).count == 1)
        destination.close()
        #expect(OpenFiles.paths(under: directory.url).isEmpty)
        // Every file there is complete.
        for (path, item) in try readTree(directory.path("out")) where item.kind == .file {
            let index = Int(path.split(separator: "/").last!.dropFirst())!
            #expect(item.contents == files[index], "\(path)")
        }
    }

    /// Cancelled with a large file's pieces outstanding: the half-written file is removed.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func cancellingMidFileRemovesIt() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let size = 1_000_000
        let bytes = testBytes(size, seed: 3, compressible: true)
        let pieces = stride(from: 0, to: size, by: 100_000).map { Array(bytes[$0..<min(size, $0 + 100_000)]) }
        let source = ArraySource([], pieces: pieces)
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let queued = RelaxedCounter()
        // The planner stops after five pieces until the cancellation is sent: the file is cut midway, every time.
        let reached = AsyncLatch(count: 1), cancelled = AsyncLatch(count: 1)
        let task = Task(executorPreference: OwnThreads.executor) {
            try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                let file = try await withPathAsync("big") { path async throws(DiskError) in
                    try await planner.beginLargeFile(path, size: size, storage: .compressed(.compressing(.zlib, level: 1)), first: bytes.span.bytes, minimumPieceSize: 100_000)
                }
                for index in pieces.indices {
                    try await planner.piece(-1 - index, of: file, at: index * 100_000, count: pieces[index].count)
                    queued.add()
                    if index == 4 {
                        reached.arrive()
                        await cancelled.wait()
                    }
                }
            }
        }
        await reached.wait()
        task.cancel()
        cancelled.arrive()
        _ = await task.result
        #expect(source.releaseCount == queued.value + source.retainCount || source.releaseCount == queued.value + 1 + source.retainCount)
        #expect(!FileManager.default.fileExists(atPath: directory.path("out/big").path))
    }
}
