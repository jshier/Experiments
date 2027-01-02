internal import Bytes
public import BytesSockets
internal import BytesWaiting
internal import Darwin
internal import Synchronization

/// Lets tasks wait for a socket that doesn't block, without a thread each: one thread for all of them waits, and does little else.
///
/// ```swift
/// guard let readiness = SocketReadiness(descriptor) else { … }
/// while true {
///     let count = recv(descriptor, …)          // by the task itself: no other thread touches the bytes
///     if count >= 0 { return count }
///     guard errno == EAGAIN else { throw … }
///     guard await readiness.waitUntilReadable() == .ready else { throw … }
/// }
/// ```
///
/// That something came is told once for each time that it does, whether a task waits or not. So a task that waits has to have read all there was before; a `recv` that gave
/// less than there was room for has, and needn't be repeated. And it isn't told at all if somebody has read it by the time the thread looks: whoever reads more than it
/// uses while others wait tells them itself (``wake()``).
///
/// Sending is its owner's: what the system doesn't take goes when ``Call/ready`` says that there's room (``watchWriting()``), and tasks that wait for that are told by
/// whoever sent it (``wakeSenders()``), which may be another of them.
///
/// For something that has no descriptor of its own, whoever knows that something came says so: ``init(onCall:)``, ``tell()``.
public final class SocketReadiness: Sendable {
    /// How a wait ended.
    public enum Outcome: Sendable {
        /// Something may have come. (Or may not: whoever is told tries, and waits again.)
        case ready
        case timedOut
        /// A task that waited was cancelled: this one, or another that waited beside it. (`Task.isCancelled` says which; if it isn't, wait again.)
        case cancelled
    }

    /// What the shared thread calls for. It has to be done briefly.
    public enum Call: Sendable {
        /// There's room after ``watchWriting()``, or something came after ``watchReading()``.
        case ready
        /// The time given to ``call(at:)`` has come.
        case time
    }

    /// A task that waits: it has to be resumed once, which the compiler sees to.
    private struct Waiter: ~Copyable {
        let continuation: Continuation<Outcome, Never>
        let deadline: Deadline
    }

    /// What leaves the lock: tasks to be resumed without it. Resuming a task takes a lock of the task's own, which whoever cancels it has while the cancellation handler waits for
    /// ours. (With one each they'd wait for ever, and the shared thread with them.)
    private struct Woken: ~Copyable {
        var readers = WaiterQueue<Waiter>(), senders = WaiterQueue<Waiter>()
        /// Whether there's a call to make, and when there's something to do next.
        var calls = false, next = UInt64.max

        consuming func resume(_ outcome: Outcome) {
            while let waiter = readers.popFirst() ?? senders.popFirst() { waiter.continuation.resume(returning: outcome) }
        }
    }

    private struct State: ~Copyable {
        /// Something came that nobody waited for.
        var isReadable = false
        /// Somebody called ``SocketReadiness/wake()`` when nobody waited. Apart from the above, which a sender may take that watches reading.
        var isWoken = false
        /// The other side has ended, or the connection has: reading never waits any more. (Sending may: whoever sends no more can still be sent to.)
        var hasEnded = false
        /// It's watched no longer: nothing waits.
        var isOver = false
        /// Writing, or the next arrival, is watched, for one call.
        var watchesWriting = false, watchesReading = false
        /// When a call was asked for.
        var callTime = UInt64.max
        /// How often senders were woken.
        var sendingTurn: UInt = 0
        var readers = WaiterQueue<Waiter>(), senders = WaiterQueue<Waiter>()
    }

    /// -1 for none.
    fileprivate let descriptor: Int32, identifier: UInt
    /// Its place among all that the poller has.
    fileprivate let place: Int32
    private let poller: SocketPoller
    private let state = Mutex(State())
    private let onCall: @Sendable (Call) -> Void

    /// - Parameters:
    ///   - descriptor: A socket that doesn't block. It stays the caller's, who calls ``end()`` before closing it.
    ///   - onCall: Called on the shared thread when that was asked for.
    /// - Returns: `nil` with `errno` if it can't be watched: the process has no descriptor or no thread left. (Nothing would ever be told then, not even deadlines.)
    public convenience init?(_ descriptor: Int32, onCall: @escaping @Sendable (Call) -> Void = { _ in }) { self.init(descriptor, by: .shared, onCall: onCall) }

