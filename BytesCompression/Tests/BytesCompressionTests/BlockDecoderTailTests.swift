import Bytes
import BytesAsync
import BytesCompression
import BytesCompressionAsync
import BytesTesting
import BytesTestSupport
import Synchronization
import Testing

// An indexed stream's blocks are claimed largest stored first near the front (its last ones since 2026-12-05: in index
// order, the slowest of Xcode's `.aea` segments finished alone, 4.5 s of 32 decoders' time; all since 2026-12-29: fewer
// buffers for the same speed). The hazards: the slots, by index, must hold
// blocks published out of order; the block the consumer waits for must find a buffer; a decoder past a failing block must go on claiming, since a later claim
// can be a lower block (or the consumer waits forever for it, and the lowest failing block isn't the one reported);
// and a stop must still release every buffer.

@Suite struct BlockDecoderTailTests {
    /// 30 blocks of 10,000 bytes, each text then random bytes in its own proportion (so their stored sizes rise and fall
    /// along the stream, and rise over the last few: any tail's order differs from the index order), two of them all
    /// random (stored as they are), in an indexed stream.
    static let data = [6, 2, 9, 4, 7, 1, 8, 3, 5, 10, 9, 2, 6, 4, 8, 1, 7, 3, 5, 8, 2, 10, 6, 1, 4, 3, 5, 7, 8, 9].enumerated().flatMap { index, tenths in
        let text = 10_000 - tenths * 1_000
        return SampleBytes.text(text, seed: UInt64(index)) + SampleBytes.random(10_000 - text, seed: UInt64(index))
    }

    static let stream = Result { try BlockDecoderTests.indexedStream(blockSize: 10_000, of: data) }

    /// The order the engine claims `blocks` in when decoding holds `tail` of them: each time the largest stored (the first
    /// among equals, stored ones last) of those near the first unclaimed one, unless enough later ones went before that one: half of
    /// what decoding holds, all but one of it for the last `tail` claims.
    static func claimOrder(_ blocks: [BlockJob], tail: Int) -> [Int] {
        guard tail > 1 else { return Array(blocks.indices) }
        var left = Array(blocks.indices)
        var order: [Int] = []
        while let first = left.first {
            let isTail = left.count <= tail
            let overtaken = order.count(where: { $0 > first })
            let near = left.filter { $0 <= first + (isTail ? tail - 1 : tail / 2) }
            let next = overtaken >= (isTail ? tail - 1 : tail / 2) ? first : near.max { first, second in
                let (a, b) = (blocks[first].isStored ? 0 : blocks[first].storedSize, blocks[second].isStored ? 0 : blocks[second].storedSize)
                return a != b ? a < b : first > second
            }!
            order.append(next)
            left.removeAll { $0 == next }
        }
        return order
    }

    /// Whatever the blocks' sizes and however many decoding holds: every block is claimed once, and before any block fewer later ones than decoding holds, or
    /// the consumer could wait for one that finds no buffer.
    @Test func noBlockIsOvertakenByMoreThanDecodingHolds() {
        var generator = SplitMix64(seed: 29)
        for round in 0..<300 {
            let count = Int.random(in: 1...120, using: &generator), reach = Int.random(in: 2...(round % 3 == 0 ? 140 : 12), using: &generator)
            let blocks = (0..<count).map { index in
                // Few sizes, so that many are equal; some rising to the end, the worst case for the lowest ones.
                let size = round % 5 == 0 ? index + 1 : Int.random(in: 1...6, using: &generator)
                return BlockJob(index: index, rawOffset: 0, rawSize: size == 6 ? 6 : 1_000, storedSize: size, fileOffset: 0)
            }
            let stage = MemoryStage(bytes: [], blocks: blocks)
            let order = ParallelBlockDecoder<MemoryStage>.largestFirst(0..<count, reach: reach, stage: stage) { stage, index in stage.block(index) }
            #expect(order == Self.claimOrder(blocks, tail: reach))
            #expect(order.sorted() == Array(0..<count))
            var claimed = Set<Int>()
            for block in order {
                #expect(claimed.count(where: { $0 > block }) < reach)
                #expect(block < (0..<count).first { !claimed.contains($0) }! + reach)
                claimed.insert(block)
            }
        }
    }

    /// One decoder claims, decodes, and verifies each block in turn, so the stage sees the claim order. The data still comes out in order.
    @Test(arguments: [1, 3, 6])
    func largestAreClaimedFirst(extraBuffers: Int) async throws {
        let (plain, raw) = try Self.stream.get()
        var stage = plain
        let order = BlockOrder()
        stage.order = order
        let source = ParallelBlockDecoder(
            stage: stage, blocks: 0..<stage.blocks.count, format: .deflate(.zlib), blockCapacity: 10_000, decoders: 1,
            extraBuffers: extraBuffers, scratchCapacity: 10_064
        )
        #expect(try await drain(source) == raw)
        #expect(source.pool.buffersInUse == 0)
        let expected = Self.claimOrder(stage.blocks, tail: 1 + extraBuffers)
        #expect(expected != Array(stage.blocks.indices), "the order is the index order: the test proves nothing")
        #expect(order.blocks.withLock { $0 } == expected)
    }

