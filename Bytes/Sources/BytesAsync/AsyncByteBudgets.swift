import Synchronization

// Byte budgets: memory that tasks take a share of before they use it (a decoder's window, a writer's buffers) and give
// back after, granted strictly in order so that the earliest request is never starved by later, smaller ones. Two
// orders, two types: `AsyncOrderedByteBudget` grants numbered tickets in number order (work that is consumed in that
// order, alongside an `AsyncSegmentBufferPool`), `AsyncByteBudget` grants callers in arrival order. Both share the
// state below, behind one lock each.

/// Bytes granted to numbered requests (tickets 0, 1, 2, …) strictly in ticket order, each once there's room: the
/// earliest ticket not yet granted always goes first, so work consumed in ticket order makes progress however the
/// requests arrive.
///
/// ```swift
/// // A worker, for each stream it claims (in increasing order):
/// guard stream.needsWindow else { budget.pass(stream.index); continue }
/// guard await budget.acquire(stream.index, bytes: stream.window) else { return }   // closed
/// defer { budget.release(stream.window) }
/// ```
///
/// Every ticket is used once: ``acquire(_:bytes:)``, or ``pass(_:)`` for one that needs nothing (or gives up), which may
/// come before its turn. A request larger than ``capacity`` is granted alone, when nothing else is held. Waits aren't
/// cancellable: to stop waiters, ``close()`` the budget (every waiter and later call fails at once).
///
/// Its methods run once per request (a stream or a folder), so they're out of line, and its state private.
public final class AsyncOrderedByteBudget: Sendable {
    /// The bytes granted at once, at most (unless one request is larger: then it alone).
    public let capacity: Int
    private let state: Mutex<_ByteBudgetState>

    /// - Parameter capacity: The bytes granted at once (at least 1).
    public init(capacity: Int) {
        self.capacity = max(capacity, 1)
        state = Mutex(_ByteBudgetState(capacity: self.capacity))
    }

    /// Waits for ticket `ticket`'s turn and `bytes` of room, then takes them. Pair it with ``release(_:)``.
    ///
    /// - Returns: `false` if the budget closed (nothing taken).
    /// - Precondition: `ticket` isn't negative, hasn't been acquired or passed, and isn't waiting in another
    ///   `acquire` (its turn would have passed or be taken: the wait would never end).
    public nonisolated(nonsending) func acquire(_ ticket: Int, bytes: Int) async -> Bool {
        let granted = await wait(in: state) { state, continuation -> Bool? in
            state.checkUnused(ticket, "AsyncOrderedByteBudget: ticket \(ticket) acquired")
            return state.grantOrQueue(ticket, bytes: max(bytes, 0), &continuation)
        }
        if granted { _ByteBudgetState.wake(state) }
        return granted
    }

    /// Gives ticket `ticket` up (its request needs nothing), without waiting for its turn: later tickets go ahead of it.
    ///
    /// - Precondition: `ticket` isn't negative, hasn't been acquired or passed, and isn't waiting in ``acquire(_:bytes:)``.
    public func pass(_ ticket: Int) {
        state.withLock { state in
            state.checkUnused(ticket, "AsyncOrderedByteBudget: ticket \(ticket) passed")
            if ticket == state.nextTicket {
                state.advance()
            } else {
                state.passed.insert(ticket)
            }
        }
        _ByteBudgetState.wake(state)
    }

    /// Takes `bytes` at once if they're free, outside ticket order, or takes nothing: for a holder that finds, while it
    /// holds its share, that it needs more, and that has another way on if refused. Pair it with ``release(_:)``.
    ///
    /// It never waits, so it puts no wait into any cycle, and it never delays a grant owed by order: it's refused while
    /// the ticket whose turn it is waits for room (the room is that ticket's first), when the bytes don't fit in what's
    /// free (never granted past ``capacity``, not even alone), and once the budget is closed. A ticket arriving later
    /// waits for these bytes as for any holder's, so the taker must release them without waiting on later tickets.
    ///
    /// - Returns: Whether the bytes were taken.
    public func tryAcquire(bytes: Int) -> Bool {
        state.withLock { state in
            let bytes = max(bytes, 0)
            guard !state.closed, bytes <= state.available, !state.queued.contains(state.nextTicket) else { return false }
            state.available -= bytes
            state.largestHeld = max(state.largestHeld, state.capacity - state.available)
            return true
        }
    }

    /// Gives back `bytes` an ``acquire(_:bytes:)`` or a ``tryAcquire(bytes:)`` took.
    public func release(_ bytes: Int) {
        _ByteBudgetState.release(bytes, state)
    }

    /// Stops granting: every waiter gets `false`, and so does every later ``acquire(_:bytes:)``. Releases still count.
    public func close() {
        _ByteBudgetState.close(state)
    }

    /// The most bytes granted at once since the budget was made (a request over ``capacity`` counts as its size).
    public var largestHeld: Int {
        state.withLock { $0.largestHeld }
    }

    /// Tasks waiting in ``acquire(_:bytes:)``: for tests that order calls.
    package var waiting: Int {
        state.withLock { $0.waiters.count }
    }
}

