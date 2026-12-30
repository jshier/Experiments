//
//  ParallelInflater.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
internal import Dispatch
import Synchronization

/// Decodes one raw DEFLATE stream on several cores, any stream, and gives its output in order, a part at a time.
///
/// ```swift
/// var inflater = ParallelInflater(lanes: 8)
/// let end = inflater.decompress(input, expecting: byteCount) { bytes in
///     use(bytes)
///     return bytes.byteCount       // what isn't used comes again, before what's next
/// }
/// // `nil`: something is wrong with the stream. A `DeflateDecoder` says what.
/// ```
///
/// (``ParallelDeflateDecoder`` is for streams with flushes in them, which come apart there.)
///
/// ## How it works
///
/// The input is cut into windows of 128 KB, or less if they make more than a megabyte or there are few of them. In each a thread looks for where a block may begin (`BlockSearch`), and decodes from there, without
/// knowing the 32 KB before it: it notes every match. A piece ends where a block ends at which a later window's piece begins.
///
/// Whether a piece began at a block, and not at bits that look like one, the piece before it tells: by ending exactly there. So only the chain that
/// starts with the stream's first block is believed. Along it each piece gets the true 32 KB from the one before, and its matches are copied again, in order,
/// which makes all its bytes right (`MatchNotes`). Then it's given out.
///
/// ## Memory, and streams that can't be cut
///
/// There are `lanes + 2` buffers, of one size whatever the stream does, kept for the next one. A piece that fills its buffer waits until all before it are given
/// out, and then goes on as a decoder on one thread does: it knows its history by then. So one block of a gigabyte, or a file made to mislead the search, takes
/// about the time that it takes on one thread.
public struct ParallelInflater: ~Copyable {
    /// How the work is cut up: everything but a test takes the standard.
    package struct Sizes {
        /// The input bytes in which one piece begins, at most: enough of them that looking for it doesn't count.
        package var window = 128 << 10
        /// The output that a window should make: more leaves the cache before it's mended and used, and fills buffers. The more a stream is compressed, the smaller are
        /// its windows, down to this many bytes, which most blocks have.
        package var windowOutput = 1 << 20
        package var leastWindow = 32 << 10
        /// The bytes a piece may make before it has to wait.
        package var output = 2 << 20
        /// The matches it may have.
        package var notes = 256 << 10
        /// The places in a window of the most bytes that are looked at before it's given up, twice as many as random bytes have; in a smaller one, its share.
        package var candidates = 1024

        package init() {}

        /// For streams whose output goes to a pool's blocks (BytesCompressionAsync's `ParallelInflateSource`): a third of the memory, for 4% of the time.
        /// (Silesia's `.tar.gz`, 4 lanes, M1 Max; `RESULTS.md`, 2026-12-29.)
        package static var forBlocks: Sizes {
            var sizes = Sizes()
            (sizes.windowOutput, sizes.output, sizes.notes) = (512 << 10, 768 << 10, 96 << 10)
            return sizes
        }

        /// What a buffer takes, once it's full.
        package var slotByteCount: Int { output + notes * 8 + InflateSlot.historyByteCount + InflateSlot.slack }
    }

    /// What gets the output, for other threads: one calls it at a time, and sees what the last one did, as both have held the work's lock.
    private struct Consumer: @unchecked Sendable {
        let consume: (RawSpan) -> Int?
    }

    /// Where a stream ended.
    public struct End: Sendable, Equatable {
        /// The input's first byte after the stream.
        public var consumed: Int
        /// The output's Adler-32; 1 if it wasn't asked for.
        public var adler32: UInt32
    }

    /// How many threads take part, the calling one included.
    public let lanes: Int
    /// Of how many pieces the last stream's output was put together. (One thread may have made all of them, if no other had time.)
    public private(set) var pieceCount = 0
    /// How many places looked like a block to the search, in the last stream.
    package private(set) var candidateCount = 0
    /// How many pieces of the last stream were decoded before what's before them was, and mended.
    package private(set) var mendedPieceCount = 0
    /// For tests: called by the thread that has decoded a piece, with whether its history is unknown yet.
    package var onPiece: (@Sendable (Bool) -> Void)?
    /// For tests: runs the lanes, on threads that are sure to be there, instead of Dispatch, which may have none to spare.
    package var runsLanes: ((_ count: Int, _ lane: @Sendable (Int) -> Void) -> Void)?

