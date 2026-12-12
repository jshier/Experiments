import Bytes
import BytesAsync
import BytesCompressionAsync
import BytesCrypto
import Synchronization

public extension AEAArchive {
    /// Checks that the archive is authentic without decoding it, as xaea's `inspect --verify --no-checksums` does: its
    /// signature, certificate chain, and cluster headers' MACs (checked when it opened), then every segment's MAC over
    /// its stored bytes, with ``AEAReadOptions/decodeThreads`` child tasks taking the segments in order, two adjacent
    /// ones at a time hashed together when there are more segments than tasks (the last alone when the count is odd). Nothing is decrypted, decompressed, or
    /// checksummed (``verify(options:)`` checks all of that too); of the options only the threads and
    /// ``AEAReadOptions/input`` apply.
    ///
    /// Runs off the caller's actor; cancelling the task stops it and throws ``AEAError/cancelled``.
    ///
    /// - Returns: Counts and timings: ``AEAStatistics/fileBytes``, the stored bytes checked; ``AEAStatistics/decodeSeconds``,
    ///   the tasks' busy time, summed; ``AEAStatistics/readSeconds``, the part spent reading.
    /// - Throws: ``AEAError/authenticationFailed(_:)`` naming the lowest segment whose MAC doesn't match (the one a check
    ///   in order would report, whichever task found its own first), a read's failure, or ``AEAError/cancelled``.
    @concurrent @discardableResult
    func authenticate(options: AEAReadOptions = .init()) async throws(AEAError) -> AEAStatistics {
        let started = MonotonicClock.now
        // Stored bytes from positioned reads, a chunk of each of a claim's segments at a time into a buffer per task, or
        // from the mapping.
        let stage = try AEASegmentStage(archive: self, verifyMACs: true, verifyChecksums: false, input: options.input)
        let count = segments.count
        let chunk = min(Self.authenticationChunk, max(1, segments.lazy.map(\.compressedSize).max() ?? 0))
        let next = RelaxedCounter(), checked = RelaxedCounter(), bytes = RelaxedCounter()
        let busy = RelaxedCounter(), reading = RelaxedCounter()
        // The lowest failing segment and its failure. Claims go in order, so every segment before it is claimed already,
        // and none after it is needed.
        let failure = Mutex<(segment: Int, error: AEAError)?>(nil)
        // Two segments a claim when there are more segments than tasks: hashed together they take two thirds of the time
        // one task takes for both. With a task for every segment, each alone on its own core is faster (2–8 segments of
        // 4 MiB on 8 threads: 1.9–2.3 ms alone, 2.4–2.7 ms paired).
        let threads = max(1, options.decodeThreads)
        let step = count > threads ? 2 : 1
        await withDiscardingTaskGroup { group in
            for _ in 0..<max(1, min(threads, (count + step - 1) / step)) {
                group.addTask {
                    let buffer = stage.mapping == nil ? RawStorage(byteCount: 2 * chunk) : nil
                    while !Task.isCancelled {
                        // Segments `index` and, in pairs, `index + 1`, one claim: a task's two are adjacent in the file.
                        let index = next.atomic.wrappingAdd(step, ordering: .relaxed).oldValue
                        guard index < count else { return }
                        if let failed = failure.withLock({ $0?.segment }), index > failed { return }
                        let paired = step == 2 && index + 1 < count
                        let start = MonotonicClock.now
                        if let failed = Self.authenticate(index, paired: paired, stage: stage, buffer: buffer, chunk: chunk, reading: reading) {
                            failure.withLock { lowest in
                                if lowest.map({ failed.segment < $0.segment }) ?? true { lowest = failed }
                            }
                            return
                        }
                        busy.add(MonotonicClock.nanoseconds(since: start))
                        bytes.add(stage.block(index).storedSize + (paired ? stage.block(index + 1).storedSize : 0))
                        checked.add(paired ? 2 : 1)
                    }
                }
            }
        }
        if let failure = failure.withLock({ $0 }) { throw failure.error }
        // Stopped before every segment was checked.
        guard checked.value == count else { throw .cancelled }
        var statistics = AEAStatistics()
        statistics.fileBytes = bytes.value
        statistics.seconds = MonotonicClock.seconds(since: started)
        statistics.decodeSeconds = Double(busy.value) / 1e9
        statistics.readSeconds = Double(reading.value) / 1e9
        return statistics
    }

