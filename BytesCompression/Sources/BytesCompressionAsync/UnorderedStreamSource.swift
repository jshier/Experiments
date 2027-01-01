import Bytes
import BytesAsync
public import BytesCompression
import Synchronization

// A compressed file's independent units (`.xz` blocks, lzip members) decoded by several tasks at once, and handed out as they come: for a consumer that can put each
// piece where it belongs, such as a file written at any offset.
//
// `ParallelStreamSource` hands out the stream in order, so what's decoded early waits, and that is most of it where units are large: each needs a slot of its whole size. Here
// nothing waits. A decoder streams its unit through the decoder's own window (the dictionary and some room) into buffers of a piece each, and has given most of them back
// before it's done. With `xz -9`'s blocks of 192 MiB and dictionaries of 64, a decoder takes about 90 MiB, not 192.
//
// - Workers are `forEachClaimed`'s: each claims the next unit. Buffers are an `AsyncBufferPool`'s, any worker's: pieces are taken in whatever order they're done, so none that
//   holds a buffer waits for another that needs one (what `AsyncSegmentBufferPool` is for). One for each decoder, and a few for the pieces that wait for the consumer.
// - Full pieces go through one `AsyncQueue` with room for every buffer: a push never waits.
// - A unit that fails stops the units after it; those before it go on, as one of them may fail too: the failure reported is the first in the file, whatever finished first, as
//   where it's decoded in order. (Units are claimed in order, so every one before a failed one is being decoded, or done.)

/// A stream's decoded pieces, in no order, each with its place: what ``UnorderedStreamSource/nextPiece()`` gives.
///
/// Its bytes are in a buffer that's the consumer's until ``UnorderedStreamSource/release(_:)``.
public struct StreamPiece: Sendable {
    /// Where it goes in the decoded stream.
    public let offset: Int
    public let count: Int
    let buffer: Int
}

/// A unit to decode: where its bytes are in the stage's input, and where what it decodes to goes.
struct StreamUnit: Sendable {
    enum Location: Sendable {
        case block(XZBlockLocation)
        case member(LzipMemberLocation)
    }

    var offset: Int
    var storedSize: Int
    var rawOffset: Int
    var rawSize: Int
    var location: Location
    /// The room its decoder's window has beyond its own dictionary (``UnorderedStreamSource/windowRoom(dictionary:)``).
    var windowRoom = 0
}

/// A format's streaming decoder, as the workers use it: one unit after another.
protocol StreamUnitDecoder: ~Copyable, Sendable {
    /// The most unconsumed input a call may need before it can make progress.
    static var maximumUnitByteCount: Int { get }
    /// The most room its window keeps beyond the dictionary.
    var windowRoomLimit: Int { get set }
    /// The window it has made.
    var windowCapacity: Int { get }
    /// Prepares for `unit`'s bytes, and nothing after them.
    mutating func start(_ unit: StreamUnit)
    mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress
}

extension XZDecoder: StreamUnitDecoder {
    mutating func start(_ unit: StreamUnit) {
        guard case let .block(block) = unit.location else { preconditionFailure("an lzip member for the xz decoder") }
        windowRoomLimit = unit.windowRoom
        reset(block: block)
    }
}

extension LzipDecoder: StreamUnitDecoder {
    /// (It decodes a member that follows, too, if the unit's bytes have one: more than the unit decodes to, which its worker notices.)
    mutating func start(_ unit: StreamUnit) {
        guard case let .member(member) = unit.location else { preconditionFailure("an xz block for the lzip decoder") }
        windowRoomLimit = unit.windowRoom
        reset(member: member)
    }
}

/// An `.xz` file's blocks or an lzip file's members decoded by several tasks at once and handed out in no order, in pieces of 8 MiB at most, each with its place in
/// the decoded stream (``StreamPiece/offset``): the decoders need their dictionaries, not their units' whole size (``ParallelStreamSource``'s do, as it hands out the same
/// streams in order).
///
/// ```swift
/// guard let source = UnorderedStreamSource.make(stage: stage, format: .xz(sizeHint: nil), file: 0..<size, decoders: 24, budget: 2 << 30) else { … }   // In order.
/// let failure: Failure? = await source.withDecoding {
///     do throws(Failure) {
///         while let piece = try await source.nextPiece() {
///             write(source.bytes(of: piece), at: piece.offset)
///             source.release(piece)
///         }
///         return nil
///     } catch { return error }
/// }
/// ```
///
/// Every check that decoding in order makes is made: of an `.xz` file's streams when the source is made, of each block as it's decoded. (Of a damaged unit both say that it's
/// damaged, now and then by another ``BytesError``.) But **a piece is handed out before its
/// unit's checksum is known**: keep nothing of it until ``nextPiece()`` has returned `nil`. Pieces never overlap, and together are ``size`` bytes.
public final class UnorderedStreamSource<Stage: BlockReadingStage>: Sendable {
    public typealias Failure = Stage.Failure