    private let sizes: Sizes
    private var work: InflateWork?

    /// Creates a decoder. It allocates its buffers with the first stream.
    ///
    /// - Parameter lanes: How many threads may take part: the performance cores of the machine at most.
    public init(lanes: Int) {
        self.init(lanes: lanes, sizes: Sizes())
    }

    package init(lanes: Int, sizes: Sizes) {
        precondition(lanes > 0, "Nobody to do it")
        precondition(sizes.window >= 16 && sizes.output >= 2 * InflateSlot.historyByteCount && sizes.output < 1 << 31 && sizes.notes > 0, "Pieces too small")
        self.lanes = lanes
        self.sizes = sizes
    }

    /// Frees the buffers. The next stream allocates them again.
    public mutating func releaseMemory() { work = nil }

    /// Decodes a whole stream.
    ///
    /// The calling thread works, and up to `lanes - 1` of Dispatch's; all are done when it returns.
    ///
    /// - Parameters:
    ///   - input: The stream, and whatever comes after it.
    ///   - byteCount: How many bytes it makes.
    ///   - leftoverByteCount: How many bytes `consume` may leave, at most.
    ///   - checksAdler32: Whether to compute the output's Adler-32.
    ///   - consume: Gets the output, in order, on one thread at a time, but not always on the same: all that's there and wasn't used before. Returns how many
    ///     bytes of it were used, from its start: all but `leftoverByteCount` at least; or `nil` to stop.
    /// - Returns: Where the stream ended. `nil` if `consume` stopped it; or for a stream that's damaged, cut off, or makes more or less than `byteCount` bytes,
    ///   of which some may have been given out.
    public mutating func decompress(
        _ input: RawSpan, expecting byteCount: Int, leftoverByteCount: Int = 0, checksAdler32: Bool = false, _ consume: (RawSpan) -> Int?
    ) -> End? {
        precondition(byteCount >= 0 && leftoverByteCount >= 0, "A negative size")
        let work = if let work, work.leftoverByteCount >= leftoverByteCount { work } else {
            InflateWork(slotCount: lanes + 2, sizes: sizes, leftoverByteCount: leftoverByteCount)
        }
        self.work = work
        work.onPiece = onPiece
        work.start(inputByteCount: input.byteCount, expecting: byteCount, isExact: true, checksum: checksAdler32 ? .zlib : .raw)
        let lanes = min(lanes, work.windowCount)
        if lanes == 1 {
            work.run(input, consume)
        } else {
            withoutActuallyEscaping(consume) { consume in
                let consumer = Consumer(consume: consume)
                if let runsLanes { return runsLanes(lanes) { _ in work.run(input, consumer.consume) } }
                DispatchQueue.concurrentPerform(iterations: lanes) { _ in work.run(input, consumer.consume) }
            }
        }
        (pieceCount, candidateCount, mendedPieceCount) = (work.pieceCount, work.candidateCount, work.mendedPieceCount)
        guard case let .finished(consumed) = work.outcome else { return nil }
        return End(consumed: consumed, adler32: checksAdler32 ? work.checksum : 1)
    }
}