    /// The most of a segment read (or taken from the mapping) and hashed at a time: a task's buffer is two of these,
    /// where whole segments (the segment size each, stored ones) made it two of the largest.
    private static let authenticationChunk = 1 << 20

    /// Checks segment `index`'s MAC over its stored bytes and, when `paired`, segment `index + 1`'s, the two hashed
    /// together a chunk of each at a time (the longer one's last chunks alone).
    ///
    /// - Returns: `nil` if they match; else the lower segment that failed and its failure: a read's, or its MAC's (the
    ///   first segment is read and checked to its end before a read of the second that failed is reported).
    private static func authenticate(
        _ index: Int, paired: Bool, stage: AEASegmentStage, buffer: RawStorage?, chunk: Int, reading: RelaxedCounter
    ) -> (segment: Int, error: AEAError)? {
        let firstJob = stage.block(index)
        let secondJob = paired ? stage.block(index + 1) : nil
        var first = AEAKeys.startSegmentMAC(stage.archive.segmentSecrets[index].key.mac)
        var second = paired ? AEAKeys.startSegmentMAC(stage.archive.segmentSecrets[index + 1].key.mac) : nil
        var secondFailure: AEAError?
        let end = max(firstJob.storedSize, secondJob?.storedSize ?? 0)
        var offset = 0
        while offset < end {
            let firstPiece: UnsafeRawBufferPointer
            do throws(AEAError) {
                unsafe firstPiece = try piece(of: firstJob, at: offset, chunk: chunk, slot: 0, stage: stage, buffer: buffer, reading: reading)
            } catch {
                return (index, error)
            }
            var secondPiece = unsafe UnsafeRawBufferPointer(start: nil, count: 0) // Empty, no memory: safe.
            if let secondJob, secondFailure == nil {
                do throws(AEAError) {
                    unsafe secondPiece = try piece(of: secondJob, at: offset, chunk: chunk, slot: 1, stage: stage, buffer: buffer, reading: reading)
                } catch {
                    secondFailure = error
                }
            }
            // The mapping's bytes, valid while the stage lives, or this task's buffer, written only by this task's next
            // reads: safe.
            let firstBytes = unsafe RawSpan(_unsafeBytes: firstPiece), secondBytes = unsafe RawSpan(_unsafeBytes: secondPiece)
            if second != nil {
                HMAC.update(&first, with: firstBytes, &second!, with: secondBytes)
            } else {
                first.update(firstBytes)
            }
            offset += chunk
        }
        if !stage.archive.macMatches(index, AEAKeys.finishSegmentMAC(&first)) { return (index, SegmentChecks.macFailure(index)) }
        if let secondFailure { return (index + 1, secondFailure) }
        if var second, !stage.archive.macMatches(index + 1, AEAKeys.finishSegmentMAC(&second)) {
            return (index + 1, SegmentChecks.macFailure(index + 1))
        }
        return nil
    }

    /// Up to `chunk` of segment `job`'s stored bytes from `offset` (none past its end): the mapping's, or read into
    /// `buffer`'s `slot` (0 or 1).
    @unsafe
    private static func piece(
        of job: BlockJob, at offset: Int, chunk: Int, slot: Int, stage: AEASegmentStage, buffer: RawStorage?, reading: RelaxedCounter
    ) throws(AEAError) -> UnsafeRawBufferPointer {
        let count = min(chunk, job.storedSize - min(offset, job.storedSize))
        guard count > 0 else { return unsafe UnsafeRawBufferPointer(start: nil, count: 0) } // Empty, no memory: safe.
        if let mapped = unsafe stage.storedBytes(of: job) {
            return unsafe UnsafeRawBufferPointer(rebasing: mapped[offset..<(offset + count)])
        }
        guard let buffer else { preconditionFailure("a segment read with no buffer") }
        // The task's own buffer, two chunks: `count` bytes, at most a chunk, from the slot's start are within it.
        let destination = unsafe UnsafeMutableRawBufferPointer(start: buffer.base + slot * chunk, count: count)
        let start = MonotonicClock.now
        try unsafe stage.read(at: job.fileOffset + offset, into: destination)
        reading.add(MonotonicClock.nanoseconds(since: start))
        return UnsafeRawBufferPointer(destination)
    }
}
