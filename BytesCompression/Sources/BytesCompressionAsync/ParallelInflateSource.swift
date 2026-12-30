//
//  ParallelInflateSource.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
package import BytesAsync
package import BytesCompression
public import Synchronization

/// One DEFLATE stream (a `.gz`, a `.tar.gz`, a ZIP's entry) decoded by several tasks at once, wherever its blocks happen to begin, and handed out as ``StreamBlockSource``
/// hands out a stream: blocks in order, each full but the last, the same bytes, the same errors, the same stop and release.
///
/// ``ParallelStreamSource/make(stage:format:file:blockSize:decoders:chosenFor:expectedSize:extraBuffers:heldBuffers:consumerBuffers:carryCapacity:budget:)`` chooses it, for streams of gzip,
/// zlib, and raw DEFLATE that the stage maps.
///
/// ## How it works
///
/// The engine is `ParallelInflater`'s: lanes decode pieces that begin at blocks they find, without the 32 KB before them, and put them right in order. Here a lane is a
/// child task. Where there's nothing to do it suspends, so no thread waits. One at a time copies the pieces that are right into the pool's blocks, and may wait for a
/// buffer; the others go on until the engine's slots are used up, which is how a slow consumer holds them back.
///
/// The other lanes begin when a piece was worth it (`InflateWork.isWorthMoreLanes`): a stream of stored blocks, or of zeros, is copied by one as fast.
///
/// ## Members
///
/// A gzip file's next member begins where the last one ends, which nobody knows before that; and what lanes have decoded beyond it is lost. So another member is
/// decoded by several only after one that was large. One task decodes all the rest, `bgzip`'s small ones for example, as ``StreamBlockSource`` would.
///
/// ## Whatever is wrong
///
/// The engine doesn't say what. The member that it failed at is decoded again by one task, from its start, which finds out. What was handed out already is passed over,
/// but not blindly: its CRC-32 has to be the same. A file that somebody writes to meanwhile thus can't end well with half of its bytes from before. An error names the
/// block that was being filled, which may be another one than ``StreamBlockSource`` would name: each hands out nothing of the megabyte that it decoded last, and the
/// megabytes of the two begin at different places.
@safe
public final class ParallelInflateSource<Stage: BlockReadingStage>: StreamingBlockSource, @unchecked Sendable {
    // Unchecked: the constants are `Sendable`, but for the input, which is only read; `output` is the task's that hands out a piece (one at a time, each seeing what the last one did, as both have
    // held the engine's lock), or `run()`'s when no lane runs.
    public typealias Failure = Stage.Failure

    public let pool: BlockBufferPool
    public var pools: [BlockBufferPool] { [pool] }
    public let counters = BlockDecodingCounters()
    public let consumedInput = Atomic<Int>(0)
    /// How many tasks decode, at most.
    package let laneCount: Int
    /// How many did (for tests), once ``run()`` has returned.
    package let lanesStarted = Atomic<Int>(0)
    /// How many members several lanes could take part in (for tests).
    package let membersInPieces = Atomic<Int>(0)
    /// The pieces that were decoded before what's before them was (for tests).
    package let piecesAhead = Atomic<Int>(0)
    /// For tests, set before ``run()``: called with the number of each piece before it's handed out.
    package var beforePiece: (@Sendable (Int) -> Void)?
    /// For tests, set before ``run()``: changes the checksum of what was handed out, as if that had been other bytes.
    package var checksumMask: UInt32 = 0
    /// For tests, set before ``run()``: as `ParallelInflater.onPiece`.
    package var onPiece: (@Sendable (Bool) -> Void)? {
        get { work.onPiece }
        set { work.onPiece = newValue }
    }

    /// Keeps the input mapped.
    private let stage: Stage
    private let input: UnsafeRawBufferPointer
    /// Where the input is in the stage's.
    private let file: Range<Int>
    /// Where the stage has to be told again that it's read on.
    private let told = Atomic(0)
    private let format: DeflateFormat
    private let expectedSize: Int?
    private let work: InflateWork
    private let queue: AsyncQueue<Published>
    private let failure = FirstFailure<Failure>()
    private let stopped = Atomic(false)
    private var output = Output()
    private var pieceCount = 0

    private struct Published: Sendable {
        var index: Int
        var buffer: Int
        var rawOffset: Int
        var rawSize: Int
    }

    /// The block that's being filled.
    private struct Output {
        var index = 0
        var rawOffset = 0
        var buffer = -1
        var filled = 0
    }