    /// The most bytes a piece holds. Pieces end at its multiples in the decoded stream, and at units' ends.
    ///
    /// 8 MiB, for a consumer that writes a file: what macOS gathers of a file's writes before it starts them on their way to the disk. Whole ones go at once, as a file written
    /// from its start does. Smaller ones, from more than 8 places in turn, are all left until the file is closed, which then takes as long as writing it in order: 0.4 s for 2 GB.
    public static var pieceSize: Int { 8 << 20 }

    /// Buffers beside one for each decoder: for the pieces that wait for the consumer. (The last one given back is the next one taken: memory that isn't needed isn't touched.)
    static func spareBuffers(decoders: Int) -> Int { max(2, decoders / 8) }

    /// The room a decoder's window has beyond its dictionary: each time it's used up, the dictionary moves to the front. A quarter of the dictionary, so that no more than 4 bytes
    /// move for each decoded: with dictionaries of 64 MiB, the decoders' own 4 MiB would be 16.
    static func windowRoom(dictionary: Int) -> Int { max(4 << 20, dictionary / 4) }

    /// The most units: each one's header is read before decoding starts. (A file of more has small ones, which decode in order as fast.)
    static var maximumUnits: Int { 1 << 12 }

    /// Sizes that tests make small.
    package struct Sizes: Sendable {
        package var piece = UnorderedStreamSource.pieceSize
        /// A decoder's read buffer: with room for an LZMA2 chunk that a read cut (64 KiB), and as much more as makes reads few.
        package var read = 256 << 10

        package init() {}
    }

    let stage: Stage
    let sizes: Sizes
    let units: [StreamUnit]
    private let isLzip: Bool
    /// What the stream decodes to, by its index (lzip: by its members' trailers).
    public let size: Int
    /// Decoder tasks at most.
    package let decoderCount: Int
    public let counters = BlockDecodingCounters()

    /// ``ParallelStreamSource/make(stage:format:file:blockSize:decoders:chosenFor:expectedSize:extraBuffers:heldBuffers:consumerBuffers:carryCapacity:budget:)``'s `blockSize`.
    private let blockSize: Int
    /// The window counted for each decoder, and the largest that one has made (tests: that it's no larger).
    package let windowSize: Int
    package var largestWindowMade: Int { largestWindow.load(ordering: .relaxed) }
    private let largestWindow = Atomic<Int>(0)
    /// The pieces' buffers; then, as its extra bytes, each worker's read buffer.
    private let buffers: AsyncBufferPool
    private let workers = Atomic<Int>(0)
    private let pieces: AsyncQueue<StreamPiece>
    /// Buffers taken and not yet released: 0 once ``withDecoding(_:)`` has returned.
    private let inUse = Atomic<Int>(0)
    /// The most at once.
    private let peak = Atomic<Int>(0)
    private let taken = Atomic<Int>(0)
    /// The first unit that failed, or -1 once the source is stopped: no unit after it goes on.
    private let end = Atomic<Int>(.max)
    private let failure = Mutex<(unit: Int, failure: Failure)?>(nil)

    /// Tests' hook: called before a unit's piece is decoded, with the unit and the piece's place.
    package let beforePiece: (@Sendable (_ unit: Int, _ offset: Int) async -> Void)?

