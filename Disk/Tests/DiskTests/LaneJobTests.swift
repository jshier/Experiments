import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// The file system lanes' jobs: reused nodes carrying each job's values and result, the submitting task's injected
/// faults and descriptor audit, and a lane that starts and ends with the work.
@Suite(.diskLifetimes) struct LaneJobTests {
    /// A compressed large file of incompressible bytes, in pieces that don't start on a chunk's boundary: the in-place
    /// output overtakes the input, so a piece's head chunk and in-place bytes go in one lane job and the chunks left in
    /// batches of their own (jobs no other test makes).
    @Test(arguments: [(1, 1, 1_048_573), (4, 2, 1_048_573), (4, 2, 1_000_003)])
    func incompressiblePiecesOffTheChunks(_ writers: Int, _ width: Int, _ pieceSize: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let large = testBytes(4_000_000, seed: 91, compressible: false)
        let pieces = stride(from: 0, to: large.count, by: pieceSize).map { Array(large[$0..<min(large.count, $0 + pieceSize)]) }
        // Small files first, so the large file's jobs come after the inline ones.
        let files = (0..<6).map { testBytes(300 + $0, seed: UInt64($0), compressible: false) }
        let source = PerFileWrites(files, writes: files.map { _ in 1 }, pieces: pieces)
        var settings = ExtractionSettings()
        settings.writers = writers
        settings.fileSystemWidth = width
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        _ = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<PerFileWrites>) throws(DiskError) in
            for index in files.indices {
                _ = try await planFile(&planner, "f\(index)", index: index, size: files[index].count)
            }
            let file = try await withPathAsync("large") { path async throws(DiskError) in
                try await planner.beginLargeFile(path, size: large.count, storage: .compressed(.compressing(.lzfse)), first: large.span.bytes, minimumPieceSize: pieceSize)
            }
            var offset = 0
            for index in pieces.indices {
                try await planner.piece(-1 - index, of: file, at: offset, count: pieces[index].count)
                offset += pieces[index].count
            }
        }
        let tree = try readTree(directory.path("out"), including: [.contents])
        #expect(tree["large"]?.contents == large)
    }

    /// Every kind of lane job, one after another through one node (one writer, one lane) or several (more writers than
    /// lanes, whose first jobs run beside the lane with more cores than lanes): created files (a descriptor back), batches of a fork (nothing back), a fork that pays or doesn't (a
    /// `Bool`), prepared batches, streamed writes, and a large file's pieces in their turns. Each job's values and
    /// result are copied in and out of a node the last job used with other types: the files must come out whole.
    @Test(arguments: [(1, 1), (8, 2), (8, 1)])
    func nodesCarryEveryKindOfJob(_ writers: Int, _ width: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var files: [[UInt8]] = []
        var plans: [(path: String, storage: Storage, writes: Int)] = []
        for round in 0..<2 {
            for index in 0..<20 {
                files.append(testBytes(500 + index * 97, seed: UInt64(round * 100 + index), compressible: index % 3 != 0))
                plans.append(("r\(round)/small\(index)", index % 2 == 0 ? .compressed(.appleArchive) : .plain, 1))
            }
            // A whole file of several fork batches (more than 16 chunks), compressible and not (a fork that doesn't pay).
            files.append(testBytes(1_100_000, seed: UInt64(round), compressible: true))
            plans.append(("r\(round)/batches", .compressed(.appleArchive), 1))
            files.append(testBytes(1_100_000, seed: UInt64(round + 50), compressible: false))
            plans.append(("r\(round)/incompressible", .compressed(.lzvnForks), 1))
            // Streamed (past the 1 MiB staging buffer): written in several writes, compressed and plain.
            files.append(testBytes(1_500_000, seed: UInt64(round + 10), compressible: true))
            plans.append(("r\(round)/streamed", .compressed(.appleArchive), 7))
            files.append(testBytes(1_200_000, seed: UInt64(round + 20), compressible: false))
            plans.append(("r\(round)/streamed-plain", .plain, 5))
        }
        let pieceSize = 200_000
        let large = testBytes(1_000_000, seed: 77, compressible: true)
        let pieces = stride(from: 0, to: large.count, by: pieceSize).map { Array(large[$0..<min(large.count, $0 + pieceSize)]) }
        let source = PerFileWrites(files, writes: plans.map(\.writes), pieces: pieces)
        var settings = ExtractionSettings()
        settings.writers = writers
        settings.fileSystemWidth = width
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        _ = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<PerFileWrites>) throws(DiskError) in
            for index in files.indices {
                _ = try await planFile(&planner, plans[index].path, index: index, size: files[index].count, storage: plans[index].storage)
            }
            let file = try await withPathAsync("large") { path async throws(DiskError) in
                try await planner.beginLargeFile(path, size: large.count, storage: .compressed(.appleArchive), first: large.span.bytes, minimumPieceSize: pieceSize)
            }
            var offset = 0
            for index in pieces.indices {
                try await planner.piece(-1 - index, of: file, at: offset, count: pieces[index].count)
                offset += pieces[index].count
            }
        }
        let tree = try readTree(directory.path("out"), including: [.contents])
        for index in files.indices {
            #expect(tree[plans[index].path]?.contents == files[index], "\(plans[index].path)")
        }
        #expect(tree["large"]?.contents == large)
    }

    #if DEBUG
    /// A fault injected by the extraction's task fails a call a lane makes (past the jobs run on the caller): the job
    /// carries the task's faults to the lane's thread, and the descriptors the lane opens and closes are recorded.
    @Test func faultsFollowJobsToLanes() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // 400 files, prepared 16 to a job: 25 jobs, the first 4 on the caller (64 files); the 200th `pwrite` is a lane's.
        let files = (0..<400).map { testBytes(1_000 + $0, seed: UInt64($0), compressible: false) }
        let faults = SyscallFaults(failing: [.pwrite: EIO], after: [.pwrite: 200])
        var settings = ExtractionSettings()
        settings.writers = 1
        settings.fileSystemWidth = 1
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        await #expect(throws: ExtractionError<DiskError, DecodingFailure>.self) {
            _ = try await faults.run { () async throws in
                try await extract(files.indices.map { ("f\($0)", files[$0]) }, into: destination, options: settings)
            }
        }
        #expect(faults.injected == 1)
        #expect(faults.doubleCloses.isEmpty && faults.leftOpen.isEmpty, "\(faults.doubleCloses) \(faults.leftOpen)")
        // Every file a lane made was recorded open and closed: far more than the caller's.
        #expect(faults.opened.count > 100, "\(faults.opened.count)")
    }

    /// Cancelled at calls the lanes make: the extraction stops, nothing is left open or closed twice, and every
    /// content reference is released (a job cancelled mid-way still resumes its writer).
    @Test func cancelledInsideLaneJobs() async throws {
        let files = (0..<120).map { testBytes(2_000 + $0 * 31, seed: UInt64($0), compressible: $0 % 2 == 0) }
        for call in stride(from: 80, through: 400, by: 40) {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let faults = SyscallFaults(cancelAtCall: call)
            let destination = try Destination(directory.filePath("out"))
            defer { destination.close() }
            let source = ArraySource(files)
            var settings = ExtractionSettings()
            settings.writers = 3
            settings.fileSystemWidth = 2
            // The files handed to the planner: a cancellation may come while they're still being planned (a fast volume's
            // lanes keep up with it), and the rest are then never the extraction's.
            let planned = Watched(0)
            let task = Task { () async throws in
                try await faults.run { () async throws in
                    _ = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                        for index in files.indices {
                            planned.update { $0 += 1 }
                            _ = try await planFile(&planner, "d\(index % 4)/f\(index)", index: index, size: files[index].count, storage: index % 3 == 0 ? .compressed(.appleArchive) : .plain)
                        }
                    }
                }
            }
            faults.onCancel { task.cancel() }
            _ = try? await task.value
            #expect(source.releaseCount == planned.value, "call \(call)")
            #expect(faults.doubleCloses.isEmpty && faults.leftOpen.isEmpty, "call \(call): \(faults.doubleCloses) \(faults.leftOpen)")
        }
    }
    #endif

    /// Many extractions in a row, each closing its lanes while they're idle (every lane ended with the queue empty):
    /// nothing is submitted after a close, and the next extraction's lanes start afresh.
    @Test func lanesCloseIdle() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<30).map { testBytes(100 + $0, seed: UInt64($0), compressible: false) }
        for round in 0..<40 {
            var settings = ExtractionSettings()
            settings.writers = 1 + round % 4
            settings.fileSystemWidth = 1 + round % 3
            let destination = try Destination(directory.filePath("out\(round)"))
            defer { destination.close() }
            let (report, _) = try await extract(files.indices.map { ("f\($0)", files[$0]) }, into: destination, options: settings)
            #expect(report.files == files.count)
        }
    }
}

/// Files written in a given number of writes each (1: whole), and pieces of large files.
final class PerFileWrites: ContentSource, PieceSource, @unchecked Sendable {
    // Unchecked: set before the extraction, only read during it.
    let base: ArraySource
    let writes: [Int]

    init(_ files: [[UInt8]], writes: [Int], pieces: [[UInt8]]) {
        base = ArraySource(files, pieces: pieces)
        self.writes = writes
    }

    typealias Contents = Int

    func write(_ contents: Int, to output: inout FileOutput) async throws(EntryError<DecodingFailure>) {
        let bytes = base.files[contents]
        let step = max(1, (bytes.count + writes[contents] - 1) / max(1, writes[contents]))
        var offset = 0
        while offset < bytes.count {
            let end = min(bytes.count, offset + step)
            do throws(DiskError) {
                try await output.write(bytes.span.bytes.extracting(offset..<end))
            } catch {
                throw .disk(error)
            }
            offset = end
        }
    }

    func release(_ contents: Int) {}

    func retain(_ contents: Int) {}

    func withPiece<R>(_ contents: Int, _ body: (inout MutableRawSpan) throws(DiskError) -> R) throws(DiskError) -> R {
        try base.withPiece(contents, body)
    }
}
