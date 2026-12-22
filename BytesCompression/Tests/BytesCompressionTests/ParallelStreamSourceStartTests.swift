import Bytes
import BytesCompression
import BytesCompressionAsync
import BytesTesting
import Synchronization
import Testing

/// Decoders start as the producer queues units (`WorkerStarts`): one per unit, up to the count, however the count is
/// known (counted up front, read rather than mapped, or bzip2's scan). Before, every source started the count: a stream
/// of 2 units with 32 decoders asked for started 30 that never took one (Writeups/R3-Second-Pass-Plan-2026-12-21.md).
extension ParallelStreamSourceTests {
    /// A stream read through the stage in bzip2's scan chunks: the producer's reads are the ones of `chunk` bytes. Its
    /// `gateAt`th such read tells `reached` and waits for `gate`, so a test can act while the producer is between
    /// starting decoders.
    final class ChunkGatedStage: BlockReadingStage, Sendable {
        typealias Failure = TestFailure
        let bytes: [UInt8]
        let chunk: Int
        let gateAt: Int
        let gate = Gate()
        let reads = Atomic<Int>(0)
        let reached: AsyncStream<Void>.Continuation

        init(bytes: [UInt8], chunk: Int, gateAt: Int, reached: AsyncStream<Void>.Continuation) {
            self.bytes = bytes
            self.chunk = chunk
            self.gateAt = gateAt
            self.reached = reached
        }

