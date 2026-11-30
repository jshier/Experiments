internal import Bytes
internal import BytesAsync
internal import Disk
internal import Synchronization

// Decoding folders apart from the writers: a solid folder's files, a large file's folder, and each LZMA2 block of
// either, decoded by a pool of workers into chunk buffers that the writers of the folder's files read as they arrive.
//
// - A *segment* is what one worker decodes from start to end: a whole folder (its coder graph), or one of its LZMA2
//   blocks (a run of chunks that starts with a dictionary reset: 7-Zip's multithreaded encoder writes one every few
//   dictionaries' worth), each decoded on its own.
// - A segment's output is cut into *chunks* of ``ChunkPool/chunkSize`` (its last shorter), each in a pool buffer, published
//   in its folder's ``FolderTable`` for the files that overlap it, and given back when the last of them has written its
//   part.
//
// Memory is bounded by the pool: a segment reserves its buffers before it decodes (up to `maximumReservation` chunks,
// its whole output when that's smaller), in segment order, and cycles them (a chunk's buffer freed once written makes
// room for its next). Reserving in order means the earliest segment that isn't written always has its buffers, and its
// files come first in the writers' queue: there's always progress (Segments.swift's tests cover a pool of one
// reservation).

/// The chunk buffers every segment decodes into, and the reservations that bound them.
final class ChunkPool: Sendable {
    /// The size of every chunk but a segment's last: big enough that a chunk's overhead (a wait, a wake-up, a write)
    /// is noise, small enough that a writer starts soon after its folder's decoding does.
    let chunkSize: Int
    /// The most buffers that exist: the memory budget in chunks.
    let capacity: Int
    /// The most buffers one segment reserves: its whole output up to this many chunks, more then cycled.
    let maximumReservation: Int
    private let state: Mutex<State>

    struct Waiter: ~Copyable {
        /// The segment waiting: to reserve (its turn), or for one of its own buffers.
        let segment: Int
        /// Resumed with ``retry`` (look again) or ``closed``.
        let continuation: Continuation<Int, Never>
    }

    // What a wait ends with: a buffer's index (≥ 0), or one of these.
    /// Make a buffer (one is reserved, none is free).
    private static let make = -1
    private static let closed = -2
    /// Woken: look again.
    private static let retry = -3
    private static let granted = -4

    struct State: ~Copyable {
        var buffers: [RawStorage] = []
        var free: [Int32] = []
        /// Buffers no segment has reserved.
        var unreserved: Int
        /// The next segment allowed to reserve.
        var nextTicket = 0
        /// Per segment: buffers reserved, buffers in use (published, not yet given back), and whether it's still decoding.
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

    /// Buffer `index`.
    func storage(_ index: Int32) -> RawStorage {
        state.withLock { $0.buffers[Int(index)] }
    }

    /// Waits for segment `segment`'s turn and room, then reserves `count` buffers for it.
    ///
    /// - Returns: `false` if the pool closed (the extraction stopped).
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
                // The next segment may be waiting for its turn.
                wakeReservation()
                return true
            }
        }
    }

    /// Wakes the reservation waiter whose turn it is, to look again.
    private func wakeReservation() {
        let woken: Continuation<Int, Never>? = state.withLock { state in Self.turn(&state) }
        if let woken { woken.resume(returning: Self.retry) }
    }

    /// The reservation waiter whose turn it is, taken out of the queue.
    private static func turn(_ state: inout State) -> Continuation<Int, Never>? {
        let ticket = state.nextTicket
        if let waiter = state.reservationWaiters.removeFirst(where: { $0.segment == ticket }) { return waiter.continuation }
        return nil
    }

    /// A buffer for segment `segment`'s next chunk: one of its reservation, waiting while all of them hold chunks not
    /// yet written.
    ///
    /// - Returns: The buffer's index, or `nil` if the pool closed.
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
                // A reserved buffer not made yet: made outside the lock (its pages are touched only as it's filled).
                let buffer = RawStorage(byteCount: chunkSize)
                return state.withLock { state in
                    state.buffers.append(buffer)
                    return Int32(state.buffers.count - 1)
                }
            case 0...:
                return Int32(step)
            default:
                // Woken by a release: look again.
                continue
            }
        }
    }

    /// Gives back a chunk's buffer (its last file has written it, or it failed): to its segment while the segment is
    /// decoding, to the pool after.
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

    /// Segment `segment` has decoded everything: what it reserved and isn't using goes back to the pool.
    func finish(_ segment: Int) {
        state.withLock { state in
            state.decoding[segment] = false
            let unused = state.reserved[segment] - state.inUse[segment]
            state.reserved[segment] -= unused
            state.unreserved += Int(unused)
        }
        wakeReservation()
    }

    /// Stops everything: every waiter wakes, and every later call fails at once.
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

