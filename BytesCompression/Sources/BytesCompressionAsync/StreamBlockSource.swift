public import Bytes
public import BytesAsync
public import BytesCompression
public import Synchronization

/// One compressed stream (a `.tar.gz`, a `.cpgz`, a `.bz2`, a `.xz`) decoded in order into a pool's buffers, as an
/// ``OrderedBlockSource``: the blocks a walker (NativeAEA's cpio and tar walkers) reads and writers retain, like
/// ``ParallelBlockDecoder``'s. For the streams that aren't split among decoders (``ParallelStreamSource`` splits a large DEFLATE stream
/// whose input can be read anywhere, and makes one of these for any other):
/// one task reads the stage's input, decodes it with a ``ChunkedDecompressor`` (which keeps a DEFLATE window in its own
/// buffers, apart from the pool's carry region), and copies the output into pool buffers, each filled to
/// ``BlockBufferPool/blockCapacity`` (the last may be shorter): every block but the last is full, as the walkers'
/// sinks expect.
///
/// The copy costs a memory pass per decoded byte (tens of GB/s against a decoder's one or two): measured in
/// BytesCompression/RESULTS.md before anything decodes in place.
///
/// ``consumedInput`` counts the compressed bytes read, for a progress fraction of a stream whose decoded size isn't
/// known.
public final class StreamBlockSource<Stage: BlockReadingStage>: OrderedBlockSource, @unchecked Sendable {
    // Unchecked: `stage`, `format`, and `file` are constants; the rest is the pool, the queue, and atomics and a mutex,
    // each `Sendable`.
    public typealias Failure = Stage.Failure

    public let pool: BlockBufferPool
    public var pools: [BlockBufferPool] { [pool] }
    public let counters = BlockDecodingCounters()
    /// Compressed bytes read so far.
    public let consumedInput = Atomic<Int>(0)

    @usableFromInline let stage: Stage
    @usableFromInline let format: DecompressionFormat
    @usableFromInline let file: Range<Int>
    /// Decoded blocks waiting for the consumer, in order.
    @usableFromInline let queue: AsyncQueue<Slot>
    /// The failure (or stop) that ended the stream early: what the consumer's next ``nextBlock()`` throws.
    @usableFromInline let failure = FirstFailure<Failure>()
    @usableFromInline let stopped = Atomic<Bool>(false)

    /// A published block.
    @usableFromInline
    struct Slot: Sendable {
        @usableFromInline var index: Int
        @usableFromInline var buffer: Int
        @usableFromInline var rawOffset: Int
        @usableFromInline var rawSize: Int

        @inlinable
        init(index: Int, buffer: Int, rawOffset: Int, rawSize: Int) {
            self.index = index
            self.buffer = buffer
            self.rawOffset = rawOffset
            self.rawSize = rawSize
        }
    }

    /// - Parameters:
    ///   - stage: Reads the compressed stream (``BlockReadingStage/read(at:into:)``) from its input.
    ///   - format: The stream's format (`DecompressionFormat(detecting:)`'s, or a container's).
    ///   - file: The compressed stream's bytes in the stage's input.
    ///   - blockSize: The decoded bytes per block (the walkers' segment size).
    ///   - extraBuffers: How far decoding may run ahead of the consumer.
    ///   - heldBuffers: What the consumer's side holds beyond decoding (writers' references).
    ///   - consumerBuffers: What the consumer holds while it waits for its next block.
    ///   - carryCapacity: The room before each block for what the consumer carries into it.
    @inlinable
    public init(
        stage: Stage, format: DecompressionFormat, file: Range<Int>, blockSize: Int, extraBuffers: Int, heldBuffers: Int = 0,
        consumerBuffers: Int = 1, carryCapacity: Int = 0, budget: Int? = nil
    ) {
        self.stage = stage
        self.format = format
        self.file = file
        let sizing = BlockBufferPool.sizing(
            blockCapacity: blockSize, carryCapacity: carryCapacity, decoders: 1, extraBuffers: extraBuffers, heldBuffers: heldBuffers,
            consumerBuffers: consumerBuffers, budget: budget
        )
        pool = BlockBufferPool(sizing: sizing, blockCapacity: blockSize)
        queue = AsyncQueue(capacity: max(1, sizing.bufferCount))
    }

    /// Reads and decodes the stream, publishing full blocks in order, until it ends, fails, or is stopped.
    @inlinable
    public nonisolated(nonsending) func run() async {
        do throws(Failure) {
            try await produce()
        } catch {
            stop(error)
            return
        }
        // The end: the consumer drains what's queued, then gets `nil`.
        queue.close()
    }