    package init?(_ descriptor: Int32, by poller: SocketPoller, onCall: @escaping @Sendable (Call) -> Void = { _ in }) {
        self.descriptor = descriptor
        place = SocketPoller.place(of: descriptor)
        self.poller = poller
        self.onCall = onCall
        identifier = poller.nextIdentifier.add(1, ordering: .relaxed).newValue
        guard poller.add(self) else { return nil }
    }

    /// One without a descriptor: ``tell()`` says when something came. The rest is the same, but what ``watchWriting()`` waits for, which can't be known: a millisecond, and then the call.
    ///
    /// - Returns: `nil` with `errno`, as above.
    public convenience init?(onCall: @escaping @Sendable (Call) -> Void) { self.init(by: .shared, onCall: onCall) }

    package init?(by poller: SocketPoller, onCall: @escaping @Sendable (Call) -> Void) {
        descriptor = -1
        self.poller = poller
        self.onCall = onCall
        identifier = poller.nextIdentifier.add(1, ordering: .relaxed).newValue
        place = poller.takePlace()
        guard poller.add(self) else {
            let error = errno
            poller.leave(place)
            errno = error
            return nil
        }
    }

    /// Has tasks run on the thread that waits for all sockets, between what it does for them: `Task(executorPreference: SocketReadiness.executor) { … }`, `withTaskExecutorPreference(_:operation:)`.
    ///
    /// For many tasks that do little but send and receive: none of them has a thread woken for it, and they never wait for each other's locks. Whatever they do holds up everybody else's sockets
    /// for that long, so anything that computes for more than some microseconds belongs elsewhere, and so does a call that
    /// blocks: one that waits for this very thread never ends.
    public static var executor: any TaskExecutor { SocketPoller.shared }

    /// Says that something came, as a socket would. From any thread, and it does nothing at once but wake tasks: a call that's due comes from the shared thread, after whatever it's doing.
    public func tell() {
        let woken = state.withLock { state in
            guard !state.isOver else { return Woken() }
            var woken = Woken(readers: Self.arrive(&state))
            guard state.watchesReading else { return woken }
            state.watchesReading = false
            guard state.callTime > 0 else { return woken }
            state.callTime = 0
            woken.calls = true
            return woken
        }
        let isCallDue = woken.calls
        woken.resume(.ready)
        if isCallDue { poller.look(at: 0, for: self) }
    }

    /// Watches no longer; whoever waits, or will, is told ``Outcome/ready``.
    public func end() {
        poller.remove(self)
        let woken = state.withLock { state in
            (state.hasEnded, state.isOver) = (true, true)
            return Woken(readers: state.readers.removeAll(), senders: state.senders.removeAll())
        }
        woken.resume(.ready)
    }

    // MARK: - Waiting

    /// Waits until something has come since the last wait, or the connection has ended.
    public func waitUntilReadable(until deadline: Deadline = .none) async -> Outcome {
        await wait(until: deadline) { state in
            if state.hasEnded { return false }
            // (A task that waits takes it: it reads all there is.)
            defer { (state.isReadable, state.isWoken) = (false, false) }
            return !state.isReadable && !state.isWoken
        } in: { $0.readers.append($1) }
    }

    /// Which turn it is for ``waitForSending(since:until:)``. Asked before looking at what's left to send, or with the lock that sending takes.
    public var sendingTurn: UInt { state.withLock { $0.sendingTurn } }

    /// Waits until ``wakeSenders()`` is called, or was since `turn`.
    public func waitForSending(since turn: UInt, until deadline: Deadline = .none) async -> Outcome {
        await wait(until: deadline) { !$0.isOver && $0.sendingTurn == turn } in: { $0.senders.append($1) }
    }

    /// Tells the tasks that wait for sending to look again.
    public func wakeSenders() {
        let woken = state.withLock { state in
            state.sendingTurn &+= 1
            return Woken(senders: state.senders.removeAll())
        }
        woken.resume(.ready)
    }

    /// Ends the waits of ``waitUntilReadable(until:)`` as if something had come, or the next one at once if nobody waits: it's never lost. For what a task has to look at
    /// that no event tells of: something another has received, a time that's earlier now.
    ///
    /// From any thread. It's no system call of its own.
    public func wake() {
        let woken = state.withLock { state in
            state.isWoken = state.readers.isEmpty
            return Woken(readers: state.readers.removeAll())
        }
        woken.resume(.ready)
    }

