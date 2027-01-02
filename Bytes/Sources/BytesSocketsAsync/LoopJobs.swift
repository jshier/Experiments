internal import BytesSockets
internal import Darwin
internal import Synchronization

/// Tasks' work for a thread that has a loop of its own, which does it between what else it has to do: what a `TaskExecutor` is made of whose thread also waits for sockets.
///
/// ```swift
/// final class Loop: TaskExecutor {
///     let jobs = LoopJobs()
///     func enqueue(_ job: consuming ExecutorJob) { jobs.leave(UnownedJob(job)) }
///
///     func run(_ queue: consuming EventQueue) {                       // on a thread of its own
///         jobs.open(waking: queue.waker.wake)
///         while … {
///             let isBusy = jobs.run(on: asUnownedTaskExecutor())
///             for index in 0..<queue.wait(until: isBusy ? Deadline(time: 0) : .none) { … }
///         }
///         jobs.close()                                               // before the queue goes
///     }
/// }
/// ```
///
/// A task that waits for what the loop receives goes on without another thread being woken, and what it leaves for the loop wakes nobody either: that's most of what a small
/// request costs. In return it holds the loop up for as long as it runs.
///
/// No job is ever lost: those left before there's a thread wait for it, and those left after its end go to the threads that tasks have without an executor.
public final class LoopJobs: @unchecked Sendable {
    private struct Arrivals {
        var jobs: [UnownedJob] = []
        /// `nil` until there's a thread, and after it.
        var wake: (@Sendable () -> Void)?
        var isClosed = false
    }

    // (`@unchecked`: the two lists are only the thread's.)
    /// Left by the thread itself, and those it's doing, which leave more meanwhile.
    private var own: [UnownedJob] = [], current: [UnownedJob] = []
    /// How many of the latter are done.
    private var doneCount = 0
    /// Left by others.
    private let arrivals = Mutex(Arrivals())
    private let hasArrivals = Atomic(false)
    /// 0 for none.
    private let thread = Atomic<UInt>(0)

    /// How long jobs are done before the loop has its turn again, in nanoseconds, and the last of them as long as it takes: others' sockets and times wait for that. (Long enough for most of a hundred
    /// tasks that talk over its sockets, so that what they send goes together.)
    private static let turnTime: UInt64 = 200_000

    public init() {}

    // (Unsafe: a thread as a number. Safe: it's only compared.)
    @inline(__always)
    private static var currentThread: UInt { unsafe UInt(bitPattern: pthread_self()) }

    /// Whether the caller is on the loop's thread, which looks for itself whether there's something to do before it waits.
    public var isOnThread: Bool { thread.load(ordering: .relaxed) == Self.currentThread }

    /// Has a job done: on any thread, whatever state the loop is in.
    public func leave(_ job: UnownedJob) {
        if isOnThread { return own.append(job) }
        let isTaken = arrivals.withLock { arrivals in
            guard !arrivals.isClosed else { return false }
            arrivals.jobs.append(job)
            if arrivals.jobs.count == 1 {
                hasArrivals.store(true, ordering: .relaxed)
                // (With the lock, which is what has the loop's queue still be there.)
                arrivals.wake?()
            }
            return true
        }
        // (An `UnownedJob` is to be done once: nobody else has this one.)
        if !isTaken { globalConcurrentExecutor.enqueue(ExecutorJob(job)) }
    }

    /// The caller's thread is the loop's from here on.
    ///
    /// - Parameter wake: Ends its wait. Called from other threads, until ``close()``.
    public func open(waking wake: @escaping @Sendable () -> Void) {
        thread.store(Self.currentThread, ordering: .relaxed)
        arrivals.withLock { $0.wake = wake }
    }

    /// Does what has been left, and what that leaves. For the loop's thread, before each wait; not from a job.
    ///
    /// - Parameter executor: The one that left them, which the tasks know.
    /// - Returns: Whether there's more: the loop looks at its sockets then, without waiting.
    public func run(on executor: UnownedTaskExecutor) -> Bool {
        // (From the second job on: one alone, a small request's, looks at no clock.)
        var hasBegun = false, end = UInt64.max
        while true {
            while doneCount < current.count {
                if hasBegun {
                    let time = now()
                    if end == .max { end = time &+ Self.turnTime } else if time >= end { return true }
                }
                hasBegun = true
                let job = current[doneCount]
                doneCount += 1
                unsafe job.runSynchronously(on: executor)
            }
            current.removeAll(keepingCapacity: current.capacity <= 1000)
            doneCount = 0
            if hasArrivals.load(ordering: .relaxed) {
                arrivals.withLock { arrivals in
                    own += arrivals.jobs
                    arrivals.jobs.removeAll(keepingCapacity: arrivals.jobs.capacity <= 1000)
                    hasArrivals.store(false, ordering: .relaxed)
                }
            }
            guard !own.isEmpty else { return false }
            swap(&own, &current)
        }
    }

    /// The thread's loop ends: what's left, and all that comes from now on, is done elsewhere.
    public func close() {
        thread.store(0, ordering: .relaxed)
        let left = arrivals.withLock { arrivals in
            (arrivals.isClosed, arrivals.wake) = (true, nil)
            defer { arrivals.jobs = [] }
            return current[doneCount...] + own + arrivals.jobs
        }
        (own, current, doneCount) = ([], [], 0)
        for job in left { globalConcurrentExecutor.enqueue(ExecutorJob(job)) }
    }
}