    /// - Parameters:
    ///   - input: The stream, and nothing after it that isn't the format's; valid as long as `stage`.
    ///   - expectedSize: What it may decode to: a guess that only says how to cut the input.
    @unsafe
    init(
        stage: Stage, input: UnsafeRawBufferPointer, file: Range<Int>, format: DeflateFormat, expectedSize: Int?, sizing: BlockPoolSizing, blockSize: Int, lanes: Int,
        sizes: ParallelInflater.Sizes
    ) {
        self.stage = stage
        unsafe self.input = input
        self.file = file
        self.format = format
        self.expectedSize = expectedSize
        laneCount = lanes
        pool = BlockBufferPool(sizing: sizing, blockCapacity: blockSize)
        queue = AsyncQueue(capacity: max(1, sizing.bufferCount))
        work = InflateWork(slotCount: lanes + 1, sizes: sizes, leftoverByteCount: 0)
    }

    // MARK: Decoding

    public nonisolated(nonsending) func run() async {
        await reserveTaskStack()
        do throws(Failure) {
            try await decode()
            if output.filled > 0 { try await publish() }
            consumedInput.store(unsafe input.count, ordering: .relaxed)
        } catch {
            giveBack()
            return stop(error)
        }
        giveBack()
        // The consumer drains what's queued, then gets `nil`.
        queue.close()
    }

    private func giveBack() {
        if output.buffer >= 0 { pool.release(output.buffer) }
        output.buffer = -1
    }

    /// The members, one after the other.
    private nonisolated(nonsending) func decode() async throws(Failure) {
        var start = 0
        while true {
            // Unsafe: spans over the input. Safe: the stage keeps it mapped, and this keeps the stage.
            guard let body = unsafe InflateWork.headerByteCount(RawSpan(_unsafeBytes: input).extracting(start...), format) else {
                return try await decodeInOrder(from: start)
            }
            let pieces = await decodeInPieces(from: start + body)
            guard case let .finished(end) = work.outcome else {
                if stopped.load(ordering: .relaxed) { throw Failure(.cancelled) }
                return try await decodeInOrder(from: start, handedOut: work.givenByteCount, checksum: handedOutChecksum)
            }
            let trailer = start + body + end
            guard let next = checkTrailer(at: trailer) else {
                return try await decodeInOrder(from: start, handedOut: work.givenByteCount, checksum: handedOutChecksum)
            }
            if unsafe next == input.count || format != .gzip { return }
            start = next
            // Unsafe: a span over the input. Safe: as above.
            switch unsafe InflateWork.isPadding(RawSpan(_unsafeBytes: input).extracting(start...)) {
            case nil: throw failure(.invalidValue)
            case true?: return
            case false?: break
            }
            if unsafe pieces < 4 * laneCount || input.count - start < Self.leastByteCount {
                return try await decodeInOrder(from: start)
            }
        }
    }

    /// Less isn't worth another task: about half a millisecond's work.
    static var leastByteCount: Int { 512 << 10 }

    private var handedOutChecksum: UInt32 { work.checksum ^ checksumMask }

    /// Checks what comes after a stream.
    ///
    /// - Returns: Where the next one begins, or `nil` if anything is wrong.
    private func checkTrailer(at offset: Int) -> Int? {
        let size = format.trailerSize
        guard unsafe input.count - offset >= size else { return nil }
        // Unsafe: a span over the input. Safe: as in `decode()`.
        let bytes = unsafe RawSpan(_unsafeBytes: input).extracting(offset..<(offset + size))
        guard (try? format.checkTrailer(bytes, checksum: handedOutChecksum, length: UInt32(truncatingIfNeeded: work.givenByteCount))) != nil else { return nil }
        return offset + size
    }

    /// Runs the lanes over a stream's blocks.
    ///
    /// - Returns: How many pieces there were. How it ended says the engine.
    private nonisolated(nonsending) func decodeInPieces(from start: Int) async -> Int {
        // A raw stream's CRC-32 too: for `decodeInOrder`.
        unsafe work.start(inputByteCount: input.count - start, expecting: expectedSize, isExact: false, checksum: format == .zlib ? .zlib : .gzip)
        membersInPieces.add(1, ordering: .relaxed)
        let most = min(laneCount, work.windowCount)
        // (The throwing group: the other one boxes each task's closure once more.)
        _ = try? await withThrowingDiscardingTaskGroup { group in
            var isAlone = most > 1
            var count = 1
            while true {
                switch work.step() {
                case .over:
                    lanesStarted.max(count, ordering: .relaxed)
                    return
                case .wait: await withContinuation(of: Void.self) { work.park($0) }
                case let .job(job):
                    await perform(job, start)
                    if isAlone, work.isWorthMoreLanes {
                        isAlone = false
                        count = most
                        let lane: ChildTaskBody = {
                            await reserveTaskStack()
                            await self.runLane(start)
                        }
                        for _ in 1..<most { group.addTask(operation: lane) }
                    }
                }
            }
        }
        piecesAhead.add(work.mendedPieceCount, ordering: .relaxed)
        return work.pieceCount
    }

