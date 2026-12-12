public import Bytes
import Synchronization

/// Fixed-size buffers that numbered segments, decoded in parallel and consumed in order, reserve in segment order and
/// cycle: memory stays bounded, and the earliest segment not yet consumed always holds its buffers, so a consumer
/// taking segments first to last always makes progress.
///
/// Decoders of a multi-unit stream (NativeRar's solid streams, Native7z's folders and LZMA2 blocks) use one this way:
///
/// ```swift
/// // A worker, for each segment it claims (in increasing order):
/// guard await pool.reserve(segment, count: min(chunks, pool.maximumReservation)) else { return }   // closed
/// defer { pool.finish(segment) }
/// for chunk in 0..<chunks {
///     guard let buffer = await pool.acquire(segment) else { return }   // closed
///     decode(chunk, into: pool.storage(buffer))
///     publish(chunk, buffer)                       // A consumer writes it, then calls `release(buffer, segment:)`.
/// }
/// ```
///
/// - A segment's turn: ``reserve(_:count:)`` grants segments strictly in order (0, 1, 2, …), each once there's room
///   for its whole reservation. A worker that claimed a later segment waits for the earlier ones to reserve first.
/// - Cycling: a reserved segment ``acquire(_:)``s buffers as it fills them, at most its reservation at once, and
///   waits for one of its own to be ``release(_:segment:)``d past that.
/// - ``finish(_:)`` ends a segment's decoding: the buffers it reserved and isn't using go back to the pool, and those
///   still in use go back as they're released.
/// - Buffers are made on first use (a reserved one with none free) and kept for the pool's lifetime: at most
///   ``capacity`` of ``bufferSize`` bytes.
///
/// Waits aren't cancellable: a reservation or a buffer always comes once earlier segments are consumed. To stop
/// waiters (a cancelled extraction, a failed consumer), ``close()`` the pool: every waiter and later call fails at once.
///
/// Its methods run once per buffer filled (NativeRar and Native7z: 4 MiB), so they're out of line: a call is
/// nanoseconds against the milliseconds of decoding a buffer, and the pool's state stays private.
public final class AsyncSegmentBufferPool: Sendable {
    /// The size of every buffer.
    public let bufferSize: Int
    /// The most buffers that exist: the memory bound, in buffers.
    public let capacity: Int
    /// The most buffers one segment reserves (at most ``capacity``): callers reserve their whole output up to this
    /// many, more then cycled.
    public let maximumReservation: Int
    /// The segments: `0..<segments`.
    public let segments: Int
    private let state: Mutex<State>

    private struct Waiter: ~Copyable {
        /// The segment waiting: to reserve (its turn), or for one of its own buffers.
        let segment: Int
        /// Resumed with `retry` (look again) or `closed`.
        let continuation: Continuation<Int, Never>
    }

    // What a wait ends with: a buffer's index (≥ 0), or one of these.
    /// Make a buffer (one is reserved, none is free).
    private static let make = -1
    private static let closed = -2
    /// Woken: look again.
    private static let retry = -3
    private static let granted = -4

    private struct State: ~Copyable {
        var buffers: [RawStorage] = []
        var free: [Int32] = []
        /// Buffers no segment has reserved.
        var unreserved: Int
        /// The next segment allowed to reserve.
        var nextTicket = 0
        /// Per segment: buffers reserved, buffers in use (acquired, not yet released), and whether it's still decoding
        /// (reserved and not finished).
        var reserved: [Int32]
        var inUse: [Int32]
        var decoding: [Bool]
        /// Per segment: whether `reserve` was called for it (a second call, granted or queued, is a caller's mistake).
        var requested: [Bool]
        var closed = false
        var reservationWaiters = WaiterQueue<Waiter>(capacity: 4)
        var bufferWaiters = WaiterQueue<Waiter>(capacity: 4)

        init(segments: Int, capacity: Int) {
            unreserved = capacity
            reserved = [Int32](repeating: 0, count: segments)
            inUse = [Int32](repeating: 0, count: segments)
            decoding = [Bool](repeating: false, count: segments)
            requested = [Bool](repeating: false, count: segments)
        }
    }

