import Bytes
import BytesAsync
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Disk's waits (a job, room in the queue, a large-file slot, a fork's turn, the writers' end) are BytesAsync's: `Mutex`
// state plus a `Continuation`, taken synchronously under the lock when nothing has to wait (a file system lane's work is
// a `Continuation` resumed by the lane: `FileSystemLanes.run`). `AsyncIndexPool`, `AsyncLatch`, and `WaiterQueue` are
// used as they are; the write queue below is
// Disk's own, for its path ring and low-water mark. Scratch memory is Bytes' `RawStorage`.

/// A path for error messages: NUL-terminated bytes the caller keeps valid while it may throw, made into a string only
/// when something fails (no allocation on the way that doesn't).
@safe
struct PathRef {
    private let pointer: UnsafeRawPointer?
    private let count: Int

    /// `count` bytes at `pointer` (not necessarily NUL-terminated).
    init(_ pointer: UnsafeRawPointer, count: Int) {
        // Unsafe: stores the pointer. Safe: read only by `string`, while the caller keeps the bytes (the type's contract).
        unsafe self.pointer = pointer
        self.count = count
    }

    /// A NUL-terminated path.
    init(cString pointer: UnsafePointer<CChar>) {
        // Unsafe: stores the pointer. Safe: as above.
        unsafe self.pointer = UnsafeRawPointer(pointer)
        // Unsafe: `strlen` reads to the NUL. Safe: the caller's string is NUL-terminated (the parameter's contract).
        count = unsafe strlen(pointer)
    }

    /// No path (the destination itself).
    static var none: PathRef { PathRef() }

    private init() {
        // Unsafe: an optional pointer's assignment. Safe: `nil`, never read.
        unsafe pointer = nil
        count = 0
    }

    var string: String {
        // Unsafe: reads the stored pointer. Safe: only its value, compared with `nil`.
        guard let pointer = unsafe pointer else { return "" }
        // Unsafe: a buffer over the caller's bytes. Safe: `count` bytes the caller keeps valid while an error is made.
        return unsafe String(decoding: UnsafeRawBufferPointer(start: pointer, count: count), as: UTF8.self)
    }
}

extension DiskError {
    /// ``system(_:path:code:)`` with the path made only now.
    static func system(_ operation: String, path: PathRef, code: Int32) -> DiskError {
        system(operation, path: path.string, code: code)
    }
}

// MARK: - The write queue

/// A first-in, first-out queue of jobs and their paths between the planner and the writers, with a fixed capacity:
/// `push` suspends while it's full and `pop` while it's empty.
///
/// Each job's path is copied into a ring of bytes the queue owns (no allocation per job), and out again by `pop`
/// into the writer's own buffer, NUL-terminated: jobs leave in order, so the ring's tail is always the oldest path.
/// The job ring, the path ring, and the waiters' storage are allocated once. The job ring isn't initialized: a slot is
/// initialized by `push` and moved out by `pop`, so its pages are touched only as far as jobs fill it (initializing
/// 16,384 slots up front cost about 8 M instructions per extraction).
///
/// A producer waiting for room is woken at a low-water mark, once the queue has drained to half its jobs and half its
/// path bytes (or is empty), not by every pop: then it refills the queue in one run instead of waking once per job.
/// (BytesAsync's `AsyncQueue` is the general queue: it hands each element to a waiting consumer and wakes a producer
/// per pop, and carries no bytes beside its elements.)
///
/// It also says when more consumers are worth starting, so an extraction starts writers as its files need them: a job
/// taken while no consumer waits for one names the next consumers to start (``Taken/starts``), up to the limit: one for
/// each job still queued, and at least one. Its taker starts them before it works on the job, so a job never waits for a
/// busy consumer while another could be started: whichever job is queued next finds a consumer waiting, or one on its way
/// that starts another when it takes a job. (One started at a time made a chain: with the thread pool busy, each waited
/// its turn there only after the one before had, and again as they ended.)
@safe
final class JobQueue<Job: Sendable>: @unchecked Sendable {
    // Unchecked: `ring` and `paths` are written by the pusher and read by poppers only under `state`'s lock (their
    // heads and tails are in the state); `state` itself is a `Mutex`.
    private struct Slot {
        var job: Job
        var pathStart: Int
        var pathCount: Int
    }