/// One segmented folder's chunks: which are decoded, which buffer holds each, and how many of the folder's files still
/// need each one.
final class FolderTable: Sendable {
    let folder: Int
    let isEncrypted: Bool
    /// Where each chunk starts in the folder's data, and the end: chunk `k` is `chunkStarts[k]..<chunkStarts[k + 1]`.
    let chunkStarts: [Int]
    /// The segment each chunk belongs to (the pool's numbering).
    let chunkSegments: [Int32]
    /// Where each of the folder's substreams starts in its data, and the end.
    let fileStarts: [Int]
    /// The substreams that are symbolic links: their targets are copied out as their chunks are decoded.
    let linkSubstreams: [Int]
    let pool: ChunkPool
    private let state: Mutex<State>

    struct Waiter: ~Copyable {
        let chunk: Int
        let continuation: Continuation<Void, Never>
    }

    struct State: ~Copyable {
        /// Per chunk: its buffer once published (-1 before, -2 after it's given back).
        var buffers: [Int32]
        /// Per chunk: the files that still need it.
        var users: [Int32]
        /// Per substream: the first of its chunks it hasn't given back.
        var nextRelease: [Int32]
        /// The first chunk that failed, and why (every chunk from it in its segment fails).
        var failures: [(range: Range<Int>, error: SevenZipError)] = []
        var waiters = WaiterQueue<Waiter>(capacity: 8)
        /// The links' targets, by their index in `linkSubstreams`.
        var captures: [[UInt8]]
    }

    /// A chunk as a writer gets it.
    enum Chunk {
        case buffer(Int32)
        case failed(SevenZipError)
    }

    init(folder: Int, isEncrypted: Bool, chunkStarts: [Int], chunkSegments: [Int32], fileStarts: [Int], linkSubstreams: [Int], pool: ChunkPool) {
        self.folder = folder
        self.isEncrypted = isEncrypted
        self.chunkStarts = chunkStarts
        self.chunkSegments = chunkSegments
        self.fileStarts = fileStarts
        self.linkSubstreams = linkSubstreams
        self.pool = pool
        let chunkCount = chunkStarts.count - 1
        // Each chunk's users: the files (not links, not empty ones) overlapping it.
        var users = [Int32](repeating: 0, count: chunkCount)
        var nextRelease = [Int32](repeating: 0, count: max(fileStarts.count - 1, 0))
        var chunk = 0
        var link = 0
        for file in 0..<(fileStarts.count - 1) {
            let start = fileStarts[file], end = fileStarts[file + 1]
            while chunk < chunkCount, chunkStarts[chunk + 1] <= start {
                chunk += 1
            }
            nextRelease[file] = Int32(chunk)
            // Links and empty files use no chunk: nothing to give back.
            if link < linkSubstreams.count, linkSubstreams[link] == file {
                link += 1
                nextRelease[file] = .max
                continue
            }
            guard end > start else {
                nextRelease[file] = .max
                continue
            }
            var k = chunk
            while k < chunkCount, chunkStarts[k] < end {
                users[k] += 1
                k += 1
            }
        }
        state = Mutex(State(
            buffers: [Int32](repeating: -1, count: chunkCount), users: users, nextRelease: nextRelease,
            captures: linkSubstreams.map { [UInt8](repeating: 0, count: fileStarts[$0 + 1] - fileStarts[$0]) }
        ))
    }

    var chunkCount: Int { chunkStarts.count - 1 }

    /// The chunk holding folder offset `offset` (the first, for an empty range at a chunk's start).
    func chunk(containing offset: Int) -> Int {
        var low = 0, high = chunkCount - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if chunkStarts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low
    }

    // MARK: The workers' side

