internal import Bytes
internal import BytesAsync
internal import Disk
internal import Synchronization

// Decoding solid streams (and large files) apart from the writers: a stream worker decodes a stream's files in turn
// into chunk buffers, and each file's writer reads the chunks it overlaps as they arrive (Native7z's segments, a stream
// a segment: RAR5 has no points to split one at).
//
// - A stream's output is its files' data end to end, at their declared sizes, cut into chunks of `ChunkPool.chunkSize`
//   (the last shorter), each in a pool buffer, published in the stream's `StreamTable` for the files that overlap it,
//   and given back when the last of them has written its part.
// - Memory is bounded by the pool: a stream reserves its buffers before it decodes (up to `maximumReservation`
//   chunks), in stream order, and cycles them; the earliest stream not written always has its buffers, and its files
//   come first in the writers' queue: there's always progress.
// - A file whose data ends before its declared size is written as far as it goes (`fileEnded`): the stream goes on
//   (its window is right), the chunks wholly in the rest of its place skipped. A decoding error fails the file and every
//   later one (`streamFailed`), and every chunk after the current one.

/// The chunk buffers every stream decodes into, and the reservations that bound them (Native7z's, unchanged).
final class ChunkPool: Sendable {
    let chunkSize: Int
    let capacity: Int
    let maximumReservation: Int
    private let state: Mutex<State>

    struct Waiter: ~Copyable {
        let segment: Int
        let continuation: Continuation<Int, Never>
    }

    private static let make = -1
    private static let closed = -2
    private static let retry = -3
    private static let granted = -4

    struct State: ~Copyable {
        var buffers: [RawStorage] = []
        var free: [Int32] = []
        var unreserved: Int
        var nextTicket = 0
        var reserved: [Int32]
        var inUse: [Int32]
        var decoding: [Bool]
        var closed = false
        var reservationWaiters = WaiterQueue<Waiter>(capacity: 4)
        var bufferWaiters = WaiterQueue<Waiter>(capacity: 4)
    }

    init(segments: Int, chunkSize: Int, capacity: Int, maximumReservation: Int) {
        self.chunkSize = chunkSize
        self.capacity = max(capacity, 1)
        self.maximumReservation = max(1, min(maximumReservation, self.capacity))
        state = Mutex(State(
            unreserved: self.capacity, reserved: [Int32](repeating: 0, count: segments), inUse: [Int32](repeating: 0, count: segments),
            decoding: [Bool](repeating: false, count: segments)
        ))
    }

    func storage(_ index: Int32) -> RawStorage {
        state.withLock { $0.buffers[Int(index)] }
    }

    /// Waits for stream `segment`'s turn and room, then reserves `count` buffers for it: `false` if the pool closed.
    func reserve(_ segment: Int, count: Int) async -> Bool {
        let count = min(count, capacity)
        while true {
            let outcome = await wait(in: state) { state, continuation -> Int? in
                if state.closed { return Self.closed }
                if state.nextTicket == segment, state.unreserved >= count {
                    state.unreserved -= count
                    state.reserved[segment] = Int32(count)
                    state.decoding[segment] = true
                    state.nextTicket = segment + 1
                    return Self.granted
                }
                state.reservationWaiters.append(Waiter(segment: segment, continuation: continuation.take()!))
                return nil
            }
            if outcome == Self.closed { return false }
            if outcome == Self.granted {
                wakeReservation()
                return true
            }
        }
    }

    private func wakeReservation() {
        let woken: Continuation<Int, Never>? = state.withLock { state in Self.turn(&state) }
        if let woken { woken.resume(returning: Self.retry) }
    }

    private static func turn(_ state: inout State) -> Continuation<Int, Never>? {
        let ticket = state.nextTicket
        if let waiter = state.reservationWaiters.removeFirst(where: { $0.segment == ticket }) { return waiter.continuation }
        return nil
    }

    /// A buffer for stream `segment`'s next chunk, waiting while all of its reservation holds chunks not yet written:
    /// `nil` if the pool closed.
    func acquire(_ segment: Int) async -> Int32? {
        while true {
            let step = await wait(in: state) { state, continuation -> Int? in
                if state.closed { return Self.closed }
                if state.inUse[segment] < state.reserved[segment] {
                    state.inUse[segment] += 1
                    if let index = state.free.popLast() { return Int(index) }
                    return Self.make
                }
                state.bufferWaiters.append(Waiter(segment: segment, continuation: continuation.take()!))
                return nil
            }
            switch step {
            case Self.closed:
                return nil
            case Self.make:
                let buffer = RawStorage(byteCount: chunkSize)
                return state.withLock { state in
                    state.buffers.append(buffer)
                    return Int32(state.buffers.count - 1)
                }
            case 0...:
                return Int32(step)
            default:
                continue
            }
        }
    }

