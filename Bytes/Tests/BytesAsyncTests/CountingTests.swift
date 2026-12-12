import BytesAsync
import BytesTesting
import Dispatch
import Synchronization
import Testing

/// The counter, the claiming pattern, the clock, and running at a priority.
@Suite struct CountingTests {
    /// Adds from many threads all land; `add` returns the new value, `store` replaces it.
    @Test func counterAddsFromThreads() {
        let counter = RelaxedCounter()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<1_000 {
                counter.add()
            }
            counter.add(5)
            counter.add(-5)
        }
        #expect(counter.value == 8_000)
        #expect(counter.add(2) == 8_002)
        counter.store(7)
        #expect(counter.value == 7)
        #expect(RelaxedCounter(-3).value == -3)
    }

    /// Several counters in one allocation: each counts on its own from many threads, copies share them, and other
    /// orderings go through `withAtomic`.
    @Test func countersAddFromThreads() {
        let counters = RelaxedCounters(count: 5, value: 3)
        #expect(counters.count == 5)
        #expect((0..<5).allSatisfy { counters.value(at: $0) == 3 })
        let copy = counters
        DispatchQueue.concurrentPerform(iterations: 8) { lane in
            for _ in 0..<1_000 {
                copy.add(at: lane % 5)
            }
        }
        // Lanes 0–7 over 5 counters: indexes 0, 1, 2 get two lanes each, 3 and 4 one.
        #expect((0..<5).map { counters.value(at: $0) } == [2_003, 2_003, 2_003, 1_003, 1_003])
        counters.store(1, at: 4)
        #expect(counters.withAtomic(at: 4) { $0.subtract(1, ordering: .acquiringAndReleasing).newValue } == 0)
        #expect(counters.add(-3, at: 0) == 2_000)
        #expect(RelaxedCounters(count: 0).isEmpty)
    }

    /// Every index below the limit is claimed exactly once, across threads, then `nil` for everyone.
    @Test(arguments: [0, 1, 37, 1_000]) func claimsEachIndexOnce(limit: Int) {
        let counter = RelaxedCounter()
        let local = Atomic(0)
        let claims = Mutex([Int: Int]())
        let localClaims = Mutex([Int: Int]())
        DispatchQueue.concurrentPerform(iterations: 6) { _ in
            while let index = counter.claim(below: limit) {
                claims.withLock { $0[index, default: 0] += 1 }
            }
            while let index = local.claim(below: limit) {
                localClaims.withLock { $0[index, default: 0] += 1 }
            }
        }
        for found in [claims.withLock { $0 }, localClaims.withLock { $0 }] {
            #expect(found.count == limit)
            #expect(found.keys.allSatisfy { $0 >= 0 && $0 < limit })
            #expect(found.values.allSatisfy { $0 == 1 })
        }
        #expect(counter.claim(below: limit) == nil)
        #expect(local.claim(below: limit) == nil)
    }

    /// The clock moves forward, and the interval helpers agree with it.
    @Test func clockIsMonotonic() {
        let start = MonotonicClock.now
        var previous = start
        for _ in 0..<1_000 {
            let now = MonotonicClock.now
            #expect(now >= previous)
            previous = now
        }
        let elapsed = MonotonicClock.nanoseconds(since: start)
        #expect(elapsed >= previous - start)
        let seconds = MonotonicClock.seconds(since: start)
        #expect(seconds >= Double(elapsed) / 1e9 && seconds < 60)
    }

    /// Raised above a lower caller's priority (a command-line tool's main task is `.medium`), the operation and the
    /// child tasks it starts run there: their current priority, and on Darwin their threads' QoS. (A task group's
    /// `addTask(priority:)`, the earlier form, reported the base priority asked for and ran at the caller's.)
    @Test(arguments: [TaskPriority.medium, .high]) func raisesPriority(priority: TaskPriority) async {
        let seen = await Task(priority: .utility) {
            await withPriority(priority) { () -> (TaskPriority, TaskPriority, UInt32) in
                await withTaskGroup { group in
                    group.addTask { () -> (TaskPriority, UInt32) in
                        #if canImport(Darwin)
                        (Task.currentPriority, qos_class_self().rawValue)
                        #else
                        (Task.currentPriority, 0)
                        #endif
                    }
                    let child = await group.next()!
                    return (Task.currentPriority, child.0, child.1)
                }
            }
        }.value
        #expect(seen.0 == priority, "the operation ran at \(seen.0)")
        #expect(seen.1 == priority, "its child ran at \(seen.1)")
        #if canImport(Darwin)
        let expected = priority == .high ? QOS_CLASS_USER_INITIATED : QOS_CLASS_DEFAULT
        #expect(seen.2 == expected.rawValue, "its child's thread QoS was \(seen.2), not \(expected.rawValue)")
        #endif
    }

    /// A caller already above the priority keeps its own: `withPriority` never lowers one.
    @Test func neverLowersPriority() async {
        let seen = await Task(priority: .high) {
            await withPriority(.utility) { Task.currentPriority }
        }.value
        #expect(seen == .high)
    }

    /// The operation's value is returned, and its typed error passes through.
    @Test func returnsAndThrows() async {
        #expect(await withPriority(.high) { 7 } == 7)
        struct Failure: Error, Equatable { let code: Int }
        let thrown = await #expect(throws: Failure.self) {
            _ = try await withPriority(.high) { () throws(Failure) -> Int in throw Failure(code: 3) }
        }
        #expect(thrown == Failure(code: 3))
    }

    /// The operation sees the caller's cancellation.
    @Test(.timeLimit(.minutes(1))) func priorityKeepsCancellation() async {
        // Opened by the operation's cancellation, or by the time limit's (the operation then reports it wasn't cancelled).
        let woken = AsyncLatch(count: 1)
        let task = Task(priority: .utility) {
            await withPriority(.high) {
                await withTaskCancellationHandler { await woken.wait() } onCancel: { woken.arrive() }
                return Task.isCancelled
            }
        }
        task.cancel()
        #expect(await withTaskCancellationHandler { await task.value } onCancel: { woken.arrive() })
    }

    @TaskLocal static var label = "none"

    /// The operation sees the caller's task-locals.
    @Test func priorityKeepsTaskLocals() async {
        let seen = await Self.$label.withValue("caller") {
            await withPriority(.high) { Self.label }
        }
        #expect(seen == "caller")
    }

    /// The operation keeps the caller's task executor preference (`.ownThreads` sets one), so tests of code that raises
    /// its priority stay on their own threads. (An unstructured task, an earlier form, lost it.)
    @Test(.ownThreads(timeLimit: .minutes(1))) func priorityKeepsExecutorPreference() async {
        // Unsafe: the current task's handle and an unowned executor reference, only compared. Safe: the task is running
        // this code, and the executor (the trait's) outlives the test.
        let caller = unsafe withUnsafeCurrentTask { task in unsafe task?.unownedTaskExecutor }
        let hasPreference = unsafe caller != nil
        let keepsIt = await withPriority(.high) {
            unsafe withUnsafeCurrentTask { task in unsafe task?.unownedTaskExecutor } == caller
        }
        #expect(hasPreference)
        #expect(keepsIt)
    }
}