    private nonisolated(nonsending) func runLane(_ start: Int) async {
        while true {
            switch work.step() {
            case .over: return
            case .wait: await withContinuation(of: Void.self) { work.park($0) }
            case let .job(job): await perform(job, start)
            }
        }
    }

    private nonisolated(nonsending) func perform(_ job: InflateWork.Job, _ start: Int) async {
        if let offset = work.newInput(of: job) { willRead(from: start + offset) }
        let started = MonotonicClock.now
        // Unsafe: a span over the input. Safe: as in `decode()`.
        let slot = unsafe work.perform(job, RawSpan(_unsafeBytes: input).extracting(start...))
        counters.busy.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
        guard let slot else { return }
        beforePiece?(pieceCount)
        pieceCount += 1
        // (Read before it's given back: another lane has the slot then.)
        let consumed = start + slot.position / 8
        let isGood = await write(slot)
        if isGood { consumedInput.store(consumed, ordering: .relaxed) }
        work.gave(slot, isGood: isGood)
    }

    /// Tells the stage how far reading has come, if it wants to know.
    private func willRead(from offset: Int) {
        let next = told.load(ordering: .relaxed)
        // (One lane tells it: the one that gets to change this.)
        guard offset >= next, told.compareExchange(expected: next, desired: .max, ordering: .relaxed).exchanged else { return }
        told.store(stage.willRead(from: file.lowerBound + offset, to: file.upperBound) - file.lowerBound, ordering: .relaxed)
    }

    /// Copies a piece into blocks.
    ///
    /// - Returns: `false` if nobody wants more.
    private nonisolated(nonsending) func write(_ slot: InflateSlot) async -> Bool {
        let count = slot.bytes.byteCount
        var written = 0
        while written < count {
            guard await makeRoom() else { return false }
            written += fill(slot.bytes.extracting(written...))
            if output.filled == pool.blockCapacity {
                do throws(Failure) { try await publish() } catch { return false }
            }
        }
        return true
    }

    // MARK: Blocks

    /// Takes a buffer if there's none.
    private nonisolated(nonsending) func makeRoom() async -> Bool {
        if output.buffer >= 0 { return true }
        guard let taken = await pool.acquire() else { return false }
        output.buffer = taken.detach()
        output.filled = 0
        return true
    }

    /// Copies as much as there's room for.
    private func fill(_ bytes: RawSpan) -> Int {
        let count = min(bytes.byteCount, pool.blockCapacity - output.filled)
        pool.withMutableBytes(output.buffer, at: output.filled, count: count) { $0.copyBytes(from: bytes.extracting(0..<count), toByteOffset: 0) }
        output.filled += count
        return count
    }

    /// Hands the block to the consumer.
    private nonisolated(nonsending) func publish() async throws(Failure) {
        let block = Published(index: output.index, buffer: output.buffer, rawOffset: output.rawOffset, rawSize: output.filled)
        output = Output(index: block.index + 1, rawOffset: block.rawOffset + block.rawSize)
        guard await queue.push(block) else {
            pool.release(block.buffer)
            throw Failure(.cancelled)
        }
    }

    // MARK: One task

    /// Decodes from the member at `start` to the input's end.
    ///
    /// - Parameters:
    ///   - handedOut: How many of its bytes were handed out already, and `checksum`, theirs.
    private nonisolated(nonsending) func decodeInOrder(from start: Int, handedOut: Int = 0, checksum expected: UInt32 = 0) async throws(Failure) {
        let checksums = format == .zlib ? DeflateFormat.zlib : .gzip
        var left = handedOut, checksum = checksums.initialChecksum
        var chunks = ChunkedDecompressor()
        var target = 0
        do throws(BytesError) {
            // Unsafe: the input. Safe: as in `decode()`.
            unsafe chunks.borrowInput(UnsafeRawBufferPointer(rebasing: input[start...]))
            try chunks.start(.deflate(format), decodedSize: nil)
        } catch {
            throw failure(error)
        }
        while true {
            if Task.isCancelled || stopped.load(ordering: .relaxed) { throw Failure(.cancelled) }
            willRead(from: unsafe input.count - chunks.pendingInput.count)
            let started = MonotonicClock.now
            let step: ChunkedDecompressor.Step
            do throws(BytesError) {
                // Unsafe: a pointer into the decompressor's buffer `target`. Safe: read before the next call into that one.
                unsafe step = try chunks.nextChunk(into: target)
            } catch {
                throw failure(error)
            }
            counters.busy.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
            guard case let .chunk(bytes, isLast) = unsafe step else { throw failure(.insufficientData) }
            var offset = 0
            if left > 0 {
                offset = min(left, bytes.count)
                checksum = unsafe checksums.checksum(RawSpan(_unsafeBytes: bytes).extracting(0..<offset), continuing: checksum)
                left -= offset
                // Other bytes than before: whatever comes next, what's handed out isn't this stream's.
                if left == 0 || isLast, left > 0 || checksum != expected { throw failure(.checksumMismatch) }
            }
            while offset < bytes.count {
                guard await makeRoom() else { throw Failure(.cancelled) }
                offset += unsafe fill(RawSpan(_unsafeBytes: bytes).extracting(offset...))
                if output.filled == pool.blockCapacity { try await publish() }
            }
            // (Never back: what's passed over was counted.)
            consumedInput.max(unsafe input.count - chunks.pendingInput.count, ordering: .relaxed)
            if isLast { return }
            target ^= 1
        }
    }