/// A buffer, and the piece that's decoded in it.
///
/// Not synchronized: while a piece is `running` or being consumed it's one thread's; everything else happens under the work's lock.
package final class InflateSlot: @unchecked Sendable {
    fileprivate enum State {
        case free
        /// A thread decodes it, or looks for its start.
        case running
        /// It has stopped, at a full buffer or at its end, and isn't mended.
        case stopped
        /// Mended; its checksum is being computed.
        case mended
        case ready
        /// Given out, and there's more of it to decode.
        case waiting
    }

    /// Why it stopped.
    fileprivate enum Stop {
        case full
        /// Where the piece of this window begins.
        case window(Int)
        case finished
        case failed
    }

    static let historyByteCount = 32768
    /// Bytes after the output's end that loops may write to, or read.
    static let slack = 64

    fileprivate var stream = InflateStream(format: .raw)
    /// All buffers', of which this has a part to itself: the bytes, and then the notes.
    fileprivate let storage: RawStorage
    private let notes: Int, notesCapacity: Int
    /// The bytes before ``start`` that are this one's: what was left over, and the history.
    private let roomBefore: Int
    /// Where the piece's own bytes begin: after what's left over from the one before, and the history.
    fileprivate let start: Int
    private let end: Int

    fileprivate var window = 0
    fileprivate var state = State.free
    fileprivate var stop = Stop.full
    /// The next bit to decode, and the end of what's there.
    package fileprivate(set) var position = 0
    fileprivate var filled: Int
    /// Whether the bytes before the piece are the stream's; else its matches are noted.
    fileprivate var knowsHistory = false
    /// Whether this is the stream's first piece, in its first buffer.
    fileprivate var hasNothingBefore = false
    fileprivate var taken = MatchNotes.none
    fileprivate var checksum: UInt32 = 0
    /// What it takes to add ``checksum`` to the one of what's before it.
    fileprivate var shift: UInt32 = 0
    /// Set for a piece that nobody waits for any more.
    fileprivate let isUnwanted = Atomic(false)
    /// Set when the piece before it has said where it begins: nobody has to look for that any more, and all may be waiting for it.
    fileprivate let isPlaced = Atomic(false)

    fileprivate init(in storage: RawStorage, at offset: Int, sizes: ParallelInflater.Sizes, leftoverByteCount: Int) {
        self.storage = storage
        roomBefore = (leftoverByteCount + 63) & ~63 + Self.historyByteCount
        start = offset + roomBefore
        end = start + sizes.output
        filled = start
        (notes, notesCapacity) = ((end + Self.slack + 63) & ~63, sizes.notes)
    }

    /// What one takes of the storage: a multiple of what the caches of two cores have lines of (128 bytes), so that neither waits for the other's.
    fileprivate static func byteCount(sizes: ParallelInflater.Sizes, leftoverByteCount: Int) -> Int {
        let bytes = (leftoverByteCount + 63) & ~63 + historyByteCount + sizes.output + slack
        return ((bytes + 63) & ~63 + sizes.notes * MemoryLayout<UInt64>.stride + 127) & ~127
    }

    /// The piece's own bytes: for who gives it out, until it has said so (``InflateWork/gave(_:isGood:)``).
    package var bytes: RawSpan {
        @_lifetime(borrow self)
        get {
            // Unsafe: the span's lifetime moved from the local reference to this. Safe: this owns the storage.
            let storage = storage
            return unsafe _overrideLifetime(storage.bytes(start..<filled), borrowing: self)
        }
    }

    fileprivate var history: Range<Int> { (start - Self.historyByteCount)..<start }

    /// Makes it a new piece of `window`, whose first bit is to be found or known.
    fileprivate func begin(_ window: Int) {
        self.window = window
        state = .running
        filled = start
        isUnwanted.store(false, ordering: .relaxed)
        isPlaced.store(false, ordering: .relaxed)
        stream.reset()
    }

    /// Decodes on from ``position``, until the first block's end at `bit` or later, or until it's full.
    fileprivate func decode(_ input: RawSpan, stoppingFrom bit: Int) -> InflateStream.BlockStop? {
        // (What's before the output isn't history then: a match that reaches there is wrong.)
        let base = hasNothingBefore ? start : history.lowerBound
        var taken: MatchNotes? = knowsHistory ? nil : taken
        // Unsafe: the storage's bytes. Safe: a running piece's buffer is its thread's alone.
        let result = unsafe storage.withMutableBytes(base..<end) { output in
            try? stream.runBlocks(input, from: position, into: &output, at: filled &- base, stoppingFrom: bit, notes: &taken)
        }
        guard let result else { return nil }
        position = result.position
        filled = base &+ result.end
        if let taken { self.taken = taken }
        return result.stop
    }

    /// Forgets the notes, and takes them from here on.
    fileprivate func startNotes() {
        // Unsafe: the notes' address, a multiple of 64. Safe: room for as many words, this one's alone, and the storage lives as long as this, which is what keeps the value.
        taken = unsafe MatchNotes(base: storage.pointer(notes).assumingMemoryBound(to: UInt64.self), capacity: notesCapacity)
    }

    /// Copies the matches again, with the true history in place.
    fileprivate func mend(_ patterns: Span<SIMD16<UInt8>>) {
        // Unsafe: the storage's bytes. Safe: the thread that mends is the only one with the piece, which has stopped.
        unsafe storage.withMutableBytes(history.lowerBound..<(end &+ Self.slack)) { taken.replay(in: &$0, patterns) }
        taken = .none
    }

    /// Puts bytes before the piece's: as many as `source` has.
    fileprivate func prepend(_ source: RawSpan) {
        precondition(source.byteCount <= roomBefore, "More than there's room for")
        source.withUnsafeBytes { bytes in
            guard let address = bytes.baseAddress else { return }
            // Unsafe: an address in the storage. Safe: there's room for them (checked), and they're the caller's.
            unsafe storage.pointer(start &- bytes.count).copyMemory(from: address, byteCount: bytes.count)
        }
    }
}