    /// - Parameters:
    ///   - waits: Whether there's something to wait for, asked with the lock.
    ///   - list: Where to put whoever waits.
    private func wait(until deadline: Deadline, if waits: (inout State) -> Bool, in list: (inout State, consuming Waiter) -> Void) async -> Outcome {
        await withTaskCancellationHandler {
            // (Not `wait(in:_:)`: the shared thread has to hear of a deadline, after the lock is let go of and before this task sleeps.)
            await withContinuation(of: Outcome.self) { continuation in
                var held = Optional(consume continuation)
                let outcome: Outcome? = state.withLock { state in
                    // (Asked with the lock: a cancellation before this isn't told to the handler's list, and one after it is.)
                    if Task.isCancelled { return .cancelled }
                    guard waits(&state) else { return .ready }
                    list(&state, Waiter(continuation: held.take()!, deadline: deadline))
                    return nil
                }
                if let continuation = held.take() { return continuation.resume(returning: outcome!) }
                if !deadline.isNone { poller.look(at: deadline.time, for: self) }
            }
        } onCancel: {
            // (Which of several tasks isn't known: the others are told that they may try, and wait again.)
            let woken = state.withLock { Woken(readers: $0.readers.removeAll(), senders: $0.senders.removeAll()) }
            woken.resume(.cancelled)
        }
    }

    /// - Returns: Whoever waited for it, to be told without the lock.
    private static func arrive(_ state: inout State) -> WaiterQueue<Waiter> {
        state.isReadable = state.readers.isEmpty
        return state.readers.removeAll()
    }

    // MARK: - Calls

    /// Has the shared thread call once there's room to send.
    public func watchWriting() {
        guard descriptor >= 0 else { return call(at: now() &+ 1_000_000) }
        let isNew = state.withLock { state in
            defer { state.watchesWriting = true }
            return !state.watchesWriting && !state.isOver
        }
        if isNew { poller.watchWriting(self) }
    }

    /// Has the shared thread call once something comes: for a sender who waits for something to be received, and may be the only one to do it.
    ///
    /// - Returns: `false` if something came already since it was last waited for: the caller has to look itself, and ask again.
    public func watchReading() -> Bool {
        state.withLock { state in
            if state.isReadable || state.hasEnded {
                state.isReadable = false
                return false
            }
            state.watchesReading = true
            return true
        }
    }

    /// Has the shared thread call at `time`, or a little later. One call at a time: of several times asked for before it, the first counts.
    public func call(at time: UInt64) {
        let isNew = state.withLock { state in
            guard time < state.callTime, !state.isOver else { return false }
            state.callTime = time
            return true
        }
        if isNew { poller.look(at: time, for: self) }
    }

    // MARK: - Events

    fileprivate func readable(hasEnded: Bool) {
        let woken = state.withLock { state in
            if hasEnded { state.hasEnded = true }
            defer { state.watchesReading = false }
            return Woken(readers: Self.arrive(&state), calls: state.watchesReading)
        }
        let calls = woken.calls
        woken.resume(.ready)
        if calls { onCall(.ready) }
    }

    fileprivate func writable() {
        state.withLock { $0.watchesWriting = false }
        onCall(.ready)
    }

    /// Ends the waits that have taken too long, and makes the call that's due.
    ///
    /// - Returns: When there's something to do next.
    fileprivate func expire(at time: UInt64) -> UInt64 {
        let woken = state.withLock { state in
            var next = UInt64.max
            func isLate(_ waiter: borrowing Waiter) -> Bool {
                if waiter.deadline.isNone { return false }
                if waiter.deadline.time <= time { return true }
                next = min(next, waiter.deadline.time)
                return false
            }
            var woken = Woken(readers: state.readers.removeAll(where: isLate), senders: state.senders.removeAll(where: isLate))
            if state.callTime <= time { (woken.calls, state.callTime) = (true, .max) }
            woken.next = min(next, state.callTime)
            return woken
        }
        let next = woken.next, calls = woken.calls
        woken.resume(.timedOut)
        if calls { onCall(.time) }
        return next
    }
}