    private func failure(_ error: BytesError) -> Failure { Failure(.decoding(error, block: output.index, kind: .stream)) }

    // MARK: Consuming

    public nonisolated(nonsending) func nextBlock() async throws(Failure) -> DecodedBlock? {
        let started = MonotonicClock.now
        let block = await queue.pop()
        counters.wait.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
        if let block {
            return DecodedBlock(index: block.index, buffer: BlockBufferPool.Buffer(adopting: block.buffer, in: pool), rawOffset: block.rawOffset, rawSize: block.rawSize)
        }
        if let failure = failure.failure { throw failure }
        if stopped.load(ordering: .relaxed) { throw Failure(.cancelled) }
        return nil
    }

    public func stop(_ failure: Failure?) {
        self.failure.record(failure ?? Failure(.cancelled))
        stopped.store(true, ordering: .relaxed)
        // The engine first: who waits for a buffer then finds it over.
        work.stop()
        pool.close()
        queue.close()
    }

    public func releaseUnconsumed() {
        queue.drain { pool.release($0.buffer) }
    }
}

// MARK: - Choosing it

extension ParallelInflateSource {
    /// Decoded bytes a second of a lane, with its share of putting pieces right, and of what only one lane at a time does (putting right, checking, copying), of an M3 Ultra's performance core.
    /// Their ratio is what matters, and holds on any core: more lanes wait for the one. (`RESULTS.md`, 2026-12-29.)
    static var laneRate: Double { 0.8e9 }
    static var orderedRate: Double { 3.2e9 }

    /// The lanes that a machine keeps busy with one stream.
    package static func lanes(on system: SystemResources) -> Int {
        system.decoders(decodingAt: laneRate, consumedInOrderAt: orderedRate)
    }

    /// The source, or `nil` where one task does as well: small streams, ones that have to be read, fewer than three lanes (two take half as much CPU time again to save a quarter).
    ///
    /// - Parameter sizes: How to cut the input, for tests; also takes small streams.
    package static func make(
        stage: Stage, format: DeflateFormat, file: Range<Int>, blockSize: Int, decoders: Int, chosenFor system: SystemResources? = nil, expectedSize: Int? = nil,
        extraBuffers: Int, heldBuffers: Int = 0, consumerBuffers: Int = 1, carryCapacity: Int = 0, budget: Int? = nil, sizes: ParallelInflater.Sizes? = nil
    ) -> ParallelInflateSource? {
        guard decoders >= 3, sizes != nil || file.count >= leastByteCount,
              // Unsafe: the stage's mapping. Safe: the source keeps the stage.
              let input = unsafe ParallelStreamSource.mappedInput(stage: stage, file: file)
        else { return nil }
        let sizes = sizes ?? .forBlocks
        // Pieces wait in the engine's slots: more blocks than these would only be more memory.
        let sizing = BlockBufferPool.sizing(
            blockCapacity: blockSize, carryCapacity: carryCapacity, decoders: 1, extraBuffers: min(extraBuffers, 2), heldBuffers: heldBuffers,
            consumerBuffers: consumerBuffers, budget: budget
        )
        let room = (budget ?? ParallelStreamSource<Stage>.defaultBudget) - sizing.byteCount
        let lanes = min(decoders, Self.lanes(on: system ?? .current), max(0, room) / sizes.slotByteCount - 1)
        guard lanes >= 3 else { return nil }
        // gzip's last four bytes are the last member's size, modulo 4 GB: a guess like any.
        var expectedSize = expectedSize
        if expectedSize == nil, format == .gzip, file.count >= 18 {
            expectedSize = unsafe Int(UInt32(littleEndian: input.loadUnaligned(fromByteOffset: input.count - 4, as: UInt32.self)))
        }
        if let size = expectedSize, size < file.count / 2 || size / 1100 > file.count { expectedSize = nil }
        return unsafe ParallelInflateSource(
            stage: stage, input: input, file: file, format: format, expectedSize: expectedSize, sizing: sizing, blockSize: blockSize, lanes: lanes, sizes: sizes
        )
    }
}
