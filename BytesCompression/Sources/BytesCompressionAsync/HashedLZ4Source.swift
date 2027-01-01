internal import Bytes
internal import BytesAsync
internal import BytesCompression
package import Synchronization

/// An `.lz4` stream whose blocks can't be decoded apart (linked blocks, `lz4`'s default from 1.12 on, which reach 64 KiB
/// back into the ones before them) decoded in order, as ``StreamBlockSource`` decodes it, with everything around the
/// decoding on tasks beside it.
///
/// Three tasks (a discarding task group in ``run()``):
/// - The reader reads the file into two buffers in turn, one while the other's bytes are decoded.
/// - The decoder (`run()`'s own) decodes them straight into the pool's buffers, each after the last 64 KiB of the one before
///   it, copied into the room before its block. It queues each full buffer for the hasher with a note of the frames in it
///   (``Piece``).
/// - The hasher hashes the buffers' bytes into their frames' content checksums, compares each at its frame's end, and only
///   then hands the block to the consumer: nothing of a frame that ends in a block goes out with a checksum that's wrong
///   there (blocks before the one it ends in are out, as they are from a ``StreamBlockSource``).
///
/// So everything that takes time, reading, decoding, XXH32 (half as long as decoding), and the consumer's writing,
/// overlaps, and there's no copy from a decoder's window. ``ParallelStreamSource/make(stage:format:file:blockSize:decoders:chosenFor:expectedSize:extraBuffers:heldBuffers:consumerBuffers:carryCapacity:budget:)``
/// chooses it for a file worth the tasks (``minimumSize``).
///
/// **Memory:** the pool (a ``StreamBlockSource``'s, with 64 KiB more a buffer), 64 KiB of history, two input buffers of 2 MiB
/// (4 for frames of 4 MiB blocks), and the frame decoder's own: a block that the input's buffers cut, and one that doesn't end
/// where the pool's do. The queue between the tasks holds a piece for each of the pool's buffers and waits when it's full.
///
/// **How it ends:** the reader returns at the file's end, after a read that failed (which the decoder reports when it gets
/// there), or when the decoder has ended, which refuses its next piece; it waits for nothing else. The decoder returns at the
/// stream's end or its first failure and closes the queue; the hasher finishes what's queued, so a checksum that fails before
/// the decoder's failure is the one reported, and returns. ``stop(_:)`` (the consumer's, a cancellation's, or a failed
/// checksum's) closes the pool and both queues, which ends every wait; buffers still queued go back to the pool once all three
/// have ended.
package final class HashedLZ4Source<Stage: BlockReadingStage>: StreamingBlockSource, @unchecked Sendable {
    // Unchecked: `stage` and `file` are constants; the rest is the pool, the queues, atomics, and a mutex, each `Sendable`.
    // A buffer's bytes are written by the decoder until it's queued with its last piece, then read (its bytes hashed so far
    // are done with: the decoder never rewrites them); the hasher reads only what a piece covers.
    package typealias Failure = Stage.Failure

    /// The smallest file decoded so: under it, `StreamBlockSource`, whose one task is done before another would help.
    package static var minimumSize: Int { 512 << 10 }

    package let pool: BlockBufferPool
    package var pools: [BlockBufferPool] { [pool] }
    package let counters = BlockDecodingCounters()
    package let consumedInput = Atomic<Int>(0)

    private let stage: Stage
    private let file: Range<Int>
    private let inputCapacity: Int
    /// What's read, for the decoder, in order: it's done with a buffer when it asks for the next.
    private let read = AsyncHandoff<Input>()
    /// What's decoded, for the hasher, in order.
    private let decoded: AsyncQueue<Piece>
    /// Blocks hashed, for the consumer, in order.
    private let queue: AsyncQueue<Piece>
    private let failure = FirstFailure<Failure>()
    private let stopped = Atomic<Bool>(false)

    /// Bytes read: `count` in input buffer `buffer` (0 or 1), or the failure of reading them.
    struct Input: Sendable {
        var buffer: Int
        var count = 0
        var failure: Failure?
    }

    /// A stretch of a buffer's bytes that belongs to one frame, from where the one before it ends.
    struct Stretch: Sendable {
        /// Where it ends in the block.
        var end = 0
        /// Whether its bytes go into a content checksum.
        var isHashed = false
        /// Whether its frame ends with it, and (hashed) with this checksum.
        var endsFrame = false
        var checksum: UInt32 = 0
    }

    /// A buffer's bytes from `start` for the hasher: usually all of a block, in a stretch or two. A block with more frames
    /// than a piece has room for goes in several, the last of which hands it on (`size`).
    struct Piece: Sendable {
        var index = 0
        var buffer = -1
        var rawOffset = 0
        /// The block's size, with its last piece; -1 before.
        var size = -1
        var start = 0
        var stretches = InlineArray<4, Stretch>(repeating: Stretch())
        var count = 0
    }

    /// The source for `file`, as ``ParallelStreamSource``'s factory is asked for one, or `nil` for what a
    /// ``StreamBlockSource`` decodes as well: a file under `minimumSize`, one task to use, or a first frame without a content
    /// checksum (or that isn't one). `minimumSize` and `inputCapacity`, the bytes read at a time, are for tests.
    package convenience init?(
        stage: Stage, file: Range<Int>, blockSize: Int, decoders: Int, extraBuffers: Int, heldBuffers: Int = 0, consumerBuffers: Int = 1,
        carryCapacity: Int = 0, budget: Int? = nil, minimumSize: Int = HashedLZ4Source.minimumSize, inputCapacity: Int? = nil
    ) {
        guard decoders >= 2, file.count >= max(minimumSize, LZ4FrameDescriptor.maximumSize) else { return nil }
        var header = InlineArray<19, UInt8>(repeating: 0)
        do throws(Failure) {
            var bytes = header.mutableSpan
            // Unsafe: the array's bytes, written by the stage's read, within the closure; the file has as many (checked).
            try bytes.withUnsafeMutableBytes { bytes throws(Failure) in try unsafe stage.read(at: file.lowerBound, into: bytes) }
        } catch {
            return nil
        }
        let bytes = header.span.bytes
        guard UInt32(littleEndian: bytes.load(fromByteOffset: 0, as: UInt32.self)) == LZ4FrameDescriptor.magic,
              let frame = try? LZ4FrameDescriptor(parsing: bytes), frame.contentChecksum
        else { return nil }
        // The room before each block: the history's, which the consumer may write over once the block is its.
        let sizing = BlockBufferPool.sizing(
            blockCapacity: blockSize, carryCapacity: max(carryCapacity, LZ4FrameStream.historySize), decoders: 1, extraBuffers: extraBuffers,
            heldBuffers: heldBuffers, consumerBuffers: consumerBuffers, budget: budget
        )
        self.init(stage: stage, file: file, inputCapacity: inputCapacity ?? LZ4FrameStream.inputCapacity(blockMaximum: frame.blockMaximum), sizing: sizing, blockSize: blockSize)
    }

    private init(stage: Stage, file: Range<Int>, inputCapacity: Int, sizing: BlockPoolSizing, blockSize: Int) {
        self.stage = stage
        self.file = file
        self.inputCapacity = min(file.count, inputCapacity)
        pool = BlockBufferPool(sizing: sizing, blockCapacity: blockSize)
        decoded = AsyncQueue(capacity: sizing.bufferCount, waiters: 1)
        queue = AsyncQueue(capacity: sizing.bufferCount, waiters: 1)
    }

    package nonisolated(nonsending) func run() async {
        await reserveTaskStack()
        await runTasks()
    }

    /// ``run()``'s body, in a frame made after the room for it was reserved.
    @inline(never)
    private nonisolated(nonsending) func runTasks() async {
        // The block being filled (or none: its buffer is -1).
        var piece = Piece()
        // The two input buffers, one after the other.
        let input = RawStorage(byteCount: 2 * inputCapacity)
        let failure: Failure? = await withDiscardingTaskGroup { group in
            group.addTask {
                await reserveTaskStack()
                await self.read(into: input)
            }
            group.addTask {
                await reserveTaskStack()
                await self.hash()
            }
            var failure: Failure?
            do throws(Failure) {
                try await decode(input, &piece)
            } catch {
                failure = error
            }
            // No more input: the reader ends, if it hasn't.
            read.fail()
            // Checksums noted for a block that isn't to be handed out: a frame that ended with the block before it, or
            // before the failure. (Refused if it's stopped.)
            if piece.count > 0 { _ = await decoded.push(piece) }
            // The hasher takes what's queued, then ends.
            decoded.close()
            return failure
        }
        // That block's buffer (the hasher is done with it), and those of blocks queued after the hasher ended (its own failure, or
        // a stop).
        if piece.buffer >= 0 { pool.release(piece.buffer) }
        decoded.drain { if $0.size >= 0 { pool.release($0.buffer) } }
        if let failure {
            // (The first failure stays: a checksum that failed before what the decoder met.)
            stop(failure)
        } else {
            queue.close()
        }
    }

    // MARK: Reading

    /// The reader: the file into the two buffers in turn.
    private nonisolated(nonsending) func read(into input: RawStorage) async {
        // Every way out: a decoder waiting for more gets the end (the file's, or a failure it already has).
        defer { read.close() }
        let stage = stage
        var offset = file.lowerBound
        var buffer = 0
        while offset < file.upperBound {
            let started = MonotonicClock.now
            let count = min(inputCapacity, file.upperBound - offset)
            var next = Input(buffer: buffer, count: count)
            do throws(Failure) {
                // Unsafe: an input buffer's bytes, written by the stage's read. Safe: `count` of its `inputCapacity`, and the
                // decoder is done with them: it took the other buffer's before the last `send` returned.
                try unsafe stage.read(at: offset, into: UnsafeMutableRawBufferPointer(start: input.pointer(buffer * inputCapacity), count: count))
            } catch {
                next.failure = error
            }
            counters.read.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
            guard await read.send(next), next.failure == nil else { return }
            offset += count
            buffer ^= 1
        }
    }

    // MARK: Decoding

    /// Decodes the stream to its end, queueing each block for the hasher; `piece` is the block being filled, its
    /// buffer the caller's to release when this returns.
    private nonisolated(nonsending) func decode(_ input: RawStorage, _ piece: inout Piece) async throws(Failure) {
        let pool = pool
        var decoder = LZ4FrameStream()
        let capacity = pool.blockCapacity
        let historySize = LZ4FrameStream.historySize
        // The last 64 KiB before the buffer being filled (at its end; before the stream's start, bytes that no match reaches).
        let history = RawStorage(byteCount: historySize)
        var consumed = 0
        var inputStart = 0, inputEnd = 0
        var filled = 0
        while true {
            if Task.isCancelled || stopped.load(ordering: .relaxed) { throw Failure(.cancelled) }
            if piece.buffer < 0 {
                guard let taken = await pool.acquire() else { throw Failure(.cancelled) }
                piece.buffer = taken.detach()
                filled = 0
                if piece.index > 0 {
                    pool.withMutableBytes(piece.buffer, at: -historySize, count: historySize) { $0.copyBytes(from: history.bytes(0..<historySize), toByteOffset: 0) }
                }
            }
            let started = MonotonicClock.now
            let step: LZ4FrameStream.Step
            do throws(BytesError) {
                // The room before the block, what's filled of it, and what's left.
                step = try pool.withMutableBytes(piece.buffer, at: -historySize, count: historySize + capacity) { buffer throws(BytesError) in
                    try decoder.decode(input.bytes(inputStart..<inputEnd), into: &buffer, historyCount: historySize + filled)
                }
            } catch {
                throw Failure(.decoding(error, block: piece.index, kind: .stream))
            }
            counters.busy.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
            inputStart += step.consumed
            filled += step.produced
            guard await note(step, filled: filled, in: &piece) else { throw Failure(.cancelled) }
            if filled == capacity {
                // Unsafe: writes the history's storage, this task's alone.
                unsafe history.withMutableBytes(0..<historySize) { kept in
                    // The block's last 64 KiB; a smaller block's bytes after what's kept of the ones before it, which the
                    // room before the block holds.
                    kept.copyBytes(from: pool.bytes(piece.buffer, at: capacity - historySize, count: historySize), toByteOffset: 0)
                }
                try await finish(&piece, size: filled)
            }
            if step.endedFrame || step.status == .needsOutput { continue }
            // All the input is decoded: more of the file, or its end, which is the stream's only between frames.
            guard let next = await read.receive() else {
                guard step.status == .finished else { throw Failure(.decoding(.insufficientData, block: piece.index, kind: .stream)) }
                if filled > 0, piece.buffer >= 0 { try await finish(&piece, size: filled) }
                return
            }
            if let failure = next.failure { throw failure }
            inputStart = next.buffer * inputCapacity
            inputEnd = inputStart + next.count
            consumed += next.count
            consumedInput.store(consumed, ordering: .relaxed)
        }
    }

    /// Adds what a call decoded to `piece`: its frame's stretch longer, or another.
    ///
    /// - Returns: `false` if the source was stopped.
    private nonisolated(nonsending) func note(_ step: LZ4FrameStream.Step, filled: Int, in piece: inout Piece) async -> Bool {
        // Nothing decoded, nothing ended; or a frame without a checksum that ended: its bytes need no note of it.
        guard step.produced > 0 || step.checksum != nil else { return true }
        // (A call's bytes are one frame's: the last stretch's, unless that one's frame has ended.)
        if piece.count == 0 || piece.stretches[piece.count - 1].endsFrame || piece.stretches[piece.count - 1].isHashed != step.isHashed {
            if piece.count == piece.stretches.count {
                guard await decoded.push(piece) else { return false }
                piece.start = piece.stretches[piece.count - 1].end
                piece.count = 0
            }
            piece.stretches[piece.count] = Stretch(isHashed: step.isHashed)
            piece.count += 1
        }
        piece.stretches[piece.count - 1].end = filled
        if let checksum = step.checksum {
            piece.stretches[piece.count - 1].endsFrame = true
            piece.stretches[piece.count - 1].checksum = checksum
        }
        return true
    }

    /// Queues a block's last piece, its buffer's reference with it, and starts the next block's.
    private nonisolated(nonsending) func finish(_ piece: inout Piece, size: Int) async throws(Failure) {
        piece.size = size
        // Refused once it's stopped: the buffer is still this task's.
        guard await decoded.push(piece) else { throw Failure(.cancelled) }
        piece = Piece(index: piece.index + 1, rawOffset: piece.rawOffset + size)
    }

    // MARK: Hashing

    /// The hasher: every piece's bytes into their frames' checksums, and each block on to the consumer.
    private nonisolated(nonsending) func hash() async {
        let pool = pool
        var hash = XXHash32()
        while let piece = await decoded.pop() {
            var start = piece.start
            for index in 0..<piece.count {
                let stretch = piece.stretches[index]
                if stretch.isHashed {
                    hash.update(pool.bytes(piece.buffer, at: start, count: stretch.end - start))
                    if stretch.endsFrame {
                        guard hash.digest == stretch.checksum else {
                            if piece.size >= 0 { pool.release(piece.buffer) }
                            stop(Failure(.decoding(.checksumMismatch, block: piece.index, kind: .stream)))
                            return
                        }
                        hash = XXHash32()
                    }
                }
                start = stretch.end
            }
            if piece.size >= 0 {
                // Never waits: it has room for every buffer of the pool.
                guard await queue.push(piece) else {
                    pool.release(piece.buffer)
                    return
                }
            }
        }
    }

    // MARK: Consuming

    package nonisolated(nonsending) func nextBlock() async throws(Failure) -> DecodedBlock? {
        let started = MonotonicClock.now
        let block = await queue.pop()
        counters.wait.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
        if let block {
            return DecodedBlock(index: block.index, buffer: BlockBufferPool.Buffer(adopting: block.buffer, in: pool), rawOffset: block.rawOffset, rawSize: block.size)
        }
        if let failure = failure.failure { throw failure }
        if stopped.load(ordering: .relaxed) { throw Failure(.cancelled) }
        return nil
    }

    package func stop(_ failure: Failure?) {
        self.failure.record(failure ?? Failure(.cancelled))
        stopped.store(true, ordering: .relaxed)
        pool.close()
        decoded.close()
        queue.close()
    }

    package func releaseUnconsumed() {
        queue.drain { pool.release($0.buffer) }
    }
}