    func release(_ index: Int32, segment: Int) {
        let woken: Continuation<Int, Never>? = state.withLock { state in
            state.free.append(index)
            state.inUse[segment] -= 1
            if state.decoding[segment] {
                if let waiter = state.bufferWaiters.removeFirst(where: { $0.segment == segment }) { return waiter.continuation }
                return nil
            }
            state.reserved[segment] -= 1
            state.unreserved += 1
            return Self.turn(&state)
        }
        if let woken { woken.resume(returning: Self.retry) }
    }

    func finish(_ segment: Int) {
        state.withLock { state in
            state.decoding[segment] = false
            let unused = state.reserved[segment] - state.inUse[segment]
            state.reserved[segment] -= unused
            state.unreserved += Int(unused)
        }
        wakeReservation()
    }

    func close() {
        var reservations = state.withLock { state in
            state.closed = true
            return state.reservationWaiters.removeAll()
        }
        var buffers = state.withLock { $0.bufferWaiters.removeAll() }
        while let waiter = reservations.popFirst() {
            waiter.continuation.resume(returning: Self.closed)
        }
        while let waiter = buffers.popFirst() {
            waiter.continuation.resume(returning: Self.closed)
        }
    }
}

/// One stream's chunks: which are decoded, which buffer holds each, and which of its files still need each one.
///
/// Chunk `k` is the stream's output from `k * chunkSize`: boundaries are arithmetic, and per-chunk state exists only for
/// the chunks published and still needed (at most the stream's reservation), so a table costs its files, not the
/// sizes they claim. Chunks are resolved in order: published, or skipped (wholly in a short file's missing part), or
/// failed from some chunk on.
final class StreamTable: Sendable {
    /// The stream's number in the pool (its order among the streams decoded by workers).
    let segment: Int
    /// Its files (entry indices), in stream order.
    let files: [Int]
    /// Where each file starts in the stream's output, and the end.
    let fileStarts: [Int]
    let chunkSize: Int
    let chunkCount: Int
    /// The decoder memory decoding the stream takes (``DecoderBudget``).
    let window: Int
    let pool: ChunkPool
    private let probe: ExtractionProbe?
    private let state: Mutex<State>

    struct Waiter: ~Copyable {
        let chunk: Int
        let continuation: Continuation<Void, Never>
    }

    struct Live {
        var chunk: Int
        var buffer: Int32
        var users: Int
    }

    struct State: ~Copyable {
        /// Chunks before this are resolved (published, given back, or skipped).
        var frontier = 0
        /// The published chunks some file still needs, and their buffers.
        var live: [Live] = []
        /// Chunks from this one on won't come (`Int.max`: none), and why.
        var failedFrom = Int.max
        var failure = RarError.cancelled
        /// Per file: the first chunk it hasn't given back (`Int.max`: it's done with the stream).
        var nextRelease: [Int]
        /// Files not done yet: when none are left, the stream needn't be decoded further.
        var liveFiles: Int
        /// The stream's failure from a file on.
        var failedFromFile = Int.max
        var streamFailure = RarError.cancelled
        /// Files whose data ended before their size: how much there is.
        var produced: [Int: Int] = [:]
        var waiters = WaiterQueue<Waiter>(capacity: 8)
    }

    enum Chunk {
        case buffer(Int32)
        /// Resolved, and not kept: no file still reading it needed it (an empty file's chunk, one in a short file's
        /// missing part).
        case passed
        case failed(RarError)
    }

    init(segment: Int, files: [Int], sizes: [Int], chunkSize: Int, window: Int, pool: ChunkPool, probe: ExtractionProbe? = nil) {
        self.probe = probe
        self.segment = segment
        self.files = files
        self.chunkSize = chunkSize
        self.window = window
        self.pool = pool
        var fileStarts = [Int]()
        fileStarts.reserveCapacity(files.count + 1)
        var offset = 0
        for size in sizes {
            fileStarts.append(offset)
            offset += size
        }
        fileStarts.append(offset)
        self.fileStarts = fileStarts
        // At least one chunk (an empty stream's files still wait for it).
        chunkCount = max(1, offset / chunkSize + (offset % chunkSize == 0 ? 0 : 1))
        var nextRelease = [Int](repeating: 0, count: files.count)
        for file in files.indices {
            nextRelease[file] = min(fileStarts[file] / chunkSize, chunkCount - 1)
        }
        state = Mutex(State(nextRelease: nextRelease, liveFiles: files.count))
    }