    private struct State: ~Copyable {
        var head = 0
        var count = 0
        /// The path ring: bytes `tail..<head` (wrapping) are in use.
        var pathHead = 0
        var pathTail = 0
        var pathUsed = 0
        var closed = false
        /// Consumers started, or named to be (``Taken/starts``). The caller starts the first.
        var started = 1
        var consumers: WaiterQueue<Continuation<Void, Never>>
        var producers: WaiterQueue<Continuation<Void, Never>>

        /// Whether no job is queued.
        var isEmpty: Bool {
            count == 0
        }
    }

    private let state: Mutex<State>
    /// `capacity` slots, uninitialized but for the jobs queued: `head..<head + count` (wrapping), in the state.
    private let ring: UnsafeMutablePointer<Slot>
    private let capacity: Int
    private let consumerLimit: Int
    private let paths: RawStorage
    private let pathCapacity: Int
    /// The state's `count`, stored under the lock after every change, read without it by ``tryPop(pathInto:)``: a
    /// writer with prepared files asks after every file, and finds nothing more often than not (with many writers, the
    /// lock's contention). A stale zero only defers a job to the next `pop` (which locks); a stale count only locks.
    private let queued = Atomic<Int>(0)
    /// Nanoseconds producers waited for room.
    let pushWaitNanoseconds = Atomic<Int>(0)
    /// Times a producer suspended for room (each one a wake-up).
    let pushWaits = Atomic<Int>(0)

    /// - Parameters:
    ///   - capacity: Jobs held at once.
    ///   - pathBytes: Bytes of paths held at once (at least `PATH_MAX`).
    ///   - consumers: The most consumers started, the first by the caller and the rest as ``Taken/starts`` says. Room to
    ///     wait is reserved for all of them.
    init(capacity: Int, pathBytes: Int, consumers: Int) {
        self.capacity = max(1, capacity)
        consumerLimit = consumers
        // Unsafe: a raw allocation of slots. Safe: owned by the queue and freed in `deinit`; a slot is initialized
        // only while it holds a job (`offer`, `pop`, `deinit`).
        unsafe ring = .allocate(capacity: self.capacity)
        pathCapacity = max(pathBytes, Int(PATH_MAX) * 4)
        paths = RawStorage(byteCount: pathCapacity, alignment: RawStorage.small)
        state = Mutex(State(consumers: WaiterQueue(capacity: consumers), producers: WaiterQueue(capacity: 2)))
    }

    deinit {
        let (head, count) = state.withLock { ($0.head, $0.count) }
        // Unsafe: deinitializes slots. Safe: the jobs still queued (none after an extraction: the writers take every
        // one) are exactly the initialized slots `head..<head + count`, wrapping.
        for index in 0..<count {
            unsafe (ring + (head + index) % capacity).deinitialize(count: 1)
        }
        // Unsafe: frees the ring. Safe: `init`'s allocation, every slot uninitialized now.
        unsafe ring.deallocate()
    }

    /// Where `count` path bytes go, wrapping to the start when they don't fit before the end; `nil` if there's no room.
    private func reservePath(_ count: Int, _ state: inout State) -> Int? {
        if state.pathUsed == 0 {
            state.pathHead = 0
            state.pathTail = 0
        }
        // In use: tail..<head, or, wrapped, tail..<capacity and 0..<head. Room is taken only while it leaves a byte
        // between head and tail, so head == tail never means full.
        if state.pathHead >= state.pathTail {
            // Free: head..<capacity, then 0..<tail.
            if pathCapacity - state.pathHead >= count { return state.pathHead }
            return state.pathTail > count ? 0 : nil
        }
        // Wrapped. Free: head..<tail.
        return state.pathTail - state.pathHead > count ? state.pathHead : nil
    }

