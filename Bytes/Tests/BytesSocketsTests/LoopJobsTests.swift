import BytesSockets
import BytesSocketsAsync
import BytesTesting
import Darwin
import Synchronization
import Testing

/// Tasks on a thread that has a loop of its own: the one that waits for all sockets, and one made here.
struct LoopJobsTests {
    /// A loop that does what's left whenever it's woken, until it's told to stop.
    private final class Loop: TaskExecutor {
        let jobs = LoopJobs(), isStopped = Atomic(false), turnCount = Atomic(0)
        private let (turns, turned) = AsyncStream<Void>.makeStream()

        func enqueue(_ job: consuming ExecutorJob) { jobs.leave(UnownedJob(job)) }

        func start() {
            let isStarted = startDetachedThread { [self] in
                guard var queue = EventQueue() else { return jobs.close() }
                jobs.open(waking: queue.waker.wake)
                while !isStopped.load(ordering: .relaxed) {
                    let isBusy = unsafe jobs.run(on: asUnownedTaskExecutor())
                    turnCount.add(1, ordering: .relaxed)
                    if !isStopped.load(ordering: .relaxed) { _ = queue.wait(until: isBusy ? Deadline(time: 0) : .none) }
                }
                jobs.close()
                turned.finish()
            }
            #expect(isStarted)
        }

        /// From a task of its own, so that it looks before it waits.
        func stop() async {
            await Task(executorPreference: self) { self.isStopped.store(true, ordering: .relaxed) }.value
            for await _ in turns {}
        }
    }

    private static var thread: UInt { UInt(bitPattern: pthread_self()) }

    private static func tell(_ descriptor: Int32) {
        var byte: UInt8 = 1
        write(descriptor, &byte, 1)
    }

    /// A socket's readers and their children share one thread, whoever tells them, and other tasks never have it.
    @Test(.ownThreads(timeLimit: .minutes(1))) func `the thread of all sockets`() async throws {
        let here = Self.thread
        let threads = try await withTaskExecutorPreference(SocketReadiness.executor) {
            try await withThrowingTaskGroup(of: [UInt].self) { group in
                for index in 0..<20 {
                    group.addTask {
                        var ends: [Int32] = [-1, -1], threads = [Self.thread], byte: UInt8 = 0
                        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
                        defer { for end in ends { close(end) } }
                        let other = ends[1], readiness = try #require(SocketReadiness(ends[0]))
                        defer { readiness.end() }
                        for turn in 0..<10 {
                            // (By another thread, or by this one.)
                            if (index + turn).isMultiple(of: 2) { Task { Self.tell(other) } } else { Self.tell(other) }
                            #expect(await readiness.waitUntilReadable() == .ready)
                            #expect(read(ends[0], &byte, 1) == 1)
                            threads.append(Self.thread)
                            await Task.yield()
                            threads.append(Self.thread)
                        }
                        return threads
                    }
                }
                return try await group.reduce(into: Set<UInt>()) { $0.formUnion($1) }
            }
        }
        #expect(threads.count == 1 && !threads.contains(here))
    }

    /// Tasks that never have enough don't keep the loop from its sockets, nor from times.
    @Test(.ownThreads(timeLimit: .minutes(1))) func `tasks without an end`() async throws {
        let (calls, called) = AsyncStream<Void>.makeStream(), readiness = try #require(SocketReadiness { _ in called.finish() })
        let isCalled = Atomic(false)
        async let count = withTaskExecutorPreference(SocketReadiness.executor) {
            var count = 0
            while !isCalled.load(ordering: .relaxed) {
                await Task.yield()
                count += 1
            }
            return count
        }
        readiness.call(at: 1)
        for await _ in calls {}
        isCalled.store(true, ordering: .relaxed)
        #expect(await count >= 0)
        readiness.end()
    }

    /// Without a queue there's no thread, and the tasks run all the same.
    @Test(.ownThreads(timeLimit: .minutes(1))) func `no thread to be had`() async {
        let poller = SocketPoller {
            errno = EMFILE
            return -1
        }
        let sum = await withTaskExecutorPreference(poller) {
            await withTaskGroup(of: Int.self) { group in
                for index in 0..<100 { group.addTask { await Task.yield(); return index } }
                return await group.reduce(0, +)
            }
        }
        #expect(sum == 4950)
    }

    /// Jobs left before there's a thread wait for it, and those left after its end, by tasks that began there, are done elsewhere.
    @Test(.ownThreads(timeLimit: .minutes(1))) func `before and after`() async {
        let loop = Loop(), (gate, opened) = AsyncStream<Void>.makeStream(), (passed, passes) = AsyncStream<Void>.makeStream()
        let task = Task(executorPreference: loop) {
            let first = loop.jobs.isOnThread
            passes.finish()
            for await _ in gate {}
            await Task.yield()
            return (first, loop.jobs.isOnThread)
        }
        loop.start()
        for await _ in passed {}
        await loop.stop()
        #expect(!loop.jobs.isOnThread)
        opened.finish()
        let (first, last) = await task.value
        #expect(first && !last)
        // One that begins after it.
        #expect(await !Task(executorPreference: loop) { loop.jobs.isOnThread }.value)
    }

    /// A job that's left from elsewhere has the loop's wait end. Jobs that take long leave it a turn before the next, whether they're all there at once or one leaves the other.
    @Test(.ownThreads(timeLimit: .minutes(1))) func `waits that end`() async {
        let loop = Loop()
        loop.start()
        for index in 0..<100 { #expect(await Task(executorPreference: loop) { index }.value == index) }
        func work() {
            let end = now() + 300_000
            while now() < end {}
        }
        for isOneTask in [false, true] {
            let before = loop.turnCount.load(ordering: .relaxed)
            await withTaskExecutorPreference(loop) {
                await withDiscardingTaskGroup { group in
                    if isOneTask {
                        group.addTask {
                            for _ in 0..<12 {
                                work()
                                await Task.yield()
                            }
                        }
                    } else { for _ in 0..<12 { group.addTask { work() } } }
                }
            }
            // (The first two share one: the time counts from the second.)
            #expect(loop.turnCount.load(ordering: .relaxed) - before >= 6)
        }
        await loop.stop()
    }
}
