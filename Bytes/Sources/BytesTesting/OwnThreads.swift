internal import Foundation
internal import Synchronization
public import Testing

// Tests of concurrent code on threads of their own: a trait that runs each test case, and every child task it starts,
// on a task executor with its own threads instead of Swift's cooperative pool, with a time limit that counts only the
// test's own time.
//
//     @Test(.ownThreads(timeLimit: .minutes(1))) func stopWakesAWaitingConsumer() async throws { … }
//
// Why (LESSONS.md, 2026-12-11): a full debug run's synchronous tests fill the cooperative pool (about 24 threads on an
// M3 Ultra) for minutes, and a job enqueued behind them, such as an async test's resumption after an `await`, waits for
// that backlog. `.timeLimit` counts the wait: its timer starts with the test case, and a test that took 2 s alone
// failed its 1-minute limit, then failed its expectations once cancelled. On threads of its own a test's tasks don't
// queue behind other tests' work; the limit stays a hang detector.
//
// - Child tasks inherit the executor (task groups, `async let`); unstructured `Task { }`s don't, and run on the pool:
//   give them `Task(executorPreference: OwnThreads.executor)`.
// - `Task.sleep` wakes through a job on the global pool (Swift 6.4 has no scheduling task executor), so a sleeping
//   test waits for the backlog again: sleep with ``OwnThreads/sleep(for:)``, which a Dispatch timer on a serial queue of
//   its own resumes. The time limit sleeps that way too.
// - The test runs at `.userInitiated`: threads of its own don't help what waits for Dispatch's global queues, which get no threads beside a full pool of
//   the same quality of service (found by sampling a run in which 113 test cases waited and no file system lane ran, 2026-12-30).
// - The timer runs on the threads it watches: a test that blocks all of them at once isn't stopped by its limit. Give a
//   test more threads than it blocks.

/// Runs each test case on threads of its own (see the file's comment).
public struct OwnThreads: TestTrait, SuiteTrait, TestScoping {
    /// The threads each test case gets: more than the most tasks the test blocks at once.
    let threads: Int
    /// How long a test case may run on them.
    let timeLimit: Duration

    public var isRecursive: Bool { true }

    /// The threads of the test case running in this task, if it has some.
    @TaskLocal static var current: TestThreads?

    /// The running test case's threads, for an unstructured task that should run on them too (`Task {}` doesn't
    /// inherit an executor preference): `Task(executorPreference: OwnThreads.executor) { … }`. `nil` outside the trait.
    public static var executor: any TaskExecutor? { current }

    @concurrent
    public func provideScope(for test: Test, testCase: Test.Case?, performing function: @concurrent @Sendable () async throws -> Void) async throws {
        // Once per test case; a suite and a test function itself just run.
        guard testCase != nil else { return try await function() }
        // A suite's trait and a test's own nest (the suite's outside): the inner one keeps the threads if there are as
        // many as it asks for, adding its own limit.
        if let current = Self.current, current.count >= threads { return try await limited(function, on: current, test: test) }
        let threads = TestThreads(count: threads)
        defer { threads.shutDown() }
        try await Self.$current.withValue(threads) {
            try await limited(function, on: threads, test: test)
        }
    }

    /// Runs `function` on `threads`, cancelled with an issue recorded if it runs past the time limit. The timer is a child
    /// task on the same threads, woken by Dispatch (``sleep(for:)``): it fires on time whatever the pool is doing.
    private func limited(_ function: @concurrent @Sendable () async throws -> Void, on threads: TestThreads, test: Test) async throws {
        // (With a sanitizer everything takes several times as long: a limit is for what hangs.)
        let timeLimit = isSanitizedBuild ? timeLimit * 4 : timeLimit
        // The group awaits both children before it returns: `function` doesn't outlive the call (checked at run time).
        try await withoutActuallyEscaping(function) { function in
            try await limited(escaping: function, on: threads, test: test, timeLimit: timeLimit)
        }
    }

    private func limited(
        escaping function: @escaping @concurrent @Sendable () async throws -> Void, on threads: TestThreads, test: Test, timeLimit: Duration
    ) async throws {
        try await withTaskExecutorPreference(threads) {
            try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    // Above the other tests' priority: what this one has Dispatch's global queues do (Disk's file system lanes, at their task's quality of
                    // service) gets threads, which the system doesn't add at a quality whose threads keep every core busy, as the pool's do.
                    // Unsafe: the current task's handle, used only inside the closure. Safe: that task runs this code.
                    unsafe withUnsafeCurrentTask { task in unsafe task?.escalatePriority(to: .userInitiated) }
                    try await function()
                    return true
                }
                group.addTask {
                    try await Self.sleep(for: timeLimit)
                    return false
                }
                // The first to end: the test (or its error), or the limit.
                let finished: Bool
                do {
                    finished = try await group.next()!
                } catch {
                    group.cancelAll()
                    throw error
                }
                group.cancelAll()
                guard !finished else { return }
                Issue.record(Comment(rawValue: "Time limit was exceeded on the test's own threads: \(timeLimit)"), sourceLocation: test.sourceLocation)
                // The test, cancelled: its own failures (or a hang, which no limit can end) follow.
                while try await group.next() != nil {}
            }
        }
    }

    /// Suspends for `duration`, woken by a Dispatch timer on a serial queue of its own (not the pool, as `Task.sleep`
    /// is): on a test's own threads, the task resumes there on time. Throws when the task is cancelled, as `Task.sleep`
    /// does. Works outside the trait too.
    public static func sleep(for duration: Duration) async throws(CancellationError) {
        let sleeper = Sleeper()
        let (seconds, attoseconds) = duration.components
        let nanoseconds = max(0, Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
        let slept = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                guard sleeper.wait(continuation) else { return }
                DispatchQueue(label: "OwnThreads.sleep").asyncAfter(deadline: .now() + .nanoseconds(nanoseconds)) {
                    sleeper.end(slept: true)
                }
            }
        } onCancel: {
            sleeper.end(slept: false)
        }
        if !slept { throw CancellationError() }
    }
}