    /// A job taken from the queue.
    struct Taken {
        var job: Job
        /// Bytes of its path, copied into the consumer's buffer.
        var pathCount: Int
        /// The indexes of the consumers to start now, before working on the job: none while one waits for the next job,
        /// or once the limit is reached.
        var starts: Range<Int>
    }

    /// What `pop` does, decided under the lock: noncopyable, as it carries a producer's continuation out.
    private enum Take: ~Copyable {
        case job(Taken, Continuation<Void, Never>?)
        case done
        case wait
    }

    /// What `push` does, decided under the lock. Copyable, the consumer to wake passed apart (`offer`'s `waking`): a
    /// noncopyable `added(Continuation?)` beside two empty cases was destroyed, in a debug build, as its payload when it
    /// was `.full` (at the end of each turn of `push`'s loop), and trapped: "Continuation was deinitialized without being
    /// resumed".
    private enum Offer {
        case added, full, closed
    }

    private func offer(_ job: Job, _ address: UInt, _ pathCount: Int, _ state: inout State, waking consumer: inout Continuation<Void, Never>?) -> Offer {
        if state.closed { return .closed }
        guard state.count < capacity, let start = reservePath(pathCount, &state) else { return .full }
        let slot = (state.head + state.count) % capacity
        // Unsafe: initializes a slot. Safe: the slot after the queued ones, within the ring and uninitialized, under
        // the lock.
        unsafe (ring + slot).initialize(to: Slot(job: job, pathStart: start, pathCount: pathCount))
        // Unsafe: the caller's path, from its address, into the ring. Safe: `pathCount` bytes the caller keeps valid
        // until `push` returns, into the room just reserved (`start..<start + pathCount`, within the ring).
        if pathCount > 0, let base = unsafe UnsafeRawPointer(bitPattern: address) { unsafe (paths.base + start).copyMemory(from: base, byteCount: pathCount) }
        state.pathHead = start + pathCount
        state.pathUsed += pathCount
        state.count += 1
        queued.store(state.count, ordering: .relaxed)
        consumer = state.consumers.popFirst()
        return .added
    }

    /// Adds a job and its path, suspending while the queue is full.
    ///
    /// - Returns: `false` if the queue was closed instead (the job isn't added: its resources are the caller's).
    @discardableResult
    nonisolated(nonsending) func push(_ job: Job, path: UnsafeRawBufferPointer) async -> Bool {
        // The path as an address and a count (the closures below are checked for sendability): `offer` reads it while
        // the caller keeps its bytes valid, until this returns.
        let address = UInt(bitPattern: path.baseAddress), pathCount = path.count
        while true {
            var consumer: Continuation<Void, Never>?
            switch state.withLock({ offer(job, address, pathCount, &$0, waking: &consumer) }) {
            case .added:
                consumer.take()?.resume()
                return true
            case .closed:
                return false
            case .full:
                let start = MonotonicClock.now
                // Suspend until a pop makes room (checked again under the lock: no lost wakeup), then retry.
                await wait(in: state) { state, continuation in
                    if state.closed || (state.count < capacity && reservePath(pathCount, &state) != nil) { return () }
                    state.producers.append(continuation.take()!)
                    return nil
                }
                pushWaitNanoseconds.add(MonotonicClock.nanoseconds(since: start), ordering: .relaxed)
                pushWaits.add(1, ordering: .relaxed)
            }
        }
    }

