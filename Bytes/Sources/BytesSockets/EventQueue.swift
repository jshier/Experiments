public import Darwin

/// Waiting for many things at once: `kqueue`, with changes that go along with the next wait.
///
/// ```swift
/// guard var queue = EventQueue() else { … }
/// queue.watchReading(socket, true)
/// for index in 0..<queue.wait(until: deadline) {
///     switch queue.event(at: index) { … }
/// }
/// ```
@safe
public struct EventQueue: ~Copyable {
    public enum Event: Equatable, Sendable {
        case readable(Int32)
        case writable(Int32)
        /// A signal came to the process.
        case signal(Int32)
        /// Another thread called ``Waker/wake()``.
        case woken
    }

    /// Ends a wait from another thread.
    public struct Waker: Sendable {
        fileprivate let descriptor: Int32

        public func wake() {
            var event = unsafe EventQueue.event(0, EVFILT_USER, 0, UInt32(NOTE_TRIGGER))
            // Unsafe: `kevent` reads one change. Safe: it's given one.
            _ = unsafe kevent(descriptor, &event, 1, nil, 0, nil)
        }
    }

    private let descriptor: Int32
    private var changes: [kevent] = unsafe []
    private var events: [kevent]

    public var waker: Waker { Waker(descriptor: descriptor) }
    /// Readable while there are events, for whoever waits with `poll` or another queue.
    public var pollDescriptor: Int32 { descriptor }

    /// `nil` with `errno`: when the process has no descriptor left.
    ///
    /// - Parameter eventCapacity: The most events one wait gives.
    public init?(eventCapacity: Int = 64) {
        // (Not in `descriptor` until all is well: `deinit` would close what isn't one, and `errno` would tell of that.)
        let queue = kqueue()
        guard queue >= 0 else { return nil }
        // At once, not with the first wait: a wake before that would find nothing to wake, and be lost.
        var event = unsafe Self.event(0, EVFILT_USER, EV_ADD | EV_CLEAR)
        // Unsafe: `kevent` reads one change. Safe: it's given one.
        guard unsafe kevent(queue, &event, 1, nil, 0, nil) == 0 else {
            let error = errno
            close(queue)
            errno = error
            return nil
        }
        descriptor = queue
        unsafe events = Array(repeating: Self.event(0, 0, 0), count: eventCapacity)
    }

    deinit { close(descriptor) }

    private static func event(_ identifier: UInt, _ filter: Int32, _ flags: Int32, _ filterFlags: UInt32 = 0) -> kevent {
        unsafe kevent(ident: identifier, filter: Int16(filter), flags: UInt16(flags), fflags: filterFlags, data: 0, udata: nil)
    }

    /// Whether to say when `descriptor` has something to read, or has ended, for as long as that's so. A closed one is forgotten by itself.
    public mutating func watchReading(_ descriptor: Int32, _ isWatched: Bool) {
        unsafe changes.append(Self.event(UInt(descriptor), EVFILT_READ, isWatched ? EV_ADD : EV_DELETE))
    }

    /// Whether to say so only once that many bytes are there; 1 for any.
    public mutating func watchReading(_ descriptor: Int32, atLeast byteCount: Int) {
        var event = unsafe Self.event(UInt(descriptor), EVFILT_READ, EV_ADD, UInt32(NOTE_LOWAT))
        unsafe event.data = byteCount
        unsafe changes.append(event)
    }

    /// The same as ``watchReading(_:_:)``, once.
    public mutating func watchReadingOnce(_ descriptor: Int32) { unsafe changes.append(Self.event(UInt(descriptor), EVFILT_READ, EV_ADD | EV_ONESHOT)) }

    public mutating func watchWriting(_ descriptor: Int32, _ isWatched: Bool) {
        unsafe changes.append(Self.event(UInt(descriptor), EVFILT_WRITE, isWatched ? EV_ADD : EV_DELETE))
    }