    /// A `pbz` file's blocks are described from their headers up front, so they are claimed largest first too (one
    /// decoder: the stage sees the claim order); past ``ParallelBlockDecoder/describedBlockLimit`` blocks, a producer
    /// reads the headers as decoders go, in order.
    @Test func largestPBZBlocksAreClaimedFirst() async throws {
        let stream = try pbzStream(Self.data, blockSize: 10_000)
        var stage = MemoryStage(bytes: stream, blocks: [])
        let order = BlockOrder()
        stage.order = order
        let file = ParallelBlockDecoder(stage: stage, pbz: .zlib, blockSize: 10_000, file: 0..<stream.count, decoders: 1, extraBuffers: 3)
        #expect(try await drain(file) == Self.data)
        #expect(file.pool.buffersInUse == 0)
        // The blocks as an indexed stream describes them (the same zlib blocks, laid end to end).
        let (indexed, _) = try Self.stream.get()
        let expected = Self.claimOrder(indexed.blocks, tail: 4)
        #expect(expected != Array(indexed.blocks.indices))
        #expect(order.blocks.withLock { $0 } == expected)

        // One block more than are described up front: produced as decoders go, in order, all decoded.
        let limit = ParallelBlockDecoder<MemoryStage>.describedBlockLimit
        let many = SampleBytes.text((limit + 1) * 16, seed: 9)
        let manyStream = try pbzStream(many, blockSize: 16)
        var manyStage = MemoryStage(bytes: manyStream, blocks: [])
        let manyOrder = BlockOrder()
        manyStage.order = manyOrder
        let produced = ParallelBlockDecoder(stage: manyStage, pbz: .zlib, blockSize: 16, file: 0..<manyStream.count, decoders: 1, extraBuffers: 3)
        #expect(try await drain(produced) == many)
        #expect(manyOrder.blocks.withLock { $0 } == Array(0...limit))
    }

    /// Out-of-order claims with the smallest pools and every decoder count: the stream decodes to the end (a slot
    /// overwritten, or a block the consumer waits for left without a buffer, would hang or corrupt it), every buffer
    /// back. The consumer lags, so decoding runs as far ahead as the pool lets it.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 2, 3, 4, 8], [0, 1, 2])
    func reorderedTailFinishes(decoders: Int, extraBuffers: Int) async throws {
        try await Self.decodeToTheEnd(decoders: decoders, extraBuffers: extraBuffers, blockSize: 10_000)
    }

    static func decodeToTheEnd(decoders: Int, extraBuffers: Int, blockSize: Int) async throws {
        let (stage, raw) = try BlockDecoderTests.indexedStream(blockSize: blockSize, of: data)
        let source = ParallelBlockDecoder(
            stage: stage, blocks: 0..<stage.blocks.count, format: .deflate(.zlib), blockCapacity: blockSize, decoders: decoders,
            extraBuffers: extraBuffers, scratchCapacity: blockSize + 64
        )
        let pool = source.pool
        let published = PublishedBlocks()
        source.observer = { if case let .published(block) = $0 { published.record(block) } }
        let blockCount = stage.blocks.count
        let decoded: Result<[UInt8], TestFailure> = await source.withDecoding { _ in
            var joined: [UInt8] = []
            do throws(TestFailure) {
                while let block = try await source.nextBlock() {
                    #expect(block.rawOffset == joined.count)
                    joined.append(copying: pool.bytes(block.buffer.index, at: 0, count: block.rawSize))
                    let index = block.index
                    _ = consume block
                    // A lagging consumer: every buffer fills before it takes the next block, so
                    // the blocks published span as far as they can (a slot per buffer alone is overwritten).
                    await published.wait(above: index, count: min(pool.count, blockCount - index - 1))
                }
            } catch {
                return .failure(error)
            }
            return .success(joined)
        }
        #expect(try decoded.get() == raw)
        #expect(source.pool.buffersInUse == 0)
    }