    /// Chunk `index` is decoded into buffer `buffer`: wakes the writers waiting for it, and copies out the link
    /// targets it holds.
    func publish(_ index: Int, buffer: Int32) {
        let storage = pool.storage(buffer)
        let chunkStart = chunkStarts[index], chunkEnd = chunkStarts[index + 1]
        // Whether no file needs the chunk (every one of them was given back already): its buffer goes back at once.
        var unused = false
        var woken: WaiterQueue<Waiter> = state.withLock { state in
            for (link, substream) in linkSubstreams.enumerated() {
                let start = max(fileStarts[substream], chunkStart), end = min(fileStarts[substream + 1], chunkEnd)
                guard start < end else { continue }
                let source = storage.bytes((start - chunkStart)..<(end - chunkStart))
                let offset = start - fileStarts[substream]
                // A link's target: a few bytes, copied one at a time.
                for index in 0..<source.byteCount {
                    state.captures[link][offset + index] = source.load(fromByteOffset: index, as: UInt8.self)
                }
            }
            if state.users[index] <= 0 {
                state.buffers[index] = -2
                unused = true
            } else {
                state.buffers[index] = buffer
            }
            // Removing none allocates nothing.
            return state.waiters.removeAll { $0.chunk == index }
        }
        if unused { pool.release(buffer, segment: Int(chunkSegments[index])) }
        while let waiter = woken.popFirst() {
            waiter.continuation.resume()
        }
    }

    /// Chunks `range` won't come: `error` for the writers that need them.
    func fail(_ range: Range<Int>, _ error: SevenZipError) {
        var woken: WaiterQueue<Waiter> = state.withLock { state in
            state.failures.append((range, error))
            return state.waiters.removeAll { range.contains($0.chunk) }
        }
        while let waiter = woken.popFirst() {
            waiter.continuation.resume()
        }
    }

    /// The link targets, once every chunk is decoded: `nil` for one whose chunks failed.
    func capture(_ link: Int) -> Result<[UInt8], SevenZipError> {
        state.withLock { state in
            let substream = linkSubstreams[link]
            let start = fileStarts[substream], end = fileStarts[substream + 1]
            for failure in state.failures {
                let first = chunk(containing: start), last = chunk(containing: max(start, end - 1))
                if failure.range.overlaps(first..<(last + 1)) { return .failure(failure.error) }
            }
            return .success(state.captures[link])
        }
    }

    // MARK: The writers' side

    /// Waits for chunk `index`.
    func wait(for index: Int) async -> Chunk {
        while true {
            let ready: Chunk? = state.withLock { state in Self.ready(&state, index) }
            if let ready { return ready }
            await BytesAsync.wait(in: state) { state, continuation -> Void? in
                if Self.ready(&state, index) != nil { return () }
                state.waiters.append(Waiter(chunk: index, continuation: continuation.take()!))
                return nil
            }
        }
    }

    private static func ready(_ state: inout State, _ index: Int) -> Chunk? {
        for failure in state.failures where failure.range.contains(index) {
            return .failed(failure.error)
        }
        let buffer = state.buffers[index]
        return buffer >= 0 ? .buffer(buffer) : nil
    }

    /// Substream `file` has written its part of chunk `index` (and of every chunk before it).
    func release(file: Int, through index: Int) {
        release(file: file, before: index + 1)
    }

    /// Substream `file` is done (written, skipped, or failed): its chunks not given back yet go back.
    func releaseAll(file: Int) {
        let end = fileStarts[file + 1]
        let last = fileStarts[file] < end ? chunk(containing: end - 1) + 1 : 0
        release(file: file, before: last)
    }

    /// Gives back substream `file`'s use of its chunks before `end`, one at a time (each may free a buffer, given back
    /// outside the lock).
    private func release(file: Int, before end: Int) {
        while true {
            let (done, freed, segment): (Bool, Int32, Int32) = state.withLock { state in
                let index = Int(state.nextRelease[file])
                guard index < end else { return (true, -1, 0) }
                state.nextRelease[file] = Int32(index + 1)
                state.users[index] -= 1
                guard state.users[index] == 0, state.buffers[index] >= 0 else { return (false, -1, 0) }
                let buffer = state.buffers[index]
                state.buffers[index] = -2
                return (false, buffer, chunkSegments[index])
            }
            if freed >= 0 { pool.release(freed, segment: Int(segment)) }
            if done { return }
        }
    }
}
