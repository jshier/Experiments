import Bytes
import BytesCompression
import BytesCompressionAsync
import BytesTesting
import BytesTestSupport
import Synchronization
import Testing

/// A framed stream's decoders start as its producer queues blocks (`WorkerStarts`): one per block, up to the count. Before,
/// every framed stream (a `pbz` stream in an upstream source's blocks, as in AEA segments; a `pbz` file past the blocks
/// described up front, or one whose headers don't frame it) started the count, 32 with NativeAEA's every core, for
/// however few blocks it had (Writeups/R3-Second-Pass-Plan-2026-12-21.md). An indexed stream starts
/// `min(decoders, blocks)` up front, as before.
@Suite struct BlockDecoderStartTests {
    static let text = BlockDecoderTests.text

    /// Decodes `blocks` (a `pbz` stream in `segments`' blocks) while `segments` runs, as NativeAEA's payload does.
    static func drainOverUpstream(
        _ blocks: ParallelBlockDecoder<UpstreamBlocks<TestFailure>>, _ segments: ParallelBlockDecoder<MemoryStage>
    ) async -> Result<[UInt8], TestFailure> {
        await withDiscardingTaskGroup { group in
            group.addTask { await segments.run() }
            do throws(TestFailure) {
                return try await .success(drain(blocks))
            } catch {
                return .failure(error)
            }
        }
    }

    /// Fewer blocks than decoders in an upstream source's blocks: exactly a decoder per block; the segments' own
    /// (indexed) decoders are `min(decoders, segments)`, started up front.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 2, 3, 8, 32])
    func decodersStartPerBlock(decoders: Int) async throws {
        let stream = try pbzStream(Self.text, blockSize: 131_072)
        let segments = BlockDecoderTests.segments(of: stream, size: 10_000, decoders: decoders, extraBuffers: 2)
        let blocks = ParallelBlockDecoder(pbz: .zlib, blockSize: 131_072, upstream: segments, decoders: decoders, extraBuffers: 1)
        #expect(try await Self.drainOverUpstream(blocks, segments).get() == Self.text)
        #expect(blocks.decodersStarted.load(ordering: .relaxed) == min(decoders, 3), "\(decoders)")
        let segmentCount = (stream.count + 9_999) / 10_000
        #expect(segments.decodersStarted.load(ordering: .relaxed) == min(decoders, segmentCount), "\(decoders)")
        #expect(blocks.pools.allSatisfy { $0.buffersInUse == 0 })
    }