    /// A source for the compressed stream `file` of the stage's input, or `nil` where it has none of what this takes: an `.xz` file whose index checks out, or an lzip file whose
    /// members are found from its end, of at least two units, and room for two decoders in `budget`; or where a file is written faster in order. Decode it in order then
    /// (``ParallelStreamSource/make(stage:format:file:blockSize:decoders:chosenFor:expectedSize:extraBuffers:heldBuffers:consumerBuffers:carryCapacity:budget:)``): whatever is
    /// wrong with it is reported there.
    ///
    /// - Parameters:
    ///   - stage: Reads the compressed stream.
    ///   - file: The compressed stream's bytes in the stage's input.
    ///   - decoders: Decoder tasks at most.
    ///   - budget: Bytes for the decoders' windows and buffers together: fewer decoders run where it isn't enough for all.
    ///   - blockSize: The decoded bytes per block that failures count by, as the source in order fills them (``BlockDecodingError/decoding(_:block:kind:)``).
    ///   - evenIfSlower: Whether to make one also where a file is written faster in order: where units don't start pieces (``pieceSize``), and `budget` has room for a whole unit
    ///     for each decoder.
    public static func make(stage: Stage, format: DecompressionFormat, file: Range<Int>, decoders: Int, budget: Int, blockSize: Int = 1 << 20, evenIfSlower: Bool = false) -> UnorderedStreamSource? {
        make(stage: stage, format: format, file: file, decoders: decoders, budget: budget, blockSize: blockSize, evenIfSlower: evenIfSlower, sizes: Sizes())
    }

    // (Not an initializer that fails: that would make the object first, for every stream that isn't one of these.)
    package static func make(
        stage: Stage, format: DecompressionFormat, file: Range<Int>, decoders: Int, budget: Int, blockSize: Int = 1 << 20, evenIfSlower: Bool, sizes: Sizes,
        beforePiece: (@Sendable (_ unit: Int, _ offset: Int) async -> Void)? = nil
    ) -> UnorderedStreamSource? {
        guard decoders >= 2, let (located, isLzip) = units(of: stage, format: format, file: file), located.count >= 2,
              evenIfSlower || !isSlower(located, pieceSize: sizes.piece, decoders: min(decoders, located.count), budget: budget)
        else { return nil }
        var units = located
        guard let window = setWindows(of: &units, stage: stage) else { return nil }
        var count = min(decoders, units.count)
        while count >= 2, count * (window + sizes.read) + (count + spareBuffers(decoders: count)) * sizes.piece > budget { count -= 1 }
        guard count >= 2 else { return nil }
        return UnorderedStreamSource(stage: stage, units: units, isLzip: isLzip, decoders: count, windowSize: window, blockSize: blockSize, sizes: sizes, beforePiece: beforePiece)
    }

    private init(
        stage: Stage, units: [StreamUnit], isLzip: Bool, decoders: Int, windowSize: Int, blockSize: Int, sizes: Sizes, beforePiece: (@Sendable (_ unit: Int, _ offset: Int) async -> Void)?
    ) {
        precondition(sizes.piece > 0 && blockSize > 0 && sizes.read > (isLzip ? LzipDecoder.maximumUnitByteCount : XZDecoder.maximumUnitByteCount))
        self.stage = stage
        self.sizes = sizes
        self.units = units
        self.isLzip = isLzip
        self.windowSize = windowSize
        self.blockSize = blockSize
        self.beforePiece = beforePiece
        size = units.last.map { $0.rawOffset + $0.rawSize } ?? 0
        decoderCount = decoders
        buffers = AsyncBufferPool(count: decoders + Self.spareBuffers(decoders: decoders), stride: sizes.piece, waiters: decoders, extraByteCount: decoders * sizes.read)
        pieces = AsyncQueue(capacity: buffers.count, waiters: 1)
    }

    // MARK: Consuming

    /// Runs the decoders as child tasks while `consume` takes pieces on this task, then stops them, waits for every one, and releases what wasn't taken. Cancelling the task
    /// ends the decoding, and ``nextPiece()`` throws the cancellation failure (``BlockDecodingError/cancelled``).
    public nonisolated(nonsending) func withDecoding<R>(_ consume: () async -> R) async -> R {
        let result = await withBackgroundWork({ await self.run() }, stoppingWith: {}) { () async -> R in
            let result = await consume()
            stop()
            return result
        }
        pieces.drain { release($0) }
        return result
    }

    /// The next piece that's decoded, whichever it is; `nil` once every one was given, and every check of theirs passed. One task takes them.
    ///
    /// - Throws: The first failing unit's failure (by its place in the file), once every unit before it has ended; the cancellation failure, after a cancellation or ``stop()``.
    public nonisolated(nonsending) func nextPiece() async throws(Failure) -> StreamPiece? {
        let waited = MonotonicClock.now
        defer { counters.wait.add(MonotonicClock.nanoseconds(since: waited), ordering: .relaxed) }
        while let piece = await pieces.pop() {
            if end.load(ordering: .relaxed) == .max {
                taken.add(piece.count, ordering: .relaxed)
                return piece
            }
            // It fails: nobody needs this.
            release(piece)
        }
        if let (_, failure) = failure.withLock({ $0 }) { throw failure }
        // Stopped: what was given isn't all of it.
        if end.load(ordering: .relaxed) < 0 { throw Failure(.cancelled) }
        return nil
    }