    /// Takes the oldest job, copying its path bytes into `pathBuffer` (``WriterCore/pathCapacity`` bytes: one path, or
    /// two with a NUL between them) with a NUL after them; suspends while the queue is empty. `nil` once it's closed
    /// and empty.
    nonisolated(nonsending) func pop(pathInto pathBuffer: UnsafeMutableRawPointer) async -> Taken? {
        while true {
            // Unsafe: the caller's buffer to `take`. Safe: the caller's contract, as `take` needs.
            let take: Take = state.withLock { unsafe self.take(pathInto: pathBuffer, &$0) }
            switch consume take {
            case let .job(taken, producer):
                producer?.resume()
                return taken
            case .done:
                return nil
            case .wait:
                await wait(in: state) { state, continuation in
                    if !state.isEmpty || state.closed { return () }
                    state.consumers.append(continuation.take()!)
                    return nil
                }
            }
        }
    }

    /// The oldest job, as ``pop(pathInto:)`` takes it, if one is queued now; `nil` (never suspending) if none is, closed
    /// or not. A writer holding prepared files takes its next job this way, and writes them before it waits.
    func tryPop(pathInto pathBuffer: UnsafeMutableRawPointer) -> Taken? {
        if queued.load(ordering: .relaxed) == 0 { return nil }
        // Unsafe: the caller's buffer to `take`. Safe: the caller's contract, as `take` needs.
        let take: Take = state.withLock { unsafe self.take(pathInto: pathBuffer, &$0) }
        switch consume take {
        case let .job(taken, producer):
            producer?.resume()
            return taken
        case .done:
            return nil
        case .wait:
            return nil
        }
    }

    /// Moves the oldest job out under the lock, its path into `pathBuffer` (``WriterCore/pathCapacity`` bytes) with a
    /// NUL after it, and picks the producer to wake at the low-water mark; or says why there's none.
    private func take(pathInto pathBuffer: UnsafeMutableRawPointer, _ state: inout State) -> Take {
        guard !state.isEmpty else { return state.closed ? .done : .wait }
        // Unsafe: moves a slot out. Safe: the oldest queued slot, initialized by `offer`; uninitialized again after, as
        // the state's new head records.
        let slot = unsafe (ring + state.head).move()
        let start = slot.pathStart, count = slot.pathCount
        // Unsafe: the path's bytes from the ring into the caller's buffer. Safe: written by `offer` under this lock, two
        // paths under `PATH_MAX` bytes and a NUL at most; the buffer holds those and the NUL (the caller's contract).
        unsafe pathBuffer.copyMemory(from: paths.base + start, byteCount: count)
        // Unsafe: the NUL after them. Safe: within the caller's buffer, as above.
        unsafe pathBuffer.storeBytes(of: 0, toByteOffset: count, as: UInt8.self)
        state.head = (state.head + 1) % capacity
        state.count -= 1
        queued.store(state.count, ordering: .relaxed)
        state.pathTail = start + count
        state.pathUsed -= count
        let started = state.started
        if started < consumerLimit, state.consumers.isEmpty, !(state.closed && state.isEmpty) {
            state.started += min(consumerLimit - started, max(1, state.count))
        }
        let taken = Taken(job: slot.job, pathCount: count, starts: started..<state.started)
        // A waiting producer is woken at the low-water mark. Some pop reaches it: an empty queue meets it.
        guard !state.producers.isEmpty, state.count <= capacity / 2, state.pathUsed <= pathCapacity / 2 else {
            return .job(taken, nil)
        }
        return .job(taken, state.producers.popFirst())
    }

    /// Consumers started, the first included.
    var consumersStarted: Int {
        state.withLock { $0.started }
    }

    /// No more jobs: waiting consumers finish once the queue is empty, and waiting producers give up.
    func close() {
        // Consumers and producers alike are resumed with nothing: one queue of both, out of the lock.
        let waiting = state.withLock { state -> WaiterQueue<Continuation<Void, Never>> in
            guard !state.closed else { return state.consumers.removeAll() } // Empty: closing resumed them.
            state.closed = true
            var all = state.consumers.removeAll()
            var producers = state.producers.removeAll()
            while let producer = producers.popFirst() {
                all.append(producer)
            }
            return all
        }
        waiting.resumeAll()
    }
}