    @inlinable
    nonisolated(nonsending) func produce() async throws(Failure) {
        var chunks = ChunkedDecompressor()
        chunks.stageInput()
        try rethrowing(as: { Failure(.decoding($0, block: 0, kind: .stream)) }) { () throws(BytesError) in
            try chunks.start(format, decodedSize: nil)
        }
        let capacity = pool.blockCapacity
        var offset = file.lowerBound
        var index = 0, rawOffset = 0
        var buffer = -1, filled = 0
        var target = 0
        defer { if buffer >= 0 { pool.release(buffer) } }
        while true {
            if Task.isCancelled || stopped.load(ordering: .relaxed) { throw Failure(.cancelled) }
            let started = MonotonicClock.now
            let step: ChunkedDecompressor.Step
            do throws(BytesError) {
                // Unsafe: the step holds a pointer into the decompressor's buffer `target`. Safe: read below, before the
                // next call into that buffer.
                unsafe step = try chunks.nextChunk(into: target)
            } catch {
                throw Failure(.decoding(error, block: index, kind: .stream))
            }
            counters.busy.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
            // Unsafe: the step's pointer, read in the `.chunk` case before the next call into buffer `target`.
            switch unsafe step {
            case .needsInput:
                let readStarted = MonotonicClock.now
                var readFailure: Failure?
                let end = file.upperBound
                let stage = stage
                do throws(BytesError) {
                    // Appending nothing (the end of the file) ends the input.
                    let added = try chunks.fillInput { room in
                        let count = min(room.byteCount, end - offset)
                        guard count > 0 else { return 0 }
                        do throws(Failure) {
                            // Unsafe: the room's bytes, written by the stage's read. Safe: `count` bytes within `room`,
                            // valid inside the closure, which the read returns within.
                            try room.withUnsafeMutableBytes { bytes throws(Failure) in
                                try unsafe stage.read(at: offset, into: UnsafeMutableRawBufferPointer(rebasing: bytes[0..<count]))
                            }
                        } catch {
                            readFailure = error
                            return 0
                        }
                        return count
                    }
                    offset += added
                } catch {
                    throw Failure(.decoding(error, block: index, kind: .stream))
                }
                if let readFailure { throw readFailure }
                consumedInput.store(offset - file.lowerBound, ordering: .relaxed)
                counters.read.add(MonotonicClock.nanoseconds(since: readStarted), ordering: .relaxed)
            case let .chunk(bytes, finished):
                var copied = 0
                while copied < bytes.count {
                    if buffer < 0 {
                        guard let taken = await pool.acquire() else { throw Failure(.cancelled) }
                        buffer = taken.detach()
                        filled = 0
                    }
                    let count = min(bytes.count - copied, capacity - filled)
                    // Unsafe: a span over `count` bytes of the chunk, from `copied`. Safe: within the chunk, which is
                    // valid until the next call into buffer `target`, after this loop.
                    let source = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: bytes[copied..<(copied + count)]))
                    pool.withMutableBytes(buffer, at: filled, count: count) { $0.copyBytes(from: source, toByteOffset: 0) }
                    copied += count
                    filled += count
                    if filled == capacity {
                        try await publish(index: index, buffer: buffer, rawOffset: rawOffset, rawSize: filled)
                        buffer = -1
                        index += 1
                        rawOffset += filled
                        filled = 0
                    }
                }
                if finished {
                    // Bytes after a stream whose tool calls them damage (``DecompressionFormat/rejectsTrailingBytes``):
                    // left staged, or not yet read.
                    if format.rejectsTrailingBytes, unsafe chunks.pendingInput.count > 0 || offset < file.upperBound {
                        throw Failure(.decoding(.invalidValue, block: index, kind: .stream))
                    }
                    if buffer >= 0, filled > 0 {
                        try await publish(index: index, buffer: buffer, rawOffset: rawOffset, rawSize: filled)
                        buffer = -1
                    }
                    return
                }
                target ^= 1
            }
        }
    }

    /// Hands a block to the consumer (its buffer's reference with it).
    @inlinable
    nonisolated(nonsending) func publish(index: Int, buffer: Int, rawOffset: Int, rawSize: Int) async throws(Failure) {
        guard await queue.push(Slot(index: index, buffer: buffer, rawOffset: rawOffset, rawSize: rawSize)) else {
            // Stopped: the queue no longer takes blocks.
            pool.release(buffer)
            throw Failure(.cancelled)
        }
    }

    @inlinable
    public nonisolated(nonsending) func nextBlock() async throws(Failure) -> DecodedBlock? {
        let started = MonotonicClock.now
        let slot = await queue.pop()
        counters.wait.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
        if let slot {
            return DecodedBlock(index: slot.index, buffer: BlockBufferPool.Buffer(adopting: slot.buffer, in: pool), rawOffset: slot.rawOffset, rawSize: slot.rawSize)
        }
        if let failure = failure.failure { throw failure }
        if stopped.load(ordering: .relaxed) { throw Failure(.cancelled) }
        return nil
    }

    @inlinable
    public func stop(_ failure: Failure?) {
        self.failure.record(failure ?? Failure(.cancelled))
        stopped.store(true, ordering: .relaxed)
        pool.close()
        queue.close()
    }

    @inlinable
    public func releaseUnconsumed() {
        queue.drain { pool.release($0.buffer) }
    }
}