    /// `piece`'s bytes, until ``release(_:)``.
    @_lifetime(borrow self)
    public func bytes(of piece: StreamPiece) -> RawSpan {
        let buffers = buffers
        // Unsafe: the span's lifetime moved from the local copy to the source. Safe: the source owns the pool, a struct over shared storage.
        return unsafe _overrideLifetime(buffers.bytes(piece.buffer, count: piece.count), borrowing: self)
    }

    /// Gives `piece`'s buffer back: each piece's once.
    public func release(_ piece: StreamPiece) { release(piece.buffer) }

    private func release(_ buffer: Int) {
        inUse.subtract(1, ordering: .relaxed)
        buffers.release(buffer)
    }

    /// Ends the decoding: no piece is needed any more. Safe to call more than once, and from any task.
    public func stop() {
        end.store(-1, ordering: .relaxed)
        buffers.close()
        pieces.close()
    }

    /// Bytes of the pieces given so far.
    public var bytesTaken: Int { taken.load(ordering: .relaxed) }
    /// Buffers taken and not released, and the most there were at once.
    public var buffersInUse: Int { inUse.load(ordering: .relaxed) }
    public var peakBuffersInUse: Int { peak.load(ordering: .relaxed) }

    // MARK: Decoding

    private nonisolated(nonsending) func run() async {
        await reserveTaskStack()
        // One function for each format: its workers' decoder is a type of its own.
        if isLzip {
            await decodeUnits { LzipDecoder(minimumWindowSize: $0) }
        } else {
            await decodeUnits { XZDecoder(minimumWindowSize: $0) }
        }
        pieces.close()
    }

    private nonisolated(nonsending) func decodeUnits<Decoder: StreamUnitDecoder & ~Copyable>(_ makeDecoder: @escaping @Sendable (_ windowSize: Int) -> Decoder) async {
        await forEachClaimed(units.count, workers: decoderCount, state: {
            let index = self.workers.add(1, ordering: .relaxed).oldValue, readSize = self.sizes.read
            precondition(index < self.decoderCount, "UnorderedStreamSource: decoded twice")
            // Unsafe: a part of the buffers' extra bytes. Safe: this worker's own, as `readSize` bytes are there for each of `decoderCount` workers, and no more of them start;
            // the source outlives them.
            return unsafe Worker(decoder: makeDecoder(self.windowSize), input: UnsafeMutableRawBufferPointer(rebasing: self.buffers.extraBytes[(index * readSize)..<((index + 1) * readSize)]))
        }, onCancel: {
            self.failure.withLock { $0 = (-1, Failure(.cancelled)) }
            self.stop()
        }) { index, worker in
            await self.decode(index, with: &worker)
        }
    }

    /// A worker's decoder, and what it has read of its unit and not decoded.
    @safe
    struct Worker<Decoder: StreamUnitDecoder & ~Copyable>: ~Copyable {
        var decoder: Decoder
        let input: UnsafeMutableRawBufferPointer
        /// What `input` holds.
        var held = 0..<0
        /// The unit's bytes not yet read, in the stage's input.
        var unread = 0..<0

        init(decoder: consuming Decoder, input: UnsafeMutableRawBufferPointer) {
            self.decoder = decoder
            unsafe self.input = input
        }
    }

    /// Decodes a unit, a piece at a time.
    private nonisolated(nonsending) func decode<Decoder: StreamUnitDecoder & ~Copyable>(_ index: Int, with worker: inout Worker<Decoder>) async {
        let unit = units[index]
        defer { largestWindow.max(worker.decoder.windowCapacity, ordering: .relaxed) }
        worker.decoder.start(unit)
        worker.held = 0..<0
        worker.unread = unit.offset..<(unit.offset + unit.storedSize)
        var offset = unit.rawOffset
        let unitEnd = offset + unit.rawSize
        do throws(Failure) {
            while offset < unitEnd {
                if let beforePiece { await beforePiece(index, offset) }
                guard index < end.load(ordering: .relaxed), let buffer = await buffers.acquire() else { return }
                let used = inUse.add(1, ordering: .relaxed).newValue
                if used > peak.load(ordering: .relaxed) { peak.max(used, ordering: .relaxed) }
                let count = min(sizes.piece - offset % sizes.piece, unitEnd - offset)
                do throws(Failure) {
                    try fill(buffer, count: count, unit, from: &worker)
                } catch {
                    release(buffer)
                    throw error
                }
                let piece = StreamPiece(offset: offset, count: count, buffer: buffer)
                // Stopped since.
                guard await pieces.push(piece) else { return release(piece) }
                offset += count
            }
            try finish(unit, from: &worker)
        } catch {
            failure.withLock { first in
                guard index < first?.unit ?? .max else { return }
                first = (index, error)
                end.min(index, ordering: .relaxed)
            }
        }
    }