/// One ``OwnThreads/sleep(for:)``: its continuation resumed once, by the timer or by cancellation, whichever comes
/// first (cancellation may come before the continuation is there).
private final class Sleeper: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Bool, Never>?
        var ended = false
    }

    private let state = Mutex(State())

    /// Keeps `continuation` for ``end(slept:)``: `false` (resumed now, not slept) if cancellation came first.
    func wait(_ continuation: CheckedContinuation<Bool, Never>) -> Bool {
        let cancelled = state.withLock { state -> Bool in
            if state.ended { return true }
            state.continuation = continuation
            return false
        }
        if cancelled { continuation.resume(returning: false) }
        return !cancelled
    }

    /// The timer fired (`slept`) or the task was cancelled: the first resumes the continuation, if it's there yet.
    func end(slept: Bool) {
        let continuation = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard !state.ended else { return nil }
            state.ended = true
            return state.continuation.take()
        }
        continuation?.resume(returning: slept)
    }
}

public extension Trait where Self == OwnThreads {
    /// Runs each test case, and the child tasks it starts, on `threads` threads of its own instead of the cooperative
    /// pool, failing it (and cancelling it) after `timeLimit` of its own time (in `.timeLimit`'s units: `.minutes(1)`).
    static func ownThreads(_ threads: Int = 8, timeLimit: TimeLimitTrait.Duration) -> Self {
        OwnThreads(threads: max(1, threads), timeLimit: TimeLimitTrait.timeLimit(timeLimit).timeLimit)
    }

    /// The same, with a limit finer than `.timeLimit`'s minutes, for tests that finish in milliseconds: a hang fails
    /// in seconds rather than holding a run for a minute (`.ownThreads(timeLimit: .seconds(5))`).
    static func ownThreads(_ threads: Int = 8, timeLimit: Duration) -> Self {
        precondition(timeLimit > .zero, "A time limit must be positive")
        return OwnThreads(threads: max(1, threads), timeLimit: timeLimit)
    }
}

/// A task executor with threads of its own, for one test case (``OwnThreads``): jobs run in the order enqueued, on
/// whichever thread is free. Jobs enqueued after ``shutDown()`` go to the global concurrent executor.
final class TestThreads: TaskExecutor, Sendable {
    private struct Queue {
        var jobs: [UnownedJob] = []
        var head = 0
        var closed = false
    }

    private let queue = Mutex(Queue())
    /// One signal per job enqueued, and one per thread at shutdown: a thread that finds the queue empty after a signal
    /// exits.
    private let ready = DispatchSemaphore(value: 0)
    let count: Int

    init(count: Int) {
        self.count = count
        for index in 0..<count {
            let thread = Thread { [self] in work() }
            thread.name = "OwnThreads \(index)"
            // As much stack as the main thread's: debug builds of the code tested use more than the pool's 512 KiB.
            thread.stackSize = 8 << 20
            thread.start()
        }
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        let accepted = queue.withLock { queue -> Bool in
            guard !queue.closed else { return false }
            queue.jobs.append(unowned)
            return true
        }
        guard accepted else { return globalConcurrentExecutor.enqueue(ExecutorJob(unowned)) }
        ready.signal()
    }

    /// Each thread runs jobs until the queue is closed and empty.
    private func work() {
        while true {
            ready.wait()
            let next = queue.withLock { queue -> UnownedJob? in
                guard queue.head < queue.jobs.count else { return nil }
                let job = queue.jobs[queue.head]
                queue.head += 1
                if queue.head == queue.jobs.count {
                    queue.jobs.removeAll(keepingCapacity: true)
                    queue.head = 0
                }
                return job
            }
            guard let next else { return }
            // Unsafe: runs a job by its unowned reference. Safe: each job enqueued is in the queue once and popped
            // once, so it runs exactly once, and the job (its task) is alive until it has run.
            unsafe next.runSynchronously(on: asUnownedTaskExecutor())
        }
    }

    /// Stops the threads once the jobs queued have run; later jobs go to the global concurrent executor.
    func shutDown() {
        queue.withLock { $0.closed = true }
        for _ in 0..<count {
            ready.signal()
        }
    }
}