/// Bytes granted to requests in their arrival order, each once there's room: a large request isn't overtaken by
/// later, smaller ones.
///
/// ```swift
/// guard await windows.acquire(bytes: window) else { throw .cancelled }   // closed
/// defer { windows.release(window) }
/// ```
///
/// A request larger than ``capacity`` is granted alone, when nothing else is held. Waits aren't cancellable: to stop
/// waiters, ``close()`` the budget (every waiter and later call fails at once). For requests with an order of their own
/// (numbered work consumed in that order), use ``AsyncOrderedByteBudget``.
///
/// Its methods run once per request, so they're out of line, and its state private.
public final class AsyncByteBudget: Sendable {
    /// The bytes granted at once, at most (unless one request is larger: then it alone).
    public let capacity: Int
    private let state: Mutex<_ByteBudgetState>

    /// - Parameter capacity: The bytes granted at once (at least 1).
    public init(capacity: Int) {
        self.capacity = max(capacity, 1)
        state = Mutex(_ByteBudgetState(capacity: self.capacity))
    }

    /// Waits for `bytes` of room, after every earlier caller of this method, then takes them. Pair it with
    /// ``release(_:)``.
    ///
    /// - Returns: `false` if the budget closed (nothing taken).
    public nonisolated(nonsending) func acquire(bytes: Int) async -> Bool {
        let granted = await wait(in: state) { state, continuation -> Bool? in
            // A closed budget issues no ticket: it never advances again.
            if state.closed { return false }
            let ticket = state.issued
            state.issued += 1
            return state.grantOrQueue(ticket, bytes: max(bytes, 0), &continuation)
        }
        if granted { _ByteBudgetState.wake(state) }
        return granted
    }

    /// Gives back `bytes` an ``acquire(bytes:)`` took.
    public func release(_ bytes: Int) {
        _ByteBudgetState.release(bytes, state)
    }

    /// Stops granting: every waiter gets `false`, and so does every later ``acquire(bytes:)``. Releases still count.
    public func close() {
        _ByteBudgetState.close(state)
    }

    /// The most bytes granted at once since the budget was made (a request over ``capacity`` counts as its size).
    public var largestHeld: Int {
        state.withLock { $0.largestHeld }
    }

    /// Tasks waiting in ``acquire(bytes:)``: for tests that order calls.
    package var waiting: Int {
        state.withLock { $0.waiters.count }
    }
}

/// What both budgets keep under their lock: room, the next ticket to grant, and the requests waiting for their turn.
struct _ByteBudgetState: ~Copyable {
    struct Waiter: ~Copyable {
        let ticket: Int
        let bytes: Int
        let continuation: Continuation<Bool, Never>
    }

    let capacity: Int
    var available: Int
    /// The next ticket granted.
    var nextTicket = 0
    /// The next ticket ``AsyncByteBudget`` issues (its callers in arrival order).
    var issued = 0
    /// Tickets given up before their turn.
    var passed: Set<Int> = []
    /// Tickets waiting in `waiters`.
    var queued: Set<Int> = []
    var closed = false
    var largestHeld = 0
    var waiters = WaiterQueue<Waiter>(capacity: 4)

    init(capacity: Int) {
        self.capacity = capacity
        available = capacity
    }

    /// Traps for a ticket already granted, passed, or waiting: its turn is behind or taken, so a wait for it would
    /// never end.
    func checkUnused(_ ticket: Int, _ message: @autoclosure () -> String) {
        precondition(ticket >= nextTicket && !passed.contains(ticket) && !queued.contains(ticket), "\(message()) twice, or after its turn (the next is \(nextTicket))")
    }

    /// Whether `bytes` fit now: in the room left, or alone (a request larger than the whole budget, when nothing is held).
    func fits(_ bytes: Int) -> Bool {
        bytes <= available || (bytes > capacity && available == capacity)
    }

    /// Grants `ticket` now if it's its turn and it fits (`true`), answers a closed budget (`false`), or keeps the
    /// continuation to wait (`nil`).
    mutating func grantOrQueue(_ ticket: Int, bytes: Int, _ continuation: inout Continuation<Bool, Never>?) -> Bool? {
        if closed { return false }
        if nextTicket == ticket, fits(bytes) {
            take(bytes)
            return true
        }
        queued.insert(ticket)
        waiters.append(Waiter(ticket: ticket, bytes: bytes, continuation: continuation.take()!))
        return nil
    }

    /// Grants the ticket whose turn it is.
    mutating func take(_ bytes: Int) {
        available -= bytes
        largestHeld = max(largestHeld, capacity - available)
        advance()
    }

    mutating func advance() {
        nextTicket += 1
        while passed.remove(nextTicket) != nil {
            nextTicket += 1
        }
    }

    /// Grants the waiting tickets whose turn it is and that fit, in order, resuming each outside the lock.
    static func wake(_ state: borrowing Mutex<Self>) {
        while true {
            let woken: Continuation<Bool, Never>? = state.withLock { state in
                let ticket = state.nextTicket
                guard let waiter = state.waiters.removeFirst(where: { $0.ticket == ticket }) else { return nil }
                guard state.fits(waiter.bytes) else {
                    state.waiters.append(waiter)
                    return nil
                }
                state.queued.remove(ticket)
                state.take(waiter.bytes)
                return waiter.continuation
            }
            guard let woken else { return }
            woken.resume(returning: true)
        }
    }

    static func release(_ bytes: Int, _ state: borrowing Mutex<Self>) {
        guard bytes > 0 else { return }
        state.withLock { $0.available += bytes }
        wake(state)
    }

    static func close(_ state: borrowing Mutex<Self>) {
        var waiters = state.withLock { state in
            state.closed = true
            state.queued.removeAll()
            return state.waiters.removeAll()
        }
        while let waiter = waiters.popFirst() {
            waiter.continuation.resume(returning: false)
        }
    }
}
