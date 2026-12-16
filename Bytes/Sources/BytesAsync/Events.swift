public import Synchronization

// The pieces of waiting that drivers kept writing by hand: a waiter keyed by what it waits for, waking a queue of them,
// the check-then-park loop that guards against a lost wakeup, a value set once that many await, and the first of
// several failures.

/// A suspended task's continuation with the index it waits for (a chunk, a job, a segment): what a ``WaiterQueue``
/// holds when a publish wakes only the waiters for what it published (`removeAll { $0.key == index }`).
@frozen
public struct KeyedWaiter<Value>: ~Copyable {
    /// What the task waits for.
    public let key: Int
    /// The task's continuation.
    public let continuation: Continuation<Value, Never>

    /// A waiter for `key`.
    ///
    /// - Parameters:
    ///   - key: What the task waits for.
    ///   - continuation: The task's continuation, from ``wait(in:_:)``.
    @export(implementation)
    public init(key: Int, continuation: consuming Continuation<Value, Never>) {
        self.key = key
        self.continuation = continuation
    }
}

extension KeyedWaiter: Sendable where Value: Sendable {}

public extension WaiterQueue where Element: ~Copyable {
    /// Hands every element to `body`, oldest first, and leaves nothing: to resume waiters taken out of a lock, outside it.
    ///
    /// - Parameter body: Gets each element (and must resume what it holds).
    @export(implementation)
    consuming func drain(_ body: (consuming Element) -> Void) {
        while let element = popFirst() {
            body(element)
        }
    }

    /// Resumes every waiting continuation with `value`, oldest first.
    ///
    /// ```swift
    /// let woken = state.withLock { $0.waiters.removeAll() }
    /// woken.resumeAll(returning: nil)
    /// ```
    ///
    /// - Parameter value: What each task is resumed with.
    @export(implementation)
    consuming func resumeAll<Value: Sendable>(returning value: Value) where Element == Continuation<Value, Never> {
        while let continuation = popFirst() {
            continuation.resume(returning: value)
        }
    }

    /// Resumes every waiting continuation, oldest first.
    @export(implementation)
    consuming func resumeAll() where Element == Continuation<Void, Never> {
        resumeAll(returning: ())
    }

    /// Resumes every keyed waiter with `value`, oldest first.
    ///
    /// ```swift
    /// let woken = state.withLock { $0.waiters.removeAll { $0.key == index } }
    /// woken.resumeAll()
    /// ```
    ///
    /// - Parameter value: What each task is resumed with.
    @export(implementation)
    consuming func resumeAll<Value: Sendable>(returning value: Value) where Element == KeyedWaiter<Value> {
        while let waiter = popFirst() {
            waiter.continuation.resume(returning: value)
        }
    }

    /// Resumes every keyed waiter, oldest first.
    @export(implementation)
    consuming func resumeAll() where Element == KeyedWaiter<Void> {
        resumeAll(returning: ())
    }
}

/// Suspends until `ready` returns a value: checks under `mutex` without suspending, then (when there's nothing yet) checks
/// again in the critical section that parks the task, so a wake between the two isn't lost; after a resume, checks again.
///
/// ```swift
/// let chunk = await wait(in: state) { state, _ in
///     state.chunks[index]
/// } park: { state, continuation in
///     state.waiters.append(KeyedWaiter(key: index, continuation: continuation))
/// }
/// ```
///
/// The waker resumes parked tasks (``WaiterQueue/resumeAll()``) after changing the state `ready` reads, under the
/// same lock. A resume isn't an answer: the task asks `ready` again, so a waker may wake more tasks than it served.
///
/// - Parameters:
///   - mutex: The lock and state.
///   - ready: Under the lock, the value if it's there (`nil` to wait); its `Bool` is `true` when it's the check made
///     before parking (to count lookups once per attempt). The recheck's value is discarded and asked for again, so
///     `ready` mustn't consume what it finds.
///   - park: Under the lock, stores the continuation where the waker will find it.
/// - Returns: `ready`'s value.
@export(implementation)
public nonisolated(nonsending) func wait<R, State: ~Copyable>(
    in mutex: borrowing Mutex<State>,
    until ready: (inout sending State, _ isRecheck: Bool) -> sending R?,
    park: (inout sending State, consuming Continuation<Void, Never>) -> Void
) async -> R {
    while true {
        if let value = mutex.withLock({ state in ready(&state, false) }) {
            return value
        }
        await wait(in: mutex) { state, continuation -> Void? in
            if ready(&state, true) != nil { return () }
            park(&state, continuation.take()!)
            return nil
        }
    }
}

/// A value set once and awaited by any number of tasks: a removal finished, a decision made. Waiters queue in a
/// ``WaiterQueue`` (nothing allocated per wait) and are resumed outside the lock when the value is set; a task arriving
/// after gets it at once. Waits aren't cancellable, as BytesAsync's others: the side that sets it always comes.
public final class AsyncEvent<Value: Sendable>: Sendable {
    @usableFromInline
    struct State: ~Copyable {
        @usableFromInline var value: Value?
        @usableFromInline var waiters = WaiterQueue<Continuation<Value, Never>>()

        @inlinable
        init() { value = nil }
    }

    @export(implementation) let state: Mutex<State>

    /// An event not yet set.
    @export(implementation)
    public init() {
        state = Mutex(State())
    }

    /// Sets the value and resumes every waiting task with it; the first call wins.
    ///
    /// - Parameter value: The value.
    /// - Returns: `false` (and nothing changed) if it was already set.
    @export(implementation) @discardableResult
    public func set(_ value: Value) -> Bool {
        var woken: WaiterQueue<Continuation<Value, Never>>? = state.withLock { state in
            guard state.value == nil else { return nil }
            state.value = value
            return state.waiters.removeAll()
        }
        guard let waiters = woken.take() else { return false }
        waiters.resumeAll(returning: value)
        return true
    }

    /// The value, once set: at once if it is, else when ``set(_:)`` is called.
    @export(implementation)
    public var value: Value {
        get async {
            if let value = state.withLock({ $0.value }) { return value }
            return await BytesAsync.wait(in: state) { state, continuation in
                if let value = state.value { return value }
                state.waiters.append(continuation.take()!)
                return nil
            }
        }
    }

    /// The value if it's been set, without waiting.
    @export(implementation)
    public var currentValue: Value? {
        state.withLock { $0.value }
    }
}

public extension AsyncEvent where Value == Void {
    /// Sets the event and resumes every waiting task; the first call wins.
    ///
    /// - Returns: `false` if it was already set.
    @export(implementation) @discardableResult
    func set() -> Bool { set(()) }

    /// Whether the event has been set.
    @export(implementation)
    var isSet: Bool { currentValue != nil }
}

/// The first of several failures, kept for whoever reports: workers record theirs, and only the first stays.
public final class FirstFailure<Failure: Error>: Sendable {
    @export(implementation) let stored: Mutex<Failure?>

    /// No failure yet.
    @export(implementation)
    public init() {
        stored = Mutex(nil)
    }

    /// Records `failure` unless one was recorded before.
    ///
    /// - Parameter failure: The failure.
    /// - Returns: Whether it's the one kept (the first).
    @export(implementation) @discardableResult
    public func record(_ failure: Failure) -> Bool {
        stored.withLock { stored in
            guard stored == nil else { return false }
            stored = failure
            return true
        }
    }

    /// The first failure recorded, or `nil`.
    @export(implementation)
    public var failure: Failure? {
        stored.withLock { $0 }
    }
}