/// One stream's work: who does what next, under one lock.
///
/// Every thread takes the first of these jobs that there is: mend the next piece of the chain, give out the next one that's ready, decode on with a piece that
/// was full, begin the next window. Nobody waits for a job that nobody has begun, so any number of threads will do.
///
/// Who changes something doesn't wake the others: it looks for its own next job. Whoever takes a job wakes one other if there's one more (`next`), who does the same;
/// and so does who changes something and then goes on with what it does (`mend`). Waking all at every change took 240 system calls an image with 8 threads.
package final class InflateWork: @unchecked Sendable {
    package enum Job {
        case mend(InflateSlot)
        case consume(InflateSlot)
        case decode(InflateSlot)
        case begin(InflateSlot)
    }

    /// What there is to do now.
    package enum Step {
        case job(Job)
        /// Nothing, until somebody has done something: ``park(_:)``.
        case wait
        case over
    }

    /// How it ended.
    package enum Outcome: Equatable {
        case running
        /// The stream's end, in bytes.
        case finished(Int)
        /// It's damaged, or cut off, or not of the size it should have.
        case failed
        /// Its user has stopped it.
        case stopped
    }

    /// Where a window's piece begins.
    private enum Place { static let unknown = -1, none = -2 }

    fileprivate let leftoverByteCount: Int
    private let sizes: ParallelInflater.Sizes
    private let slots: [InflateSlot]
    private let monitor = Monitor()
    /// Tasks that wait, where the lanes are tasks. Under the lock.
    private var parked = UniqueArray<Continuation<Void, Never>>()
    /// Set at the end, whatever it was: every thread leaves.
    private let isOver = Atomic(false)
    private let shares = BlockSearch.shares
    private let patterns = MatchNotes.patterns

    // Under the lock:
    package private(set) var windowCount = 0
    /// In bytes.
    private var windowSize = 1
    /// Where each window's first block is, of the windows that anyone has said something about (``place(of:)``).
    private var places: [Int] = []
    /// The first window that nobody has begun.
    private var nextWindow = 0
    /// The window whose piece is mended next: it begins where the last mended one ended.
    private var chainWindow = 0
    private var isMending = false
    /// Every buffer's bytes: the slots', then ``tail``'s and ``leftover``'s. (One allocation: each slot's own were three.)
    private let storage: RawStorage
    /// Where the last bytes are that were mended: the history of what's next in the chain.
    private let tail: Int
    /// Mended pieces that weren't given out, in order.
    private var queue: [InflateSlot] = []
    private var isConsuming = false
    /// Mended bytes, and bytes given out.
    private var mendedByteCount = 0
    private var givenByteCountUnderLock = 0
    /// `nil` if it isn't known.
    private var expected: Int?
    private var format = DeflateFormat.raw
    /// Of all that was given out (of a container's kind; none for `.raw`), once it's over.
    package private(set) var checksum: UInt32 = 0
    /// The compressed bits and the bytes of the last piece that was mended.
    private var lastPiece = (bits: 0, bytes: 0)
    private var mendedPosition = 0
    private let leftover: Int
    private var leftoverCount = 0
    package private(set) var pieceCount = 0
    private(set) var candidateCount = 0
    package private(set) var mendedPieceCount = 0
    package var onPiece: (@Sendable (Bool) -> Void)?
    private var outcomeUnderLock = Outcome.running
    /// Set by ``stop()``, for good.
    private var isStopped = false

    package init(slotCount: Int, sizes: ParallelInflater.Sizes, leftoverByteCount: Int) {
        self.sizes = sizes
        self.leftoverByteCount = leftoverByteCount
        let stride = InflateSlot.byteCount(sizes: sizes, leftoverByteCount: leftoverByteCount)
        tail = slotCount * stride
        leftover = tail + InflateSlot.historyByteCount
        let storage = RawStorage(byteCount: leftover + leftoverByteCount, alignment: 128)
        self.storage = storage
        slots = (0..<slotCount).map { InflateSlot(in: storage, at: $0 * stride, sizes: sizes, leftoverByteCount: leftoverByteCount) }
        queue.reserveCapacity(slotCount)
    }

    /// Begins a stream, before the lanes do, or after they're done with the last one.
    ///
    /// - Parameters:
    ///   - byteCount: How many bytes it makes, or `nil`. If it's not `isExact` it's a guess, which only says how to cut the input.
    ///   - format: Whose checksum to compute (its header and trailer are the caller's).
    package func start(inputByteCount: Int, expecting byteCount: Int?, isExact: Bool, checksum format: DeflateFormat) {
        monitor.lock()
        defer { monitor.unlock() }
        // (Stopped before it began.)
        if isStopped { return }
        // (The last window has what's left, up to two.)
        let share = Int(Double(inputByteCount) / Double(max(byteCount ?? inputByteCount * 3, 1)) * Double(sizes.windowOutput))
        // Short streams have six windows, if those have a few blocks each.
        let most = min(sizes.window, max(48 << 10, inputByteCount / 6))
        windowSize = min(most, max(sizes.leastWindow, share))
        windowCount = max(1, inputByteCount / windowSize)
        places.removeAll(keepingCapacity: true)
        places.append(0)
        for slot in slots { slot.state = .free }
        (nextWindow, chainWindow, mendedByteCount, leftoverCount, pieceCount, candidateCount) = (0, 0, 0, 0, 0, 0)
        mendedPieceCount = 0
        (isMending, isConsuming) = (false, false)
        queue.removeAll(keepingCapacity: true)
        expected = isExact ? byteCount : nil
        self.format = format
        checksum = format.initialChecksum
        (givenByteCountUnderLock, mendedPosition, lastPiece) = (0, 0, (0, 0))
        outcomeUnderLock = .running
        isOver.store(false, ordering: .relaxed)
    }

    // MARK: Lanes that are tasks

    /// Where the blocks of the stream in `input` begin, after its header: `nil` if there's anything wrong with that.
    package static func headerByteCount(_ input: RawSpan, _ format: DeflateFormat) -> Int? {
        if format == .raw { return 0 }
        var stream = InflateStream(format: format)
        return try? stream.readHeader(input)
    }

    /// Whether what follows a gzip member is only padding: `nil` if it's something else than that or another member.
    package static func isPadding(_ rest: RawSpan) -> Bool? {
        guard rest.load(fromByteOffset: 0, as: UInt8.self) == 0 else { return false }
        return (try? InflateStream.checkPadding(rest)) == nil ? nil : true
    }

    /// The next job, or that there's none now. Whoever gets one does it (``perform(_:_:)``).
    package func step() -> Step {
        monitor.lock()
        defer { monitor.unlock() }
        if isOver.load(ordering: .relaxed) { return .over }
        guard let job = job() else { return .wait }
        wakeForMore()
        return .job(job)
    }

    /// Resumes a task when there may be something to do: at once, if there is now.
    package func park(_ task: consuming Continuation<Void, Never>) {
        monitor.lock()
        if isOver.load(ordering: .relaxed) || hasJob {
            monitor.unlock()
            task.resume()
        } else {
            parked.append(task)
            monitor.unlock()
        }
    }

    /// Does a job.
    ///
    /// - Returns: A piece to be given out, by who called this; then ``gave(_:isGood:)``. Nobody else gives one out meanwhile.
    package func perform(_ job: Job, _ input: RawSpan) -> InflateSlot? {
        switch job {
        case let .mend(slot): mend(slot)
        case let .consume(slot): return slot
        case let .decode(slot): decode(slot, input)
        case let .begin(slot):
            if find(slot, input) { decode(slot, input) }
        }
        return nil
    }

    /// Ends it, from any thread, for good: a stream that begins later is over at once.
    package func stop() {
        monitor.lock()
        defer { monitor.unlock() }
        finish(.stopped)
        (isStopped, outcomeUnderLock) = (true, .stopped)
    }

    /// How it ended. (Under the lock: whoever stops it does so at any time.)
    package var outcome: Outcome {
        monitor.lock()
        defer { monitor.unlock() }
        return outcomeUnderLock
    }

    /// Where the input is that a job begins to read, if it's any that nobody has read yet.
    package func newInput(of job: Job) -> Int? {
        guard case let .begin(slot) = job else { return nil }
        return slot.window * windowSize
    }

    /// The bytes given out so far: all of the output, if it's finished.
    package var givenByteCount: Int {
        monitor.lock()
        defer { monitor.unlock() }
        return givenByteCountUnderLock
    }

    /// Whether more lanes would help, by the last piece that was decoded: not with what's stored or hardly compressed, or compressed so much that decoding is copying.
    package var isWorthMoreLanes: Bool {
        monitor.lock()
        defer { monitor.unlock() }
        let (bits, bytes) = lastPiece
        return bytes * 8 > bits + bits / 16 && bytes / 6 < bits
    }

    /// One thread's part: until all is done.
    fileprivate func run(_ input: RawSpan, _ consume: (RawSpan) -> Int?) {
        while let job = next() {
            if let slot = perform(job, input) { give(slot, consume) }
        }
    }

    // MARK: Jobs

    private func next() -> Job? {
        monitor.lock()
        defer { monitor.unlock() }
        while !isOver.load(ordering: .relaxed) {
            if let job = job() {
                wakeForMore()
                return job
            }
            monitor.wait()
        }
        return nil
    }

    /// Wakes a thread if one waits and there's a job. Under the lock.
    private func wakeForMore() {
        guard monitor.hasWaiting || !parked.isEmpty, hasJob else { return }
        if let task = parked.popLast() { task.resume() } else { monitor.wakeOne() }
    }

    /// Whether ``job()`` would find one.
    private var hasJob: Bool {
        if !isConsuming, let slot = queue.first, slot.state == .ready { return true }
        var hasFree = false
        for slot in slots {
            switch slot.state {
            case .waiting: return true
            case .stopped where !isMending && slot.window == chainWindow: return true
            case .free: hasFree = true
            default: break
            }
        }
        return hasFree && nextWindow < windowCount
    }

    private func job() -> Job? {
        if !isMending {
            for slot in slots where slot.window == chainWindow {
                if case .stopped = slot.state {
                    isMending = true
                    return .mend(slot)
                }
            }
        }
        if !isConsuming, let slot = queue.first, slot.state == .ready {
            isConsuming = true
            return .consume(slot)
        }
        for slot in slots where slot.state == .waiting {
            slot.state = .running
            return .decode(slot)
        }
        if nextWindow < windowCount, let slot = slots.first(where: { $0.state == .free }) {
            slot.begin(nextWindow)
            slot.hasNothingBefore = nextWindow == 0
            nextWindow += 1
            return .begin(slot)
        }
        return nil
    }

    /// Ends it all. Under the lock.
    private func finish(_ outcome: Outcome) {
        guard !isOver.load(ordering: .relaxed) else { return }
        outcomeUnderLock = outcome
        isOver.store(true, ordering: .relaxed)
        monitor.wakeAll()
        while let task = parked.popLast() { task.resume() }
    }

    // MARK: Decoding

    /// The first bit after a window.
    private func windowEnd(_ window: Int) -> Int { window == windowCount - 1 ? .max : (window + 1) * windowSize * 8 }

    /// What's known about a window. Under the lock.
    private func place(of window: Int) -> Int { window < places.count ? places[window] : Place.unknown }

    /// Under the lock. (The table grows as windows are reached: a file of many members begins the rest of itself again at each.)
    private func setPlace(of window: Int, to place: Int) {
        while places.count <= window { places.append(Place.unknown) }
        places[window] = place
    }

    /// Finds where the slot's window has its first block, unless the piece before it has said so.
    ///
    /// - Returns: Whether there is one; else the slot is free again.
    private func find(_ slot: InflateSlot, _ input: RawSpan) -> Bool {
        let window = slot.window
        monitor.lock()
        var place = place(of: window)
        monitor.unlock()
        var count = 0
        if place == Place.unknown { (place, count) = search(slot, input) }
        monitor.lock()
        defer { monitor.unlock() }
        candidateCount += count
        if self.place(of: window) == Place.unknown { setPlace(of: window, to: place) }
        place = self.place(of: window)
        guard place >= 0, !slot.isUnwanted.load(ordering: .relaxed) else {
            slot.state = .free
            return false
        }
        slot.position = place
        // It's the chain's next one if the one before it is mended already: what's before it is known.
        slot.knowsHistory = chainWindow == window
        if slot.knowsHistory {
            if window > 0 {
                guard mendedByteCount >= InflateSlot.historyByteCount else {
                    finish(.failed)
                    return false
                }
                prependTail(to: slot)
            }
        } else {
            slot.startNotes()
        }
        return true
    }

    private func search(_ slot: InflateSlot, _ input: RawSpan) -> (place: Int, count: Int) {
        let shares = shares
        let end = min(windowEnd(slot.window), input.byteCount * 8)
        var position = slot.window * windowSize * 8
        var count = 0
        let most = max(1, sizes.candidates * windowSize / sizes.window)
        var isNeeded: Bool { !slot.isPlaced.load(ordering: .relaxed) && !slot.isUnwanted.load(ordering: .relaxed) && !isOver.load(ordering: .relaxed) }
        // In steps of 1 KB, to see whether it's still needed: the piece before may have come here meanwhile, and what follows waits then. So may each candidate be
        // the last, as a file can have many that take long.
        while position < end, isNeeded {
            let step = min(end, position + 8192)
            while let candidate = BlockSearch.candidate(in: input, from: position, to: step, shares.span) {
                count += 1
                if slot.stream.isDynamicBlock(input, at: candidate) { return (candidate, count) }
                if count >= most || !isNeeded { return (Place.none, count) }
                position = candidate + 1
            }
            position = step
        }
        return (Place.none, count)
    }

    /// Decodes a piece until it ends or is full.
    private func decode(_ slot: InflateSlot, _ input: RawSpan) {
        var bit = windowEnd(slot.window)
        while true {
            let stop = slot.decode(input, stoppingFrom: bit)
            onPiece?(!slot.knowsHistory)
            monitor.lock()
            defer { monitor.unlock() }
            if isOver.load(ordering: .relaxed) { return }
            if slot.isUnwanted.load(ordering: .relaxed) {
                slot.state = .free
                return
            }
            switch stop {
            case nil, .needsInput: slot.stop = .failed
            case .finished: slot.stop = .finished
            case .full: slot.stop = .full
            case .betweenBlocks:
                let window = min(slot.position / (windowSize * 8), windowCount - 1)
                if slot.hasNothingBefore, slot.filled - slot.start < InflateSlot.historyByteCount {
                    // Whoever begins here could reach before the stream's start, and nobody would notice.
                    bit = windowEnd(window)
                    continue
                }
                // (Unknown: this is as good a guess as any, and the search needn't find it.)
                if place(of: window) == Place.unknown {
                    setPlace(of: window, to: slot.position)
                    for other in slots where other.window == window && other.state == .running { other.isPlaced.store(true, ordering: .relaxed) }
                }
                let place = place(of: window)
                guard place == slot.position else {
                    // No piece begins here. The next that this one may end at: that window's, if it's ahead, or one after it.
                    bit = place > slot.position ? place : windowEnd(window)
                    continue
                }
                slot.stop = .window(window)
            }
            slot.state = .stopped
            return
        }
    }

    // MARK: The chain

    /// Makes the chain's next piece right, hands its last bytes to the one after it, and computes its checksum.
    private func mend(_ slot: InflateSlot) {
        if case .failed = slot.stop { return finishLocked() }
        if !slot.knowsHistory {
            let patterns = patterns
            // (The tail is written by whoever mends: this thread.)
            prependTail(to: slot)
            slot.mend(patterns.span)
        }
        let count = slot.filled - slot.start
        monitor.lock()
        let isFirstPart = slot.window > 0 && !slot.knowsHistory
        if isFirstPart && mendedByteCount < InflateSlot.historyByteCount || count > (expected ?? .max) - mendedByteCount {
            // It's too long. (Or could have reached before the stream's start unseen: no piece ends that early, see `decode`.)
            finish(.failed)
            return monitor.unlock()
        }
        if isFirstPart { mendedPieceCount += 1 }
        slot.knowsHistory = true
        mendedByteCount += count
        lastPiece = (slot.position - mendedPosition, count)
        mendedPosition = slot.position
        keepTail(slot, count)
        isMending = false
        slot.state = .mended
        queue.append(slot)
        if case let .window(window) = slot.stop {
            pieceCount += 1
            chainWindow = window
            nextWindow = max(nextWindow, window)
            // Those in between began at what only looked like blocks.
            for other in slots where other !== slot && other.window < window && (other.state == .running || other.state == .stopped) {
                other.isUnwanted.store(true, ordering: .relaxed)
                if other.state == .stopped { other.state = .free }
            }
        } else if case .finished = slot.stop {
            pieceCount += 1
            if let expected, mendedByteCount != expected { finish(.failed) }
        }
        wakeForMore()
        monitor.unlock()

        if format != .raw {
            slot.checksum = format.checksum(slot.bytes)
            slot.shift = format.shift(forLength: count)
        }
        monitor.lock()
        slot.state = .ready
        monitor.unlock()
    }

    private func finishLocked() {
        monitor.lock()
        finish(.failed)
        monitor.unlock()
    }

    /// The history of a piece whose place in the chain is now.
    private func prependTail(to slot: InflateSlot) {
        let storage = storage
        slot.prepend(storage.bytes(tail..<(tail + InflateSlot.historyByteCount)))
    }

    /// Copies out the last 32 KB: of what came before too, if the piece has fewer. Under the lock, as a piece that begins copies them from there.
    private func keepTail(_ slot: InflateSlot, _ count: Int) {
        let size = InflateSlot.historyByteCount
        // Unsafe: addresses in the storage. Safe: the tail has `size` bytes, the slot as many before its end: its history if it needs more than it has made. (The
        // stream's first piece has none: what's copied from there then is never used, as nothing goes on or begins without `size` bytes.)
        unsafe storage.pointer(tail).copyMemory(from: storage.pointer(slot.filled - size), byteCount: size)
    }

    /// Gives a piece's bytes to the user, after what they left of the last ones.
    private func give(_ slot: InflateSlot, _ consume: (RawSpan) -> Int?) {
        let leftover = leftover, storage = storage
        slot.prepend(storage.bytes(leftover..<(leftover + leftoverCount)))
        let bytes = storage.bytes((slot.start - leftoverCount)..<slot.filled)
        let used = consume(bytes)
        var isGood = false
        if let used, used >= 0, used <= bytes.byteCount, bytes.byteCount - used <= leftoverByteCount {
            isGood = true
            leftoverCount = bytes.byteCount - used
            bytes.extracting(used...).withUnsafeBytes { rest in
                // Unsafe: an address in the storage. Safe: it has room for `leftoverByteCount` bytes, and only who consumes uses it.
                if let address = rest.baseAddress { unsafe storage.pointer(leftover).copyMemory(from: address, byteCount: rest.count) }
            }
        }
        gave(slot, isGood: isGood)
    }

    /// Says that a piece was given out, or that its user wants no more.
    package func gave(_ slot: InflateSlot, isGood: Bool) {
        monitor.lock()
        defer { monitor.unlock() }
        isConsuming = false
        queue.removeFirst()
        guard isGood else { return finish(.stopped) }
        let count = slot.filled - slot.start
        givenByteCountUnderLock += count
        checksum = format.combine(checksum, slot.checksum, shift: slot.shift, secondLength: count)
        switch slot.stop {
        case .full:
            // It's the chain's next one still: the tail is its own.
            slot.hasNothingBefore = false
            guard mendedByteCount >= InflateSlot.historyByteCount else { return finish(.failed) }
            prependTail(to: slot)
            slot.filled = slot.start
            slot.state = .waiting
        case .window: slot.state = .free
        case .finished: return finish(.finished((slot.position + 7) / 8))
        case .failed: return finish(.failed)
        }
    }
}