    /// - Parameters:
    ///   - segments: The segments: `0..<segments`.
    ///   - bufferSize: The size of each buffer.
    ///   - capacity: The most buffers that exist (at least 1).
    ///   - maximumReservation: The most buffers one segment reserves, 1 through `capacity`.
    public init(segments: Int, bufferSize: Int, capacity: Int, maximumReservation: Int) {
        self.segments = max(segments, 0)
        self.bufferSize = bufferSize
        self.capacity = max(capacity, 1)
        self.maximumReservation = max(1, min(maximumReservation, self.capacity))
        state = Mutex(State(segments: self.segments, capacity: self.capacity))
    }

    /// Buffer `index`, as ``acquire(_:)`` returned it.
    public func storage(_ index: Int32) -> RawStorage {
        state.withLock { $0.buffers[Int(index)] }
    }

    /// Waits for segment `segment`'s turn and room, then reserves `count` buffers for it (at most ``capacity``; 0
    /// takes the turn and reserves nothing).
    ///
    /// Every segment reserves once, in any order across tasks: a later segment waits until every earlier one has
    /// reserved. A segment that has nothing to decode still reserves (0 buffers) and finishes, or later ones wait forever.
    ///
    /// - Returns: `false` if the pool closed.
    /// - Precondition: `segment` is in `0..<segments`, and `reserve` hasn't been called for it before, whether that
    ///   call was granted or still waits (a second one would wait for a turn that has passed, or is taken: forever).
    public nonisolated(nonsending) func reserve(_ segment: Int, count: Int) async -> Bool {
        let count = max(0, min(count, capacity))
        // Checked on the first look only: a waiter woken to look again has requested already.
        var first = true
        while true {
            let outcome = await wait(in: state) { state, continuation -> Int? in
                if first {
                    precondition(segment >= 0 && segment < state.requested.count && !state.requested[segment], "AsyncSegmentBufferPool: segment \(segment) reserved twice, or out of range")
                    state.requested[segment] = true
                    first = false
                }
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

    /// A buffer for segment `segment`'s next chunk: one of its reservation, waiting while all of them are in use.
    ///
    /// - Returns: The buffer's index (``storage(_:)``), or `nil` if the pool closed.
    /// - Precondition: `segment` has reserved at least one buffer and hasn't finished (otherwise no release could ever
    ///   wake the wait).
    public nonisolated(nonsending) func acquire(_ segment: Int) async -> Int32? {
        while true {
            let step = await wait(in: state) { state, continuation -> Int? in
                precondition(segment >= 0 && segment < state.nextTicket && state.decoding[segment] && state.reserved[segment] > 0, "AsyncSegmentBufferPool: segment \(segment) acquires without a reservation, or after finishing")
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
                let buffer = RawStorage(byteCount: bufferSize)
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

    /// Gives back buffer `index`, which segment `segment` acquired (its consumer has used it, or it failed): to the
    /// segment while it's decoding, to the pool after.
    public func release(_ index: Int32, segment: Int) {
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

    /// Segment `segment` has decoded everything: the buffers it reserved and isn't using go back to the pool (those in
    /// use follow as they're released).
    public func finish(_ segment: Int) {
        state.withLock { state in
            state.decoding[segment] = false
            let unused = state.reserved[segment] - state.inUse[segment]
            state.reserved[segment] -= unused
            state.unreserved += Int(unused)
        }
        wakeReservation()
    }

    /// Stops everything: every waiter wakes, and every later ``reserve(_:count:)`` and ``acquire(_:)`` fails at once.
    /// Releases and finishes still count.
    public func close() {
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

    /// Tasks waiting in ``reserve(_:count:)`` and in ``acquire(_:)``: for tests that order calls.
    package var waiting: (reservations: Int, buffers: Int) {
        state.withLock { ($0.reservationWaiters.count, $0.bufferWaiters.count) }
    }

    /// Buffers made so far, and buffers no segment has reserved: for tests.
    package var counts: (made: Int, unreserved: Int) {
        state.withLock { ($0.buffers.count, $0.unreserved) }
    }
}