    /// Where chunk `index` starts in the stream's output (`chunkCount`: the end).
    func chunkStart(_ index: Int) -> Int {
        min(index * chunkSize, fileStarts[files.count])
    }

    /// The chunk holding stream offset `offset` (the last, for the end).
    func chunk(containing offset: Int) -> Int {
        min(offset / chunkSize, chunkCount - 1)
    }

    /// The memory the table's arrays hold (their capacities, not their counts): its files, their starts, what each has
    /// given back, its live chunks, the short files' ends, and its waiter queue (8 slots; more only while writers wait).
    var footprint: Int {
        let words = MemoryLayout<Int>.stride
        let fixed = files.capacity * words + fileStarts.capacity * words
        return fixed + state.withLock { state in
            state.nextRelease.capacity * words + state.live.capacity * MemoryLayout<Live>.stride
                + state.produced.capacity * 2 * words + 8 * MemoryLayout<Waiter?>.stride
        }
    }

    // MARK: The worker's side

    /// Whether every file is done (written, skipped, failed, or dropped by Disk): nothing more needs decoding.
    var isAbandoned: Bool {
        state.withLock { $0.liveFiles == 0 }
    }

    /// Chunk `index` is decoded into `buffer`: wakes the writers waiting for it (or gives the buffer back, if no file
    /// needs it now).
    func publish(_ index: Int, buffer: Int32) {
        let start = chunkStart(index), end = chunkStart(index + 1)
        var unused = false
        var woken: WaiterQueue<Waiter> = state.withLock { state in
            // The files that overlap the chunk and still need it.
            var users = 0
            var file = Self.file(containing: start, in: fileStarts)
            while file < files.count, fileStarts[file] < end || (fileStarts[file] == start && start == end) {
                if fileStarts[file + 1] > fileStarts[file], fileStarts[file + 1] > start, state.nextRelease[file] <= index {
                    users += 1
                }
                file += 1
            }
            state.frontier = max(state.frontier, index + 1)
            if users == 0 {
                unused = true
            } else {
                state.live.append(Live(chunk: index, buffer: buffer, users: users))
            }
            return state.waiters.removeAll { $0.chunk <= index }
        }
        if unused { pool.release(buffer, segment: segment) }
        while let waiter = woken.popFirst() {
            waiter.continuation.resume()
        }
    }

    /// Chunks before `index` that weren't published won't be: no file reads them (they're wholly in a short file's
    /// missing part).
    func skip(to index: Int) {
        var woken: WaiterQueue<Waiter> = state.withLock { state in
            state.frontier = max(state.frontier, index)
            return state.waiters.removeAll { $0.chunk < index }
        }
        while let waiter = woken.popFirst() {
            waiter.continuation.resume()
        }
    }

    /// Chunks from `index` on won't come: `error` for the writers that need them.
    func fail(from index: Int, _ error: RarError) {
        var woken: WaiterQueue<Waiter> = state.withLock { state in
            if index < state.failedFrom {
                state.failedFrom = index
                state.failure = error
            }
            return state.waiters.removeAll { $0.chunk >= index }
        }
        while let waiter = woken.popFirst() {
            waiter.continuation.resume()
        }
    }

    /// The stream broke at file `file`: it and every later file fail with `error`.
    func streamFailed(from file: Int, _ error: RarError) {
        state.withLock { state in
            if file < state.failedFromFile {
                state.failedFromFile = file
                state.streamFailure = error
            }
        }
    }

    /// File `file`'s data ended after `produced` bytes, before its size: its writer stops there. Called before the
    /// chunk where it ends is published.
    func fileEnded(_ file: Int, produced: Int) {
        state.withLock { state in
            if state.produced[file] == nil { state.produced[file] = produced }
        }
    }

    // MARK: The writers' side

    /// Waits for chunk `index`.
    func wait(for index: Int) async -> Chunk {
        while true {
            var steps = 0
            let ready: Chunk? = state.withLock { state in Self.ready(&state, index, steps: &steps) }
            probe?.looked(steps)
            if let ready { return ready }
            await BytesAsync.wait(in: state) { state, continuation -> Void? in
                var steps = 0
                if Self.ready(&state, index, steps: &steps) != nil { return () }
                state.waiters.append(Waiter(chunk: index, continuation: continuation.take()!))
                return nil
            }
        }
    }