    /// Empty framed streams start no decoder and end (or fail) without waiting: slices over an empty range, a `pbz`
    /// stream that is only its header over upstream segments, and that header cut short (the producer fails first).
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 8])
    func emptyStreamsStartNoDecoder(decoders: Int) async throws {
        let empty = ParallelBlockDecoder(stage: MemoryStage(bytes: [], blocks: []), slices: 4_096, file: 0..<0, extraBuffers: 1)
        #expect(try await drain(empty) == [])
        #expect(empty.decodersStarted.load(ordering: .relaxed) == 0)

        let header = try pbzStream([], blockSize: 65_536)
        #expect(header.count == PBZ.headerSize)
        let segments = BlockDecoderTests.segments(of: header, size: 10_000, decoders: decoders, extraBuffers: 2)
        let blocks = ParallelBlockDecoder(pbz: .zlib, blockSize: 65_536, upstream: segments, decoders: decoders, extraBuffers: 1)
        #expect(try await Self.drainOverUpstream(blocks, segments).get() == [])
        #expect(blocks.decodersStarted.load(ordering: .relaxed) == 0)
        #expect(blocks.pools.allSatisfy { $0.buffersInUse == 0 })

        let cut = Array(header.prefix(7))
        let cutSegments = BlockDecoderTests.segments(of: cut, size: 10_000, decoders: decoders, extraBuffers: 2)
        let cutBlocks = ParallelBlockDecoder(pbz: .zlib, blockSize: 65_536, upstream: cutSegments, decoders: decoders, extraBuffers: 1)
        let (taken, failure) = await withUpstream(cutSegments, cutBlocks) { await collect(cutBlocks) }
        #expect(taken.isEmpty && failure != nil, "\(String(describing: failure))")
        #expect(cutBlocks.decodersStarted.load(ordering: .relaxed) == 0)
        #expect(cutBlocks.pools.allSatisfy { $0.buffersInUse == 0 })
    }

    /// A `pbz` file whose block headers don't frame it to its end (cut inside block 2's) isn't described up front: its
    /// producer queues blocks 0 and 1, starting a decoder each, then fails.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func framingFailsAfterTwoBlocks() async throws {
        let stream = try pbzStream(Self.text, blockSize: 131_072)
        let ranges = try BlockDecoderStopTests.storedRanges(stream, blockSize: 131_072)
        let cut = Array(stream.prefix(ranges[1].upperBound + 5))
        let file = ParallelBlockDecoder(
            stage: MemoryStage(bytes: cut, blocks: []), pbz: .zlib, blockSize: 131_072, file: 0..<cut.count, decoders: 8, extraBuffers: 1
        )
        let (taken, failure) = await file.withDecoding { _ in await collect(file) }
        #expect(taken == [0, 1] && failure == .engine(.framing(.blockHeaderCutShort)))
        #expect(file.decodersStarted.load(ordering: .relaxed) == 2)
        #expect(file.pools.allSatisfy { $0.buffersInUse == 0 })
    }

    /// The producer fails before queueing a block: a `pbz` file's first block header unreadable, or the upstream
    /// source's first segment failing. No decoder starts; the failure reaches the consumer, every buffer back.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func producerFailsBeforeAnyBlock() async throws {
        let stream = try pbzStream(Self.text, blockSize: 131_072)
        let file = ParallelBlockDecoder(
            stage: MemoryStage(bytes: stream, blocks: [], failingOffset: PBZ.headerSize), pbz: .zlib, blockSize: 131_072,
            file: 0..<stream.count, decoders: 8, extraBuffers: 1
        )
        let (taken, failure) = await file.withDecoding { _ in await collect(file) }
        #expect(taken.isEmpty && failure == .read(PBZ.headerSize))
        #expect(file.decodersStarted.load(ordering: .relaxed) == 0)
        #expect(file.pools.allSatisfy { $0.buffersInUse == 0 })

        let segments = BlockDecoderTests.segments(of: stream, size: 10_000, decoders: 8, extraBuffers: 2) { stage in
            var stage = stage
            stage.failing = [0: 0]
            return stage
        }
        let blocks = ParallelBlockDecoder(pbz: .zlib, blockSize: 131_072, upstream: segments, decoders: 8, extraBuffers: 1)
        let (upstreamTaken, upstreamFailure) = await withUpstream(segments, blocks) { await collect(blocks) }
        #expect(upstreamTaken.isEmpty && upstreamFailure == .verify(0))
        #expect(blocks.decodersStarted.load(ordering: .relaxed) == 0)
        #expect(blocks.pools.allSatisfy { $0.buffersInUse == 0 })
    }

    /// Cancelled mid-stream while the producer waits for upstream bytes (the segment where block 2's stored bytes start
    /// is held): blocks 0 and 1 at most were queued, so at most two of the 8 decoders started; everything stops, every
    /// buffer back.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func cancelledMidStream() async throws {
        let stream = try BlockDecoderStopTests.big.get()
        let ranges = try BlockDecoderStopTests.storedRanges(stream)
        let gate = Gate()
        let held = ranges[2].lowerBound / 4_096
        let segments = BlockDecoderTests.segments(of: stream, size: 4_096, decoders: 8, extraBuffers: 2) { stage in
            var stage = stage
            stage.held = [held]
            stage.gate = gate
            return stage
        }
        let blocks = ParallelBlockDecoder(pbz: .zlib, blockSize: BlockDecoderStopTests.blockSize, upstream: segments, decoders: 8, extraBuffers: 1)
        let (taken, failure) = await Task(executorPreference: OwnThreads.executor) { () -> ([Int], TestFailure?) in
            await withUpstream(segments, blocks) {
                var taken: [Int] = []
                do throws(TestFailure) {
                    while let block = try await blocks.nextBlock() {
                        taken.append(block.index)
                        _ = consume block
                        // The producer is held at block 2 at the latest: cancel, then let the held segment go.
                        withUnsafeCurrentTask { $0?.cancel() }
                        gate.open()
                    }
                    return (taken, nil)
                } catch {
                    return (taken, error)
                }
            }
        }.value
        #expect(taken == [0] && failure == .engine(.cancelled))
        let started = blocks.decodersStarted.load(ordering: .relaxed)
        #expect(started >= 1 && started <= 2, "\(started)")
        #expect(blocks.pools.allSatisfy { $0.buffersInUse == 0 })
    }

    /// Streams one after another, each its own source: a `pbz` file past the blocks described up front at 8 decoders
    /// (all 8 start), then a short stream over an upstream source (one per block). Nothing carries over.
    @Test(.ownThreads(timeLimit: .minutes(1)))
    func shortAfterLong() async throws {
        let limit = ParallelBlockDecoder<MemoryStage>.describedBlockLimit
        let many = SampleBytes.text((limit + 1) * 16, seed: 9)
        let manyStream = try pbzStream(many, blockSize: 16)
        let long = ParallelBlockDecoder(
            stage: MemoryStage(bytes: manyStream, blocks: []), pbz: .zlib, blockSize: 16, file: 0..<manyStream.count, decoders: 8,
            extraBuffers: 3
        )
        #expect(try await drain(long) == many)
        #expect(long.decodersStarted.load(ordering: .relaxed) == 8)

        let stream = try pbzStream(Array(Self.text[..<200_000]), blockSize: 131_072)
        let segments = BlockDecoderTests.segments(of: stream, size: 10_000, decoders: 8, extraBuffers: 2)
        let short = ParallelBlockDecoder(pbz: .zlib, blockSize: 131_072, upstream: segments, decoders: 8, extraBuffers: 1)
        #expect(try await Self.drainOverUpstream(short, segments).get() == Array(Self.text[..<200_000]))
        #expect(short.decodersStarted.load(ordering: .relaxed) == 2)
    }
}
