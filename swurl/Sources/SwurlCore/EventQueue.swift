internal import Darwin

/// What a ``ParallelClient`` waits on: `kqueue`, with changes that go along with the next wait.
@safe
package struct EventQueue: ~Copyable {
    package enum Event {
        case readable(Int32)
        case writable(Int32)
        /// Another thread called ``Waker/wake()``.
        case woken
    }

    /// Ends a wait from another thread.
    package struct Waker: Sendable {
        fileprivate let descriptor: Int32

        package func wake() {
            var event = unsafe EventQueue.event(0, EVFILT_USER, 0, UInt32(NOTE_TRIGGER))
            // Unsafe: `kevent` reads one change. Safe: it's given one.
            _ = unsafe kevent(descriptor, &event, 1, nil, 0, nil)
        }
    }

    private let descriptor: Int32
    private var changes: [kevent] = unsafe []
    private var events: [kevent]

    package var waker: Waker { Waker(descriptor: descriptor) }

    /// `nil` when the process has no descriptor left.
    package init?() {
        descriptor = kqueue()
        unsafe events = Array(repeating: Self.event(0, 0, 0), count: 64)
        guard descriptor >= 0 else { return nil }
        // At once, not with the first wait: a wake before that would find nothing to wake, and be lost.
        var event = unsafe Self.event(0, EVFILT_USER, EV_ADD | EV_CLEAR)
        // Unsafe: `kevent` reads one change. Safe: it's given one.
        guard unsafe kevent(descriptor, &event, 1, nil, 0, nil) == 0 else { return nil }
    }

    deinit { close(descriptor) }

    private static func event(_ identifier: UInt, _ filter: Int32, _ flags: Int32, _ filterFlags: UInt32 = 0) -> kevent {
        unsafe kevent(ident: identifier, filter: Int16(filter), flags: UInt16(flags), fflags: filterFlags, data: 0, udata: nil)
    }

    /// Whether to say when `descriptor` has something to read, or has ended, for as long as that's so. A closed one is forgotten by itself.
    mutating func watchReading(_ descriptor: Int32, _ isWatched: Bool) {
        unsafe changes.append(Self.event(UInt(descriptor), EVFILT_READ, isWatched ? EV_ADD : EV_DELETE))
    }

    /// Whether to say so only once that many bytes are there; 1 for any.
    mutating func watchReading(_ descriptor: Int32, atLeast byteCount: Int) {
        var event = unsafe Self.event(UInt(descriptor), EVFILT_READ, EV_ADD, UInt32(NOTE_LOWAT))
        unsafe event.data = byteCount
        unsafe changes.append(event)
    }

    /// The same, once.
    mutating func watchReadingOnce(_ descriptor: Int32) { unsafe changes.append(Self.event(UInt(descriptor), EVFILT_READ, EV_ADD | EV_ONESHOT)) }

    mutating func watchWriting(_ descriptor: Int32, _ isWatched: Bool) {
        unsafe changes.append(Self.event(UInt(descriptor), EVFILT_WRITE, isWatched ? EV_ADD : EV_DELETE))
    }

    /// Takes back what hasn't been told yet about a descriptor that's being closed.
    mutating func forget(_ descriptor: Int32) { unsafe changes.removeAll { unsafe $0.ident == UInt(descriptor) && $0.filter != Int16(EVFILT_USER) } }

    /// Waits for events until `deadline`.
    ///
    /// - Returns: How many ``event(at:)`` has.
    package mutating func wait(until deadline: Deadline) -> Int {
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
    package func event(at index: Int) -> Event? {
        let event = unsafe events[index]
        if unsafe event.flags & UInt16(EV_ERROR) != 0 {
            // What can't be watched is read, and says itself what's wrong.
            return unsafe event.data != Int(ENOENT) && event.filter == Int16(EVFILT_READ) ? .readable(Int32(event.ident)) : nil
        }
        return switch unsafe Int32(event.filter) {
        case EVFILT_READ: unsafe .readable(Int32(event.ident))
        case EVFILT_WRITE: unsafe .writable(Int32(event.ident))
        default: .woken
        }
    }
}