    /// Chunk `index`'s state, without scanning anything that grows with the stream: its buffer if it's live, a failure
    /// if it won't come, passed if it was resolved without being kept, else `nil` (not decoded yet).
    private static func ready(_ state: inout State, _ index: Int, steps: inout Int) -> Chunk? {
        for live in state.live {
            steps += 1
            guard live.chunk == index else { continue }
            return .buffer(live.buffer)
        }
        if index >= state.failedFrom { return .failed(state.failure) }
        if index < state.frontier { return .passed }
        return nil
    }

    /// Where file `file`'s data ends in the stream: its end, or sooner if it ended short (known once the chunk where it
    /// ends is published).
    func dataEnd(of file: Int) -> Int {
        let produced = state.withLock { $0.produced[file] }
        return produced.map { fileStarts[file] + $0 } ?? fileStarts[file + 1]
    }

    /// The stream's failure from a file at or before `file`, or `nil`.
    func failure(of file: Int) -> RarError? {
        state.withLock { state in
            file >= state.failedFromFile ? state.streamFailure : nil
        }
    }

    /// File `file` has written its part of chunk `index` (and of every chunk before it).
    func release(file: Int, through index: Int) {
        // Only the chunks it overlaps counted it (none, for an empty file).
        let start = fileStarts[file], end = fileStarts[file + 1]
        let last = start < end ? min(index, chunk(containing: end - 1)) : -1
        let freed: [Int32] = state.withLock { state in
            let first = state.nextRelease[file]
            guard first <= index, first != .max else { return [] }
            state.nextRelease[file] = index + 1
            return first <= last ? Self.drop(&state, file: file, chunks: first...last) : []
        }
        for buffer in freed {
            pool.release(buffer, segment: segment)
        }
    }

    /// File `file` is done (written, skipped, failed, or dropped): its chunks not given back yet go back, and it no longer
    /// keeps the stream going. Done once; later calls do nothing.
    func releaseAll(file: Int) {
        let start = fileStarts[file], end = fileStarts[file + 1]
        let last = start < end ? chunk(containing: end - 1) : -1
        let freed: [Int32] = state.withLock { state in
            let first = state.nextRelease[file]
            guard first != .max else { return [] }
            state.nextRelease[file] = .max
            state.liveFiles -= 1
            return first <= last ? Self.drop(&state, file: file, chunks: first...last) : []
        }
        for buffer in freed {
            pool.release(buffer, segment: segment)
        }
    }

    /// The live chunks in `chunks` lose a user; the buffers of those that lose their last.
    private static func drop(_ state: inout State, file: Int, chunks: ClosedRange<Int>) -> [Int32] {
        var freed: [Int32] = []
        var index = 0
        while index < state.live.count {
            if chunks.contains(state.live[index].chunk) {
                state.live[index].users -= 1
                if state.live[index].users == 0 {
                    freed.append(state.live[index].buffer)
                    state.live.remove(at: index)
                    continue
                }
            }
            index += 1
        }
        return freed
    }

    /// The file whose data holds `offset` (the first of several starting there), by binary search.
    private static func file(containing offset: Int, in starts: [Int]) -> Int {
        var low = 0, high = starts.count - 2
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        // Back to the first file starting there (empty files before a non-empty one at the same offset).
        while low > 0, starts[low - 1] == starts[low], starts[low] == offset {
            low -= 1
        }
        return max(low, 0)
    }
}

/// The memory decoders' windows take at once (``RarExtractionOptions/decoderMemory``), granted to streams in their
/// order (tickets: the earliest stream not decoded always gets its share first, as ``ChunkPool``'s reservations go).
/// A stream needing more than all of it gets all of it, alone.
final class DecoderBudget: Sendable {
    let capacity: Int
    private let probe: ExtractionProbe?
    private let state: Mutex<State>

    struct Waiter: ~Copyable {
        let ticket: Int
        let bytes: Int
        let continuation: Continuation<Bool, Never>
    }

    struct State: ~Copyable {
        var available: Int
        var nextTicket = 0
        /// The next ticket ``acquire(bytes:)`` issues (callers in arrival order).
        var issued = 0
        /// Tickets given up before their turn.
        var passed: Set<Int> = []
        var closed = false
        var waiters = WaiterQueue<Waiter>(capacity: 4)
    }

    init(capacity: Int, probe: ExtractionProbe?) {
        self.capacity = max(capacity, 1)
        self.probe = probe
        state = Mutex(State(available: self.capacity))
    }