    /// Says when `signal` comes, from now on, whose own action is taken away.
    ///
    /// - Parameter interruptsCalls: Whether it ends calls that block (`EINTR`): a write to somebody who has stopped reading would go on for ever.
    public mutating func watchSignal(_ signal: Int32, interruptsCalls: Bool = false) {
        // At once, not with the first wait, and before its action goes: one that comes between would be lost.
        var event = unsafe Self.event(UInt(signal), EVFILT_SIGNAL, EV_ADD)
        // Unsafe: `kevent` reads one change. Safe: it's given one.
        _ = unsafe kevent(descriptor, &event, 1, nil, 0, nil)
        guard interruptsCalls else {
            _ = Darwin.signal(signal, SIG_IGN)
            return
        }
        // (Without `SA_RESTART`.) Unsafe: a structure with a function. Safe: the function does nothing, which any thread can do at any time.
        var action = sigaction()
        unsafe action.__sigaction_u.__sa_handler = { _ in }
        _ = unsafe sigaction(signal, &action, nil)
    }

    /// The same, once.
    public mutating func watchWritingOnce(_ descriptor: Int32) { unsafe changes.append(Self.event(UInt(descriptor), EVFILT_WRITE, EV_ADD | EV_ONESHOT)) }

    /// Takes back what hasn't been told yet about a descriptor that's being closed.
    public mutating func forget(_ descriptor: Int32) {
        unsafe changes.removeAll { unsafe $0.ident == UInt(descriptor) && ($0.filter == Int16(EVFILT_READ) || $0.filter == Int16(EVFILT_WRITE)) }
    }

    /// Watches a descriptor no longer, from now on: for one that stays open, and may be somebody else's next. (Closing one does as much.)
    ///
    /// Events of the last wait are still there, and may name it.
    public mutating func release(_ descriptor: Int32) {
        forget(descriptor)
        // (A call each: the first that isn't watched would end one for both.)
        for filter in [EVFILT_READ, EVFILT_WRITE] {
            var event = unsafe Self.event(UInt(descriptor), filter, EV_DELETE)
            // Unsafe: `kevent` reads one change. Safe: it's given one.
            _ = unsafe kevent(self.descriptor, &event, 1, nil, 0, nil)
        }
    }

    /// Waits for events until `deadline`.
    ///
    /// - Returns: How many ``event(at:)`` has.
    public mutating func wait(until deadline: Deadline) -> Int {
        var time = timespec()
        if !deadline.isNone {
            let current = now(), left = deadline.time > current ? deadline.time - current : 0
            // (A day at most: `kevent` refuses times it can't add.)
            time = timespec(tv_sec: Int(min(left / 1_000_000_000, 86400)), tv_nsec: Int(left % 1_000_000_000))
        }
        // Unsafe: `kevent` reads the changes, writes the events, and reads the time. Safe: each comes with its count, and all of them stay for
        // the call. A change that can't be made is an event that says so.
        let count = unsafe changes.withUnsafeBufferPointer { changes in
            unsafe events.withUnsafeMutableBufferPointer { events in
                withUnsafePointer(to: &time) { time in
                    unsafe kevent(descriptor, changes.baseAddress, Int32(changes.count), events.baseAddress, Int32(events.count), deadline.isNone ? nil : time)
                }
            }
        }
        // (Interrupted, it has made them all the same.)
        unsafe changes.removeAll(keepingCapacity: true)
        return max(Int(count), 0)
    }

    /// One of the last wait's events; `nil` for the end of something that wasn't watched.
    public func event(at index: Int) -> Event? {
        let event = unsafe events[index]
        if unsafe event.flags & UInt16(EV_ERROR) != 0 {
            // What can't be watched is read, and says itself what's wrong.
            return unsafe event.data != Int(ENOENT) && event.filter == Int16(EVFILT_READ) ? .readable(Int32(event.ident)) : nil
        }
        return switch unsafe Int32(event.filter) {
        case EVFILT_READ: unsafe .readable(Int32(event.ident))
        case EVFILT_WRITE: unsafe .writable(Int32(event.ident))
        case EVFILT_SIGNAL: unsafe .signal(Int32(event.ident))
        default: .woken
        }
    }
}