    /// A block failing among the reordered tail: the first block claimed there fails at once, a lower one claimed after
    /// it fails later. The consumer gets every block before the lower one, then its failure (one decoder: it must go on
    /// past its own failure and past claims above it, or no one decodes the lower blocks and the consumer waits forever).
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 2, 8])
    func lowestFailingBlockInTheTail(decoders: Int) async throws {
        let (plain, _) = try Self.stream.get()
        let tail = Array(Self.claimOrder(plain.blocks, tail: decoders + 3).suffix(decoders + 3))
        let first = tail[0]
        let lower = try #require(tail.dropFirst().first { $0 < first }, "no lower block claimed after the first: \(tail)")
        var stage = plain
        stage.failing = [first: 0]
        stage.failsAfter = [lower: first]
        for _ in 0..<3 {
            stage.failed = FailedBlocks()
            let source = ParallelBlockDecoder(
                stage: stage, blocks: 0..<stage.blocks.count, format: .deflate(.zlib), blockCapacity: 10_000, decoders: decoders,
                extraBuffers: 3, scratchCapacity: 10_064
            )
            let (blocks, failure) = await source.withDecoding { _ in await collect(source) }
            #expect(blocks == Array(0..<lower) && failure == .verify(lower))
            #expect(source.pool.buffersInUse == 0)
        }

        // A longer tail, one block failing: claimed after it, a higher block (past the failure: dropped) and then lower
        // ones, which a decoder giving up at the higher one would leave undecoded.
        let longTail = Array(Self.claimOrder(plain.blocks, tail: decoders + 10).suffix(decoders + 10))
        let failing = try #require(longTail.indices.first { position in
            let after = longTail[(position + 1)...]
            guard let higher = after.firstIndex(where: { $0 > longTail[position] }) else { return false }
            return longTail[(higher + 1)...].contains { $0 < longTail[position] }
        }.map { longTail[$0] }, "no failing block with a higher claim, then a lower one, after it: \(longTail)")
        var single = plain
        single.failing = [failing: 0]
        let source = ParallelBlockDecoder(
            stage: single, blocks: 0..<single.blocks.count, format: .deflate(.zlib), blockCapacity: 10_000, decoders: decoders,
            extraBuffers: 10, scratchCapacity: 10_064
        )
        let (blocks, failure) = await source.withDecoding { _ in await collect(source) }
        #expect(blocks == Array(0..<failing) && failure == .verify(failing))
        #expect(source.pool.buffersInUse == 0)
    }

    /// Cancelling while the tail's blocks are published out of order (its last-claimed block held back): the consumer
    /// gets the cancellation failure, and every buffer comes back, the published blocks' included.
    @Test(.ownThreads(timeLimit: .minutes(1))) func cancellingInTheTailReleasesEveryBuffer() async throws {
        let (plain, _) = try Self.stream.get()
        let tailCount = 4 + 4
        let tailStart = plain.blocks.count - tailCount
        let order = Self.claimOrder(plain.blocks, tail: tailCount)
        var stage = plain
        let gate = Gate()
        stage.held = [order[order.count - 1]]
        stage.gate = gate
        let source = ParallelBlockDecoder(
            stage: stage, blocks: 0..<stage.blocks.count, format: .deflate(.zlib), blockCapacity: 10_000, decoders: 4,
            extraBuffers: 4, scratchCapacity: 10_064
        )
        // The tail's blocks but the held one, published (the observer only signals: it runs under the source's lock).
        let tailPublished = AsyncLatch(count: tailCount - 1)
        source.observer = { if case let .published(block) = $0, block >= tailStart { tailPublished.arrive() } }
        let failure: TestFailure? = await Task(executorPreference: OwnThreads.executor) {
            let result: TestFailure? = await source.withDecoding { _ in
                do throws(TestFailure) {
                    for _ in 0..<tailStart {
                        guard let block = try await source.nextBlock() else { return .consumer }
                        _ = consume block
                    }
                    // The tail's other blocks are published meanwhile.
                    await tailPublished.wait()
                    withUnsafeCurrentTask { $0?.cancel() }
                    gate.open()
                    while let block = try await source.nextBlock() {
                        _ = consume block
                    }
                    return nil
                } catch {
                    return error
                }
            }
            return result
        }.value
        #expect(failure == .engine(.cancelled))
        #expect(source.pool.buffersInUse == 0)
    }
}

/// Every decoder count and small pool, over blocks small enough for long tails of varied sizes.
@Suite(.bulk) struct BlockDecoderTailBulkTests {
    @Test(.ownThreads(timeLimit: .minutes(5)), arguments: 1...8, [700, 3_000])
    func reorderedTailsFinish(decoders: Int, blockSize: Int) async throws {
        for extraBuffers in 0...4 {
            try await BlockDecoderTailTests.decodeToTheEnd(decoders: decoders, extraBuffers: extraBuffers, blockSize: blockSize)
        }
    }
}

/// The blocks a ``ParallelBlockDecoder`` has published (its observer records them, under the source's lock), for a
/// consumer to wait until as many as it wants are waiting to be taken.
final class PublishedBlocks: Sendable {
    private struct State {
        var published = Set<Int>()
        var wanted: (above: Int, count: Int)?
        var waiter: CheckedContinuation<Void, Never>?

        func has(above: Int, count: Int) -> Bool { published.count { $0 > above } >= count }
    }

    private let state = Mutex(State())

    func record(_ block: Int) {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.published.insert(block)
            guard let wanted = state.wanted, state.has(above: wanted.above, count: wanted.count) else { return nil }
            state.wanted = nil
            return state.waiter.take()
        }
        waiter?.resume()
    }

    /// Suspends until `count` blocks past `above` are published (one task waits at a time), or until the task is
    /// cancelled (the time limit's cancellation), which records an issue: a missing signal fails instead of hanging.
    func wait(above: Int, count: Int) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state -> Bool in
                    if state.has(above: above, count: count) || Task.isCancelled { return true }
                    state.wanted = (above, count)
                    state.waiter = continuation
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
                state.wanted = nil
                return state.waiter.take()
            }
            waiter?.resume()
        }
        if Task.isCancelled, !state.withLock({ $0.has(above: above, count: count) }) {
            Issue.record("cancelled waiting for \(count) blocks published past block \(above)")
        }
    }
}