    /// Waits for ticket `ticket`'s turn and `bytes` of room, then takes them: `false` if the budget closed.
    func acquire(_ ticket: Int, bytes: Int) async -> Bool {
        let granted = await wait(in: state) { state, continuation -> Bool? in
            if state.closed { return false }
            if state.nextTicket == ticket, Self.fits(bytes, state.available, self.capacity) {
                state.available -= bytes
                Self.advance(&state)
                return true
            }
            state.waiters.append(Waiter(ticket: ticket, bytes: bytes, continuation: continuation.take()!))
            return nil
        }
        if granted {
            probe?.held(capacity - state.withLock { $0.available })
            wake()
        }
        return granted
    }

    /// Waits for `bytes` of room, after every earlier caller of this method: `false` if the budget closed. (For a
    /// budget whose callers have no order of their own; don't mix with the ticketed calls.)
    func acquire(bytes: Int) async -> Bool {
        let granted = await wait(in: state) { state, continuation -> Bool? in
            if state.closed { return false }
            let ticket = state.issued
            state.issued += 1
            if state.nextTicket == ticket, Self.fits(bytes, state.available, self.capacity) {
                state.available -= bytes
                Self.advance(&state)
                return true
            }
            state.waiters.append(Waiter(ticket: ticket, bytes: bytes, continuation: continuation.take()!))
            return nil
        }
        if granted {
            probe?.held(capacity - state.withLock { $0.available })
            wake()
        }
        return granted
    }

    /// Gives ticket `ticket` up (its stream needs nothing): without waiting for its turn.
    func pass(_ ticket: Int) {
        state.withLock { state in
            if ticket == state.nextTicket {
                Self.advance(&state)
            } else if ticket > state.nextTicket {
                state.passed.insert(ticket)
            }
        }
        wake()
    }

    func release(_ bytes: Int) {
        guard bytes > 0 else { return }
        state.withLock { $0.available += bytes }
        wake()
    }

    func close() {
        var waiters = state.withLock { state in
            state.closed = true
            return state.waiters.removeAll()
        }
        while let waiter = waiters.popFirst() {
            waiter.continuation.resume(returning: false)
        }
    }

    private static func fits(_ bytes: Int, _ available: Int, _ capacity: Int) -> Bool {
        bytes <= available || (bytes > capacity && available == capacity)
    }

    private static func advance(_ state: inout State) {
        state.nextTicket += 1
        while state.passed.remove(state.nextTicket) != nil {
            state.nextTicket += 1
        }
    }

    /// Grants the waiting tickets whose turn it is and that fit, in order.
    private func wake() {
        while true {
            let woken: Continuation<Bool, Never>? = state.withLock { state in
                let ticket = state.nextTicket
                guard let waiter = state.waiters.removeFirst(where: { $0.ticket == ticket }) else { return nil }
                guard Self.fits(waiter.bytes, state.available, capacity) else {
                    state.waiters.append(waiter)
                    return nil
                }
                state.available -= waiter.bytes
                Self.advance(&state)
                return waiter.continuation
            }
            guard let woken else { return }
            probe?.held(capacity - state.withLock { $0.available })
            woken.resume(returning: true)
        }
    }
}

/// What an extraction or verification did inside, for tests: bytes decoded, the most decoder memory granted at once,
/// and the stream tables' memory.
package final class ExtractionProbe: Sendable {
    private let state = Mutex((decoded: 0, largestHeld: 0, tables: 0, lookups: 0, lookupSteps: 0))

    package init() {}

    /// Bytes the decoders produced (a file's bytes past its size, and drained files', included).
    package var decodedBytes: Int { state.withLock { $0.decoded } }
    /// The most decoder memory (``RarExtractionOptions/decoderMemory``) granted at once.
    package var largestDecoderMemory: Int { state.withLock { $0.largestHeld } }
    /// The stream tables' memory, together.
    package var tableBytes: Int { state.withLock { $0.tables } }
    /// How many times writers looked a chunk up, and the steps those lookups took together (live chunks scanned).
    package var lookups: (count: Int, steps: Int) { state.withLock { ($0.lookups, $0.lookupSteps) } }

    func decoded(_ count: Int) {
        state.withLock { $0.decoded += count }
    }

    func held(_ bytes: Int) {
        state.withLock { $0.largestHeld = max($0.largestHeld, bytes) }
    }

    func tables(_ bytes: Int) {
        state.withLock { $0.tables += bytes }
    }

    func looked(_ steps: Int) {
        state.withLock { state in
            state.lookups += 1
            state.lookupSteps += steps
        }
    }
}
