import BytesAsync
import BytesTesting
import Synchronization
import Testing

/// `AsyncEvent`, `FirstFailure`, keyed waiters, and the check-park-recheck wait.
@Suite struct EventsTests {
    /// Every waiter gets the value, whether it waited before the set or came after; a second set changes nothing.
    @Test(.ownThreads(timeLimit: .minutes(1))) func eventWakesEveryWaiter() async {
        let event = AsyncEvent<Int>()
        #expect(event.currentValue == nil)
        await withTaskGroup(of: Int.self) { group in
            for _ in 0..<32 {
                group.addTask { await event.value }
            }
            #expect(event.set(7))
            #expect(!event.set(8))
            for await value in group {
                #expect(value == 7)
            }
        }
        #expect(await event.value == 7)
        #expect(event.currentValue == 7)
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func voidEvent() async {
        let event = AsyncEvent<Void>()
        #expect(!event.isSet)
        async let waited: Void = event.value
        #expect(event.set())
        await waited
        #expect(event.isSet)
        #expect(!event.set())
    }

    @Test func firstFailureKeepsTheFirst() {
        let failures = FirstFailure<CancellationError>()
        #expect(failures.failure == nil)
        #expect(failures.record(CancellationError()))
        #expect(!failures.record(CancellationError()))
        #expect(failures.failure != nil)
    }

    /// Waiters for keys published in random order, many rounds: none is lost (a lost wakeup hangs the test) and each
    /// gets its own key's value. The publisher wakes only the key's waiters, as Native7z's segments do.
    @Test(.ownThreads(timeLimit: .minutes(1))) func keyedWaitsAreNeverLost() async {
        struct State: ~Copyable {
            var values = [Int?](repeating: nil, count: 64)
            var waiters = WaiterQueue<KeyedWaiter<Void>>(capacity: 64)
        }
        for round in 0..<20 {
            let state = Mutex(State())
            let checks = Atomic<Int>(0)
            await withTaskGroup(of: Bool.self) { group in
                for key in 0..<64 {
                    group.addTask {
                        let value = await wait(in: state) { state, isRecheck in
                            if !isRecheck { checks.add(1, ordering: .relaxed) }
                            return state.values[key]
                        } park: { state, continuation in
                            state.waiters.append(KeyedWaiter(key: key, continuation: continuation))
                        }
                        return value == key * 3
                    }
                }
                var order = Array(0..<64)
                var random = UInt64(round + 1)
                for index in order.indices.reversed() {
                    random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    order.swapAt(index, Int(random >> 33) % (index + 1))
                }
                for key in order {
                    let woken = state.withLock { state in
                        state.values[key] = key * 3
                        return state.waiters.removeAll { $0.key == key }
                    }
                    woken.resumeAll()
                    await Task.yield()
                }
                for await matched in group {
                    #expect(matched)
                }
            }
            #expect(checks.load(ordering: .relaxed) >= 64)
        }
    }

    /// `resumeAll(returning:)` resumes every parked task and leaves the queue empty.
    @Test(.ownThreads(timeLimit: .minutes(1))) func resumeAllInOrder() async {
        struct State: ~Copyable {
            var waiters = WaiterQueue<Continuation<Int, Never>>(capacity: 8)
        }
        let state = Mutex(State())
        let parked = AsyncLatch(count: 8)
        let values = Mutex<[Int]>([])
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let value = await BytesAsync.wait(in: state) { state, continuation -> Int? in
                        state.waiters.append(continuation.take()!)
                        parked.arrive()
                        return nil
                    }
                    values.withLock { $0.append(value) }
                }
            }
            await parked.wait()
            let woken = state.withLock { $0.waiters.removeAll() }
            woken.resumeAll(returning: 5)
        }
        #expect(values.withLock { $0 } == Array(repeating: 5, count: 8))
        #expect(state.withLock { $0.waiters.isEmpty })
    }
}