    /// The unit's next `count` bytes into `buffer`.
    private func fill<Decoder: StreamUnitDecoder & ~Copyable>(_ buffer: Int, count: Int, _ unit: StreamUnit, from worker: inout Worker<Decoder>) throws(Failure) {
        // Unsafe: the buffer's bytes, to write. Safe: this task's own until the piece is handed on.
        try unsafe buffers.withMutableBytes(buffer, count: count) { bytes throws(Failure) in
            try bytes.withOutputRawSpan { output throws(Failure) in
                while output.freeCapacity > 0 {
                    // Ended short of what its index says.
                    if try step(&worker, into: &output, unit).status == .finished, output.freeCapacity > 0 { throw failed(.mismatch, unit) }
                }
            }
        }
    }

    /// The unit's end, with every byte of it decoded: its checksum, and its sizes.
    private func finish<Decoder: StreamUnitDecoder & ~Copyable>(_ unit: StreamUnit, from worker: inout Worker<Decoder>) throws(Failure) {
        while true {
            var none = OutputRawSpan()
            switch try step(&worker, into: &none, unit).status {
            case .finished:
                guard worker.held.isEmpty, worker.unread.isEmpty else { throw failed(.mismatch, unit) }
                return
            case .needsInput: continue
            // It decodes to more than its index says.
            case .needsOutput: throw failed(.mismatch, unit)
            }
        }
    }

    /// One call of the decoder, and a read if that needs more input.
    private func step<Decoder: StreamUnitDecoder & ~Copyable>(
        _ worker: inout Worker<Decoder>, into output: inout OutputRawSpan, _ unit: StreamUnit
    ) throws(Failure) -> TransformProgress {
        let started = MonotonicClock.now
        let progress: TransformProgress
        do throws(BytesError) {
            // Unsafe: what's held of the read buffer. Safe: this task's own, and not written while it's decoded.
            progress = try unsafe worker.decoder.decompress(RawSpan(_unsafeBytes: worker.input[worker.held]), into: &output)
        } catch {
            throw failed(error, unit)
        }
        counters.busy.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
        worker.held = (worker.held.lowerBound + progress.consumed)..<worker.held.upperBound
        if progress.status == .needsInput { try read(&worker, unit) }
        return progress
    }

    /// Reads on, what's left moved to the front.
    private func read<Decoder: StreamUnitDecoder & ~Copyable>(_ worker: inout Worker<Decoder>, _ unit: StreamUnit) throws(Failure) {
        // The unit ends inside itself.
        guard !worker.unread.isEmpty else { throw failed(.insufficientData, unit) }
        let started = MonotonicClock.now
        let left = worker.held.count, count = min(sizes.read - left, worker.unread.count)
        // Unsafe: a move within the read buffer, and the rest of it to read into. Safe: this task's own, and `left + count` is at most its size.
        unsafe worker.input.copyMemory(from: UnsafeRawBufferPointer(rebasing: worker.input[worker.held]))
        try unsafe stage.read(at: worker.unread.lowerBound, into: UnsafeMutableRawBufferPointer(rebasing: worker.input[left..<(left + count)]))
        worker.held = 0..<(left + count)
        worker.unread = (worker.unread.lowerBound + count)..<worker.unread.upperBound
        counters.read.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
    }

    /// `error` in `unit`, as the source in order names it: by the block that the unit starts in.
    private func failed(_ error: BytesError, _ unit: StreamUnit) -> Failure { Failure(.decoding(error, block: unit.rawOffset / blockSize, kind: .stream)) }

    // MARK: The units