        @unsafe
        func read(at offset: Int, into destination: UnsafeMutableRawBufferPointer) throws(TestFailure) {
            if destination.count == chunk, reads.add(1, ordering: .relaxed).newValue == gateAt {
                reached.yield()
                gate.wait()
            }
            // The destination is the engine's (valid for the call); the source is within `bytes` (the engine reads only
            // the stream's range).
            bytes.withUnsafeBytes { unsafe destination.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[offset..<(offset + destination.count)])) }
        }
    }

    /// Fewer units than decoders, the count known only by decoding: Zstandard frames read (not mapped), bzip2 blocks
    /// scanned, `.xz` blocks counted from the index. Exactly a decoder per unit.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [2, 3, 8, 32])
    func decodersStartPerUnit(decoders: Int) async throws {
        let (frames, framesText) = Self.frames([40_000, 0, 25_000, 60_001])
        let bzip2 = bzip2Compress(Array(Self.text[..<450_000]), level: 1)
        let xz = xzCompressBlocks(Array(Self.text[..<400_000]), preset: 1, blockSize: 100_000)
        for (name, stream, format, expected, units) in [
            ("zstd", frames, DecompressionFormat.zstd(), framesText, 4), ("bzip2", bzip2, .bzip2, Array(Self.text[..<450_000]), 4),
            ("xz", xz, .xz(), Array(Self.text[..<400_000]), 4),
        ] {
            let source = try #require(Self.parallel(stream, format, decoders: decoders))
            let result = await Self.drained(source)
            #expect(result.failure == nil && result.bytes == expected, "\(name), \(decoders)")
            #expect(source.unitsProduced.load(ordering: .relaxed) == units, "\(name)")
            #expect(source.decodersStarted.load(ordering: .relaxed) == min(decoders, units), "\(name), \(decoders)")
        }
    }

    /// bzip2 scanned a small chunk at a time (a read each): decoders start between the producer's reads, as matches
    /// complete, and the stream decodes whole; trickled at the smallest chunk.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [64, 4_096])
    func decodersStartBetweenReads(chunk: Int) async throws {
        let text = Array(Self.text[..<450_000])
        let stream = bzip2Compress(text, level: 1)
        let source = try #require(Self.parallel(stream, .bzip2, decoders: 32))
        source.scanChunk = chunk
        let result = await Self.drained(source)
        #expect(result.failure == nil && result.bytes == text)
        #expect(source.decodersStarted.load(ordering: .relaxed) == 4)
    }

    /// The producer's first scan read fails (the stage's header read, at offset 0, succeeded): no unit was queued, so
    /// no decoder started, and the failure reaches the consumer with every buffer and slot back.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func producerFailsBeforeAnyUnit() async throws {
        let stream = bzip2Compress(Array(Self.text[..<450_000]), level: 1)
        // Chunks of 64 bytes, each read from 7 bytes before the last one ended (a magic straddling them): the first holds
        // only the first block's magic (its job waits for the next match), the second's read, at 57, fails.
        let source = try #require(Self.parallel(stream, .bzip2, decoders: 8, failingOffset: 57))
        source.scanChunk = 64
        let result = await Self.drained(source)
        #expect(result.failure == .read(57))
        #expect(result.bytes.isEmpty)
        #expect(source.decodersStarted.load(ordering: .relaxed) == 0)
    }

    /// Cancelled while the producer is between starting decoders (held in its 40th scan read): the stream stops with
    /// the cancellation failure, every buffer and slot back, and only the decoders for the units queued so far started.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func cancelledWhileStartingDecoders() async throws {
        let text = Self.text
        let stream = bzip2Compress(text, level: 1)
        let (reached, signal) = AsyncStream<Void>.makeStream()
        let stage = ChunkGatedStage(bytes: stream, chunk: 4_096, gateAt: 40, reached: signal)
        let source = try #require(ParallelStreamSource.parallel(
            stage: stage, format: .bzip2, file: 0..<stream.count, blockSize: 65_536, decoders: 32, extraBuffers: 2, smallUnits: true
        ))
        source.scanChunk = 4_096
        let task = Task(executorPreference: OwnThreads.executor) { () -> TestFailure? in
            await source.withDecoding { _ in
                do throws(TestFailure) {
                    while let block = try await source.nextBlock() {
                        _ = consume block
                    }
                    return nil
                } catch {
                    return error
                }
            }
        }
        var waiting = reached.makeAsyncIterator()
        _ = await waiting.next()
        task.cancel()
        stage.gate.open()
        let failure = await task.value
        #expect(failure == .engine(.cancelled))
        #expect(source.pool.buffersInUse == 0)
        #expect(source.slotsInUse == 0)
        // 160 KiB scanned: a few blocks' matches queued, far from the 32 decoders and below the stream's blocks (11).
        let started = source.decodersStarted.load(ordering: .relaxed)
        #expect(started >= 1 && started < 12, "\(started)")
    }

    /// Streams one after another, each its own source: a long one at 8 decoders, one cancelled at its first block, then
    /// a short one. Nothing carries over: each starts the decoders its own units need.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func shortAfterLongAndCancelled() async throws {
        let long = xzCompressBlocks(Self.text, preset: 1, blockSize: 100_000)
        let first = try #require(Self.parallel(long, .xz(), decoders: 8))
        #expect(await Self.drained(first).bytes == Self.text)
        #expect(first.decodersStarted.load(ordering: .relaxed) == 8)

        let cancelled = try #require(Self.parallel(bzip2Compress(Self.text, level: 1), .bzip2, decoders: 8))
        let failure: TestFailure? = await Task(executorPreference: OwnThreads.executor) {
            await cancelled.withDecoding { _ in
                do throws(TestFailure) {
                    while let block = try await cancelled.nextBlock() {
                        _ = consume block
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    return nil
                } catch {
                    return error
                }
            }
        }.value
        #expect(failure == .engine(.cancelled))
        #expect(cancelled.pool.buffersInUse == 0 && cancelled.slotsInUse == 0)
        #expect(cancelled.decodersStarted.load(ordering: .relaxed) <= 8)

        let (frames, framesText) = Self.frames([40_000, 25_000])
        let short = try #require(Self.parallel(frames, .zstd(), decoders: 8))
        #expect(await Self.drained(short).bytes == framesText)
        #expect(short.decodersStarted.load(ordering: .relaxed) == 2)
    }
}
