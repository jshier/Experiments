public import Synchronization

// How BytesAsync's primitives, BytesSockets, and their clients make a task wait. Every wait suspends the task on a continuation
// (the standard library's noncopyable `Continuation<T, Never>`) that another task resumes, outside the lock that queued
// it, exactly once:
//
// - A synchronous fast path under the lock: take what's there and return without suspending.
// - No lost wakeups: the slow path stores its continuation in the same critical section that checks again
//   (``wait(in:_:)``), and the side that would wake it looks for a waiter under the same lock.
// - Resume outside the lock: a waiter leaves the lock as a value (a `Continuation?`, or a ``WaiterQueue`` of them).
// - Leave a noncopyable optional by unwrapping it (`if let x = consume y { x.resume() }`), not by optional chaining a
//   consuming call through a field (`y?.continuation.resume()`), and don't `take()` a doubly optional one in an async
//   function: Swift 6.4 calls the first a "copy of noncopyable typed value" compiler bug and crashed in IRGen on the
//   second. Return a small `~Copyable` enum from the lock and `switch` on the call instead.
//
// "Exactly once" is checked in every build: a continuation is noncopyable and `resume` consumes it, so a second resume
// doesn't compile, and one dropped without a resume traps ("Continuation was deinitialized without being resumed"). (Until
// 2026-11-25 BytesAsync had its own `Continuation`: a `CheckedContinuation` in debug builds, an unchecked one in release,
// where a lost continuation hung its task.) Nothing is allocated per wait.

/// Suspends the calling task until it's resumed, deciding under `mutex` whether it must wait at all: `decide` gets the
/// state and the task's continuation, and either keeps the continuation (takes it out of the optional, to store
/// where exactly one resume will find it) and returns `nil`, or leaves it and returns the value to resume with now.
///
/// ```swift
/// await wait(in: state) { state, continuation in
///     if state.available > 0 { state.available -= 1; return () }   // Free after all: no wait.
///     state.waiters.append(continuation.take()!)
///     return nil
/// }
/// ```
///
/// The one place a continuation goes into a lock: a closure can't consume a parameter it captures, so the continuation
/// reaches `decide` in an optional, and a path that neither keeps it nor answers traps here, with that message, rather
/// than as a dropped continuation.
///
/// - Parameters:
///   - mutex: The lock and state the wait depends on: the same lock under which a resume finds the stored continuation.
///   - decide: Runs once, under `mutex`, before the task suspends.
/// - Returns: The value the task is resumed with.
@export(implementation)
public nonisolated(nonsending) func wait<Value, State: ~Copyable>(
    in mutex: borrowing Mutex<State>, _ decide: (inout sending State, inout Continuation<Value, Never>?) -> Value?
) async -> Value {
    await withContinuation(of: Value.self) { continuation in
        var held = Optional(consume continuation)
        let now: Value? = mutex.withLock { state in decide(&state, &held) }
        if let continuation = held.take() {
            guard let now else { preconditionFailure("wait(in:): the continuation was neither kept nor answered") }
            continuation.resume(returning: now)
        } else {
            precondition(now == nil, "wait(in:): the continuation was kept and answered")
        }
    }
}

/// Suspended tasks' continuations (and what they carry), first in, first out. The oldest waits in a slot of its own,
/// the rest in a ring made the first time two wait at once, with the capacity `init` reserved (it doubles only past
/// it): a queue that never holds two allocates nothing, and a steady state allocates nothing. Noncopyable, as its
/// elements may be.
///
/// Not synchronized: state inside its owner's lock (so the ring's one malloc, when it's made, happens under that lock).
@frozen
public struct WaiterQueue<Element: ~Copyable>: ~Copyable {
    /// The oldest element, while `_count > ringCount`. Only an append to an empty queue fills it, so it's older than
    /// everything in the ring.
    @export(implementation) var first: Element?
    /// The ring behind `first`: `head..<head + ringCount`, wrapping, holds the elements; the other slots are `nil`.
    /// No storage until it's first needed.
    @export(implementation) var slots: UniqueArray<Element?>
    @export(implementation) var head = 0
    @export(implementation) var ringCount = 0
    /// The elements: the ring's, plus `first`'s.
    @export(implementation) var _count = 0
    /// The ring's capacity when it's made.
    @export(implementation) var reserved: Int

    /// A queue with room for `capacity` elements before it grows. Allocates nothing: the room is made when two
    /// elements first wait at once.
    @export(implementation)
    public init(capacity: Int) {
        first = nil
        slots = UniqueArray()
        reserved = max(1, capacity)
    }

    /// An empty queue for results (what ``removeAll()`` returns when nothing waits), or for one who mostly waits alone.
    @export(implementation)
    public init() {
        self.init(capacity: 1)
    }

    /// The elements waiting.
    @export(implementation)
    public var count: Int { _count }