    private static func units(of stage: Stage, format: DecompressionFormat, file: Range<Int>) -> ([StreamUnit], isLzip: Bool)? {
        let read: (Int, Int, inout [UInt8]) -> Bool = { offset, count, buffer in
            guard offset >= 0, count >= 0, count <= file.count - offset else { return false }
            return read(stage, at: file.lowerBound + offset, count: count, into: &buffer)
        }
        var total = 0
        var units: [StreamUnit] = []
        /// The next unit, unless its size is past what its bytes can decode to, which an index or a trailer can claim: the next unit would be written at that distance.
        func add(offset: Int, storedSize: Int, rawSize: Int, _ location: StreamUnit.Location) -> Bool {
            // (Each is at most a quarter of `Int.max`: the index's and the trailers' readers see to that.)
            let (sum, overflow) = total.addingReportingOverflow(rawSize)
            guard !overflow, (rawSize + LZMADecoder.maximumExpansion - 1) / LZMADecoder.maximumExpansion <= storedSize else { return false }
            units.append(StreamUnit(offset: file.lowerBound + offset, storedSize: storedSize, rawOffset: total, rawSize: rawSize, location: location))
            total = sum
            return true
        }
        switch format {
        case .xz:
            guard let blocks = XZBlockIndex.locate(fileSize: file.count, read: read), blocks.count >= 2, blocks.count <= maximumUnits else { return nil }
            units.reserveCapacity(blocks.count)
            for block in blocks {
                guard add(offset: block.offset, storedSize: block.storedSize, rawSize: block.uncompressedSize, .block(block)) else { return nil }
            }
            return (units, false)
        case .lzip:
            guard let members = LzipMemberIndex.locate(fileSize: file.count, maximumMembers: maximumUnits, read: read), members.count >= 2 else { return nil }
            units.reserveCapacity(members.count)
            for member in members {
                guard add(offset: member.offset, storedSize: member.memberSize, rawSize: member.dataSize, .member(member)) else { return nil }
            }
            return (units, true)
        default:
            return nil
        }
    }

    /// Whether a file is written faster with its `units` decoded in order: where they end inside pieces, so that the system leaves most of the writing for the file's end
    /// (``pieceSize``), and each decoder can have a slot for a whole unit, so that none waits. (`xz -9`'s blocks of 192 MiB start pieces; where such large ones don't, no order is
    /// still better: 1.5 s for 2 GB, 2.1 in order, 1.2 with whole pieces.)
    private static func isSlower(_ units: [StreamUnit], pieceSize: Int, decoders: Int, budget: Int) -> Bool {
        if units.allSatisfy({ $0.rawOffset % pieceSize == 0 }) { return false }
        let largest = units.reduce(0) { max($0, $1.rawSize) }
        let slots = decoders == units.count ? decoders : decoders + ParallelStreamSource<Stage>.extraSlots
        return largest <= ParallelStreamSource<Stage>.maximumIndexedUnitSize && largest <= budget / slots
    }

    /// Sets the room in each unit's window by its header's dictionary.
    ///
    /// - Returns: The largest window a decoder takes for any of them; `nil` if a header can't be read, which decoding in order then reports.
    private static func setWindows(of units: inout [StreamUnit], stage: Stage) -> Int? {
        var largest = 0
        var header: [UInt8] = []
        header.reserveCapacity(XZDecoder.maximumBlockHeaderSize)
        for index in units.indices {
            let unit = units[index], dictionary: Int?
            switch unit.location {
            case .block:
                guard read(stage, at: unit.offset, count: min(unit.storedSize, XZDecoder.maximumBlockHeaderSize), into: &header) else { return nil }
                dictionary = XZDecoder.dictionarySize(ofBlock: header.span.bytes)
            case .member:
                guard read(stage, at: unit.offset, count: LzipDecoder.headerSize, into: &header) else { return nil }
                dictionary = LzipDecoder.dictionarySize(ofMember: header.span.bytes)
            }
            guard let dictionary else { return nil }
            units[index].windowRoom = windowRoom(dictionary: dictionary)
            // (A window for a whole unit is a multiple of 64 bytes.)
            largest = max(largest, min((unit.rawSize + 63) & ~63, dictionary + units[index].windowRoom))
        }
        return largest
    }

    private static func read(_ stage: Stage, at offset: Int, count: Int, into buffer: inout [UInt8]) -> Bool {
        if buffer.count != count {
            buffer.removeAll(keepingCapacity: true)
            buffer.append(contentsOf: repeatElement(0, count: count))
        }
        return buffer.withUnsafeMutableBytes { raw in
            do throws(Failure) {
                // Unsafe: the array's `count` bytes, valid for the closure.
                try unsafe stage.read(at: offset, into: raw)
                return true
            } catch {
                return false
            }
        }
    }
}
