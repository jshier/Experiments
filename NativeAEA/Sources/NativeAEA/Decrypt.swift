import Bytes
import BytesAsync
import BytesCompressionAsync
import Disk
import Foundation
import Synchronization
import System

public extension AEAArchive {
    /// Decrypts (and decompresses) the archive's contents to a file, as `aea decrypt` does: the raw stream, whatever
    /// it is (an Apple Archive, a disk image, any file).
    ///
    /// Segments decode with ``AEAReadOptions/decodeThreads`` child tasks into the pool's buffers, and each decoder writes
    /// its segment's part of the range at its offset with positioned writes once the segment's checks pass, in whatever
    /// order they finish: written in order by one task, the writes lagged the decoders, and the last segments' writes
    /// came after all the decoding (NativeAEA/RESULTS.md, 2026-12-05). Only the segments a range needs are read. Runs
    /// off the caller's actor; cancelling the task stops it and throws ``AEAError/cancelled``. A failure or a
    /// cancellation leaves the file holding the contents before the first segment not written (each verified), as a
    /// writer in order would have.
    ///
    /// - Parameters:
    ///   - destination: The file to write; replaced if it exists and `overwrite` is set.
    ///   - range: The part of the contents to write (`aea decrypt -range-offset -range-size`), or `nil` for all.
    ///   - overwrite: Whether an existing file at `destination` is replaced (otherwise it's an error).
    ///   - options: Decoder threads, buffers, and which checks to run.
    /// - Returns: Counts and timings.
    @concurrent @discardableResult
    func decrypt(
        to destination: FilePath, range: Range<Int>? = nil, overwrite: Bool = false, options: AEAReadOptions = .init()
    ) async throws(AEAError) -> AEAStatistics {
        let started = MonotonicClock.now
        let wanted = range.map { $0.clamped(to: 0..<rootHeader.rawSize) } ?? 0..<rootHeader.rawSize
        // The segments overlapping the range (raw offsets are increasing).
        let first = segments.firstIndex { $0.rawOffset + $0.rawSize > wanted.lowerBound } ?? segments.count
        let end = segments[first...].firstIndex { $0.rawOffset >= wanted.upperBound } ?? segments.count
        let needed = wanted.isEmpty ? first..<first : first..<end

        // Disk's plain output file: created (or, with `overwrite`, truncated), closed after the last write (checked:
        // a failed close can be the only sign the data didn't reach the disk), or by the `defer` on a failure.
        let output: OutputFile
        do throws(DiskError) {
            output = try OutputFile(destination, replacing: overwrite)
        } catch {
            throw AEAError(error)
        }
        defer { try? output.close() }

        // The engine's pool: a buffer per decoder, the extra ones, and one beyond the one being written. No carry region:
        // segments are written as they are, never walked. The decoders write; the consumer only takes the segments in
        // order, to know how far the file is written without a gap.
        let writes = DecryptWrites()
        let stream = try segmentStream(options, segments: needed, carryCapacity: 0) { segments in
            DecryptStage(segments: segments, output: output, wanted: wanted, writes: writes)
        }
        let pool = stream.pool
        // The range's bytes written without a gap from its start: every segment taken has been written.
        var contiguous = 0
        let failure: AEAError? = await stream.withDecoding { _ in
            do throws(AEAError) {
                while let block = try await stream.nextBlock() {
                    let segment = segments[block.index]
                    contiguous = min(wanted.upperBound, segment.rawOffset + segment.rawSize) - wanted.lowerBound
                }
                return nil
            } catch {
                return error
            }
        }
        if let failure {
            // Segments after the failing one may have been written too: cut them off, so what's left is what a writer in
            // order would have left (best effort: the failure is what's reported). By the open file, not its path: a
            // file moved into the path meanwhile isn't the one to cut.
            try? output.truncate(to: contiguous)
            throw failure
        }
        do throws(DiskError) {
            try output.close()
        } catch {
            throw AEAError(error)
        }
        var statistics = AEAStatistics()
        statistics.fileBytes = writes.bytes.load(ordering: .relaxed)
        statistics.seconds = MonotonicClock.seconds(since: started)
        statistics.decodeSeconds = Double(stream.counters.busy.load(ordering: .relaxed)) / 1e9
        statistics.readSeconds = Double(stream.counters.read.load(ordering: .relaxed)) / 1e9
        statistics.writeSeconds = Double(writes.nanoseconds.load(ordering: .relaxed)) / 1e9
        statistics.walkWaitForSegments = Double(stream.counters.wait.load(ordering: .relaxed)) / 1e9
        statistics.peakSegmentBuffers = pool.peakInUse.load(ordering: .relaxed)
        statistics.unreleasedBuffers = pool.buffersInUse
        return statistics
    }
}

/// What a decryption's decoders wrote: bytes, and the time the writes took, summed.
final class DecryptWrites: Sendable {
    let bytes = Atomic<Int>(0)
    let nanoseconds = Atomic<Int>(0)
}

/// A decryption's segments: the segments' own stage, then each segment's part of the range written to the output by
/// its decoder once its checks (its MAC, its checksum) have passed. Ranges of segments don't overlap, so the writes go
/// in any order (Disk's `OutputFile` takes them from several tasks).
struct DecryptStage: IndexedBlockStage, BlockReadingStage {
    typealias Failure = AEAError

    let segments: AEASegmentStage
    let output: OutputFile
    /// The part of the contents written, the file's offset 0 at its start.
    let wanted: Range<Int>
    let writes: DecryptWrites

    func block(_ index: Int) -> BlockJob { segments.block(index) }

    @unsafe
    func read(at offset: Int, into destination: UnsafeMutableRawBufferPointer) throws(AEAError) {
        try unsafe segments.read(at: offset, into: destination) // The engine's promise, passed on: safe.
    }

    @unsafe
    func storedBytes(of job: BlockJob) -> UnsafeRawBufferPointer? {
        unsafe segments.storedBytes(of: job) // The mapping's, valid while the stage lives: safe.
    }

    @unsafe
    func prepare(_ job: BlockJob, stored: UnsafeRawBufferPointer, into destination: UnsafeMutableRawBufferPointer) throws(AEAError) -> Bool {
        try unsafe segments.prepare(job, stored: stored, into: destination) // The engine's promise, passed on: safe.
    }

    func verify(_ job: BlockJob, raw: RawSpan) throws(AEAError) {
        try segments.verify(job, raw: raw)
        // The part of this segment inside the range (the engine decodes only segments that overlap it).
        let low = max(wanted.lowerBound, job.rawOffset), high = min(wanted.upperBound, job.rawOffset + job.rawSize)
        guard low < high else { return }
        let start = MonotonicClock.now
        do throws(DiskError) {
            try output.write(raw.extracting((low - job.rawOffset)..<(high - job.rawOffset)), at: low - wanted.lowerBound)
        } catch {
            throw AEAError(error)
        }
        writes.bytes.add(high - low, ordering: .relaxed)
        writes.nanoseconds.add(MonotonicClock.nanoseconds(since: start), ordering: .relaxed)
    }
}