    /// Whether nothing waits.
    @export(implementation)
    public var isEmpty: Bool { _count == 0 }

    /// The ring's slots: 0 until two elements first wait at once (for tests of when it allocates).
    package var ringCapacity: Int { slots.count }

    /// The ring's slot `offset` places after its head, wrapped by a compare (no division).
    @export(implementation) @inline(__always)
    func slot(_ offset: Int) -> Int {
        let index = head &+ offset
        return index >= slots.count ? index &- slots.count : index
    }

    /// Adds `element` at the end.
    @export(implementation)
    public mutating func append(_ element: consuming Element) {
        if _count == 0 {
            first = consume element
        } else {
            if ringCount == slots.count { grow() }
            slots[slot(ringCount)] = consume element
            ringCount &+= 1
        }
        _count &+= 1
    }

    /// The ring is full (or not made yet): the elements moved, oldest first, into a ring of the reserved capacity, or
    /// twice as large as the last.
    @usableFromInline
    mutating func grow() {
        let old = slots.count
        let capacity = old == 0 ? max(1, reserved) : old &* 2
        var grown = UniqueArray<Element?>(capacity: capacity)
        for offset in 0..<ringCount {
            grown.append(slots[slot(offset)].take())
        }
        for _ in ringCount..<capacity {
            grown.append(nil)
        }
        slots = grown
        head = 0
    }

    /// Removes and returns the oldest element, or `nil` if there's none.
    @export(implementation)
    public mutating func popFirst() -> Element? {
        // Empty first: the commonest answer (a release with nobody waiting) is one compare, as before the own slot.
        guard _count > 0 else { return nil }
        if _count != ringCount {
            _count &-= 1
            return first.take()
        }
        let element = slots[head].take()
        head &+= 1
        if head == slots.count { head = 0 }
        ringCount &-= 1
        _count &-= 1
        return element
    }

    /// Removes and returns the oldest element matching `predicate`, keeping the others in order.
    @export(implementation)
    public mutating func removeFirst(where predicate: (borrowing Element) -> Bool) -> Element? {
        if _count != ringCount {
            let matched = switch first {
            case let .some(element): predicate(element)
            case .none: false
            }
            if matched {
                _count &-= 1
                return first.take()
            }
        }
        var found = -1
        for offset in 0..<ringCount {
            let matched = switch slots[slot(offset)] {
            case let .some(element): predicate(element)
            case .none: false
            }
            if matched {
                found = offset
                break
            }
        }
        guard found >= 0 else { return nil }
        let element = slots[slot(found)].take()
        // The later elements move up one, in order.
        for offset in found..<(ringCount &- 1) {
            slots[slot(offset)] = slots[slot(offset &+ 1)].take()
        }
        ringCount &-= 1
        _count &-= 1
        return element
    }

    /// Removes every element matching `predicate` (called once per element), to resume outside the lock: those in a
    /// queue of their own, oldest first, and the others kept in order. One match allocates nothing (it's the result's
    /// own slot); more allocate the result's ring once, sized for every element from the second match on.
    @export(implementation)
    public mutating func removeAll(where predicate: (borrowing Element) -> Bool) -> WaiterQueue<Element> {
        var removed = WaiterQueue()
        if _count != ringCount {
            let matched = switch first {
            case let .some(element): predicate(element)
            case .none: false
            }
            if matched {
                removed.append(first.take()!)
                _count &-= 1
            }
        }
        var kept = 0
        for offset in 0..<ringCount {
            let matched = switch slots[slot(offset)] {
            case let .some(element): predicate(element)
            case .none: false
            }
            if matched {
                // The second match makes the result's ring: room for every element left, so it's made once.
                if removed._count == 1 { removed.reserved = ringCount &- offset }
                removed.append(slots[slot(offset)].take()!)
            } else {
                // Moves up over the removed ones; the slots past the kept ones end empty.
                if kept != offset { slots[slot(kept)] = slots[slot(offset)].take() }
                kept &+= 1
            }
        }
        _count &-= ringCount &- kept
        ringCount = kept
        return removed
    }

    /// Removes everything, to resume outside the lock: the elements in a queue of their own, oldest first, and this
    /// queue empty. Allocates nothing: one element moves to the result's own slot, more take this queue's ring with
    /// them (this queue makes a ring of the same capacity again if two wait at once later; after a close, none do).
    @export(implementation)
    public mutating func removeAll() -> WaiterQueue<Element> {
        var all = WaiterQueue(capacity: max(reserved, slots.count))
        if _count <= 1 {
            if let only = popFirst() { all.append(only) }
            return all
        }
        swap(&self, &all)
        return all
    }
}

/// Sendable when its elements are (continuations are): waiters taken out of a lock (``WaiterQueue/removeAll()``) are
/// returned from it, which other compilers' region checks accept only for a `Sendable` result.
extension WaiterQueue: Sendable where Element: Sendable & ~Copyable {}