/// The thread that waits for all, and runs the tasks that prefer it.
package final class SocketPoller: TaskExecutor {
    package static let shared = SocketPoller()

    private struct State {
        /// By place: a descriptor's is twice its number, and the odd ones are for those without.
        var watched: [SocketReadiness?] = []
        /// When each one's deadlines are looked at next.
        var due = DueTimes()
        /// The odd places nobody has, below the next that nobody ever had.
        var freePlaces: [Int32] = [], nextPlace: Int32 = 1

        func isWatched(_ readiness: SocketReadiness) -> Bool { Int(readiness.place) < watched.count && watched[Int(readiness.place)] === readiness }
    }

    fileprivate static func place(of descriptor: Int32) -> Int32 { descriptor &* 2 }

    fileprivate func takePlace() -> Int32 {
        state.withLock { state in
            if let place = state.freePlaces.popLast() { return place }
            defer { state.nextPlace += 2 }
            return state.nextPlace
        }
    }

    fileprivate func leave(_ place: Int32) { state.withLock { $0.freePlaces.append(place) } }

    fileprivate let nextIdentifier = Atomic<UInt>(0)
    private let state = Mutex(State())
    /// -1 until somebody needs it, and as long as there's none to be had.
    private let queue = Atomic<Int32>(-1)
    /// The thread that waits, once there is one.
    private let thread = Atomic<UInt>(0)
    private let jobs = LoopJobs()
    private let makeQueue: @Sendable () -> Int32
    private let clock: @Sendable () -> UInt64

    /// - Parameters:
    ///   - makeQueue: What `kqueue` does, for a test of what happens when it can't.
    ///   - clock: What the time is, for a test that sets it, and then calls ``lookAgain()``.
    package init(makingQueue makeQueue: @escaping @Sendable () -> Int32 = { kqueue() }, clock: @escaping @Sendable () -> UInt64 = now) {
        self.makeQueue = makeQueue
        self.clock = clock
    }

    package func enqueue(_ job: consuming ExecutorJob) {
        // (Without a thread to be had it's done all the same.)
        guard queue.load(ordering: .acquiring) >= 0 || start() else { return globalConcurrentExecutor.enqueue(job) }
        jobs.leave(UnownedJob(job))
    }

    /// How many descriptors have a time to be looked at.
    package var dueCount: Int { state.withLock { $0.due.count } }

    /// Has the thread ask what time it is.
    package func lookAgain() { _ = change(0, EVFILT_USER, 0, 0, UInt32(NOTE_TRIGGER)) }

    /// Makes the queue and its thread, if there aren't any.
    ///
    /// - Returns: `false` with `errno` if they can't be made now. The next one who needs them tries again.
    private func start() -> Bool {
        state.withLock { _ in
            guard queue.load(ordering: .relaxed) < 0 else { return true }
            let made = makeQueue()
            guard made >= 0 else { return false }
            guard Self.change(made, 0, EVFILT_USER, EV_ADD | EV_CLEAR), startDetachedThread(quality: QOS_CLASS_USER_INITIATED, { [self] in run(made) }) else {
                let error = errno
                close(made)
                errno = error == 0 ? EAGAIN : error
                return false
            }
            queue.store(made, ordering: .releasing)
            return true
        }
    }

    /// - Returns: `false` with `errno` if it can't be watched.
    fileprivate func add(_ readiness: SocketReadiness) -> Bool {
        guard queue.load(ordering: .acquiring) >= 0 || start() else { return false }
        let index = Int(readiness.place)
        state.withLock { state in
            if index >= state.watched.count { state.watched.append(contentsOf: repeatElement(nil, count: max(index + 1 - state.watched.count, state.watched.count))) }
            state.watched[index] = readiness
            // (Of a former owner that never said it was over.)
            state.due.remove(readiness.place)
        }
        guard readiness.descriptor >= 0 else { return true }
        // Once for each arrival (`EV_CLEAR`), so that nothing need be asked for again.
        if change(UInt(readiness.descriptor), EVFILT_READ, EV_ADD | EV_CLEAR, readiness.identifier) { return true }
        let error = errno
        state.withLock { $0.watched[index] = nil }
        errno = error
        return false
    }

    fileprivate func watchWriting(_ readiness: SocketReadiness) { _ = change(UInt(readiness.descriptor), EVFILT_WRITE, EV_ADD | EV_ONESHOT, readiness.identifier) }

    fileprivate func remove(_ readiness: SocketReadiness) {
        let isWatched = state.withLock { state in
            guard state.isWatched(readiness) else { return false }
            state.watched[Int(readiness.place)] = nil
            state.due.remove(readiness.place)
            if readiness.descriptor < 0 { state.freePlaces.append(readiness.place) }
            return readiness.descriptor >= 0
        }
        if isWatched { _ = change(UInt(readiness.descriptor), EVFILT_READ, EV_DELETE) }
    }

    /// Has the thread look at one's deadlines at `time` at the latest.
    fileprivate func look(at time: UInt64, for readiness: SocketReadiness) {
        // (One that's over has told everybody.)
        let isSooner = state.withLock { state in state.isWatched(readiness) && state.due.look(at: time, for: readiness.place) }
        // (The thread itself looks before it waits.)
        if isSooner, Self.currentThread != thread.load(ordering: .relaxed) { lookAgain() }
    }

    private static var currentThread: UInt { unsafe UInt(bitPattern: pthread_self()) }

    private func change(_ identifier: UInt, _ filter: Int32, _ flags: Int32, _ data: UInt = 0, _ filterFlags: UInt32 = 0) -> Bool {
        Self.change(queue.load(ordering: .relaxed), identifier, filter, flags, data, filterFlags)
    }

    private static func change(_ queue: Int32, _ identifier: UInt, _ filter: Int32, _ flags: Int32, _ data: UInt = 0, _ filterFlags: UInt32 = 0) -> Bool {
        var event = unsafe Self.event(identifier, filter, flags, data, filterFlags)
        // Unsafe: `kevent` reads one change. Safe: it's given one.
        return unsafe kevent(queue, &event, 1, nil, 0, nil) == 0
    }

    /// (The number goes along as if it were a pointer; nobody follows it.)
    private static func event(_ identifier: UInt, _ filter: Int32, _ flags: Int32, _ data: UInt, _ filterFlags: UInt32) -> kevent {
        unsafe kevent(ident: identifier, filter: Int16(filter), flags: UInt16(flags), fflags: filterFlags, data: 0, udata: UnsafeMutableRawPointer(bitPattern: data))
    }

    private func run(_ queue: Int32) {
        thread.store(Self.currentThread, ordering: .relaxed)
        jobs.open { [self] in lookAgain() }
        // Unsafe: a reference that isn't counted. Safe: this thread keeps the poller, for good.
        let executor = unsafe asUnownedTaskExecutor()
        var events = unsafe Array(repeating: Self.event(0, 0, 0, 0, 0), count: 256), late: [SocketReadiness] = []
        while true {
            // (They may want to be looked at soon.)
            let isBusy = unsafe jobs.run(on: executor), next = isBusy ? 0 : state.withLock { $0.due.next }
            let current = clock(), left = next > current ? min(next - current, 86400 * 1_000_000_000) : 0
            var time = timespec(tv_sec: Int(left / 1_000_000_000), tv_nsec: Int(left % 1_000_000_000))
            // Unsafe: `kevent` writes as many events as it's told there's room for, and reads the time. Safe: both stay for the call.
            let count = events.withUnsafeMutableBufferPointer { events in
                withUnsafePointer(to: &time) { unsafe kevent(queue, nil, 0, events.baseAddress, Int32(events.count), next == .max ? nil : $0) }
            }
            for index in 0..<max(Int(count), 0) {
                let event = unsafe events[index], filter = unsafe Int32(event.filter)
                guard filter != EVFILT_USER, unsafe event.flags & UInt16(EV_ERROR) == 0 else { continue }
                let place = unsafe Int(Self.place(of: Int32(truncatingIfNeeded: event.ident)))
                let watched = state.withLock { state in place < state.watched.count ? state.watched[place] : nil }
                // (One that's told late may be of a descriptor's former owner.)
                guard let watched, unsafe watched.identifier == UInt(bitPattern: event.udata) else { continue }
                if filter == EVFILT_READ { unsafe watched.readable(hasEnded: event.flags & UInt16(EV_EOF) != 0) } else { watched.writable() }
            }
            expire(&late)
        }
    }

    /// Asks those whose time has come, and only those.
    ///
    /// - Parameter late: Room for them, empty before and after.
    private func expire(_ late: inout [SocketReadiness]) {
        guard state.withLock({ $0.due.next }) != .max else { return }
        let time = clock()
        // All are taken out first, and asked then: a time that one of them wants from now on, by itself or by its call, is a new one, and waits for the next turn.
        state.withLock { state in
            while let place = state.due.takeFirst(at: time) { if let watched = state.watched[Int(place)] { late.append(watched) } }
        }
        for readiness in late { look(at: readiness.expire(at: time), for: readiness) }
        late.removeAll(keepingCapacity: true)
    }
}
