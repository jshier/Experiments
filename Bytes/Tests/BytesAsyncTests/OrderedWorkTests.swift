import Bytes
import BytesAsync
import BytesTesting
import Synchronization
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The segment buffer pool, the byte budgets, `forEachClaimed`, and `withBackgroundWork`: orders forced with gates
/// (a task is started, and the test waits until it's queued) rather than repetition.
@Suite(.timeLimit(.minutes(1))) struct OrderedWorkTests {
    /// Yields until `condition` holds: a task started earlier has reached its wait.
    static func until(_ condition: () -> Bool) async {
        while !condition() {
            await Task.yield()
        }
    }

    /// What happened, in order, across tasks.
    final class Log: Sendable {
        let entries = Mutex<[String]>([])

        func add(_ entry: String) {
            entries.withLock { $0.append(entry) }
        }

        var all: [String] {
            entries.withLock { $0 }
        }
    }

    // MARK: AsyncSegmentBufferPool

    /// A later segment that asks first waits for the earlier one's reservation, though there's room for both.
    @Test func poolReservesInSegmentOrder() async {
        let pool = AsyncSegmentBufferPool(segments: 3, bufferSize: 64, capacity: 8, maximumReservation: 2)
        let log = Log()
        await withDiscardingTaskGroup { group in
            group.addTask {
                #expect(await pool.reserve(2, count: 2))
                log.add("2")
            }
            group.addTask {
                #expect(await pool.reserve(1, count: 2))
                log.add("1")
            }
            await Self.until { pool.waiting.reservations == 2 }
            #expect(log.all.isEmpty)
            #expect(await pool.reserve(0, count: 2))
            log.add("0")
        }
        // (The order of the log after that is the tasks' resumption, not the grants': both were still queued above.)
        #expect(Set(log.all) == ["0", "1", "2"])
        #expect(pool.counts.unreserved == 2)
    }

    /// A reservation waits for room: the earlier segment's unused buffers come back when it finishes, and its used
    /// ones as they're released; buffers are made on first use only.
    @Test func poolReservationsWaitForRoom() async {
        let pool = AsyncSegmentBufferPool(segments: 2, bufferSize: 64, capacity: 2, maximumReservation: 2)
        #expect(await pool.reserve(0, count: 2))
        let first = await pool.acquire(0)
        let second = await pool.acquire(0)
        #expect(first != nil && second != nil && first != second)
        #expect(pool.counts.made == 2 && pool.counts.unreserved == 0)
        await withDiscardingTaskGroup { group in
            group.addTask {
                #expect(await pool.reserve(1, count: 2))
            }
            await Self.until { pool.waiting.reservations == 1 }
            // Finished with both buffers in use: nothing comes back yet. (Each step wakes segment 1 to look again: it
            // queues itself again.)
            pool.finish(0)
            await Self.until { pool.waiting.reservations == 1 }
            #expect(pool.counts.unreserved == 0)
            // One released after finishing goes to the pool: not enough for segment 1's two.
            pool.release(first!, segment: 0)
            await Self.until { pool.waiting.reservations == 1 }
            #expect(pool.counts.unreserved == 1)
            // The second: segment 1 gets its turn.
            pool.release(second!, segment: 0)
        }
        #expect(pool.counts.unreserved == 0)
        // Its buffers are the two already made.
        let reused = await pool.acquire(1)
        #expect(reused != nil && pool.counts.made == 2)
    }

    /// A segment cycles its reservation: a third buffer waits for one of its two to be released, and gets that one.
    @Test func poolCyclesASegmentsBuffers() async {
        let pool = AsyncSegmentBufferPool(segments: 1, bufferSize: 128, capacity: 4, maximumReservation: 2)
        #expect(pool.maximumReservation == 2 && pool.bufferSize == 128)
        #expect(await pool.reserve(0, count: 2)) // The caller applies `maximumReservation`.
        let a = await pool.acquire(0)!
        let b = await pool.acquire(0)!
        #expect(pool.storage(a).byteCount == 128)
        await withDiscardingTaskGroup { group in
            group.addTask {
                let c = await pool.acquire(0)
                #expect(c == b)
            }
            await Self.until { pool.waiting.buffers == 1 }
            pool.release(b, segment: 0)
        }
        pool.finish(0)
        #expect(pool.counts.unreserved == 4 - 1 - 1) // `a` and the reacquired `b` still in use.
        pool.release(a, segment: 0)
        pool.release(b, segment: 0)
        #expect(pool.counts.unreserved == 4 && pool.counts.made == 2)
    }

    /// Closing wakes the reservation and buffer waiters both, and every later call fails; releases still count.
    @Test func closingThePoolWakesEveryWaiter() async {
        let pool = AsyncSegmentBufferPool(segments: 3, bufferSize: 64, capacity: 1, maximumReservation: 1)
        #expect(await pool.reserve(0, count: 1))
        let held = await pool.acquire(0)!
        await withDiscardingTaskGroup { group in
            group.addTask {
                #expect(await pool.acquire(0) == nil)
            }
            group.addTask {
                #expect(await pool.reserve(2, count: 1) == false)
            }
            group.addTask {
                #expect(await pool.reserve(1, count: 1) == false)
            }
            await Self.until { pool.waiting == (2, 1) }
            pool.close()
        }
        #expect(pool.waiting == (0, 0))
        #expect(await pool.acquire(0) == nil)
        pool.release(held, segment: 0)
        pool.finish(0)
        #expect(pool.counts.unreserved == 1)
    }

    /// Waits aren't cancellable: a cancelled task stays queued until the pool closes.
    @Test func poolWaitsOutlastCancellation() async {
        let pool = AsyncSegmentBufferPool(segments: 2, bufferSize: 64, capacity: 1, maximumReservation: 1)
        let waiter = Task {
            await pool.reserve(1, count: 1)
        }
        await Self.until { pool.waiting.reservations == 1 }
        waiter.cancel()
        for _ in 0..<100 {
            await Task.yield()
        }
        #expect(pool.waiting.reservations == 1)
        pool.close()
        #expect(await waiter.value == false)
    }

    /// The bound in its tightest form: one buffer in all, decoders in parallel, a consumer taking segments in order.
    /// Every segment's chunks arrive, in order, without a deadlock.
    @Test(arguments: [1, 2, 3]) func aPoolOfOneMakesProgress(capacity: Int) async {
        let segments = 12, chunks = 3
        let pool = AsyncSegmentBufferPool(segments: segments, bufferSize: 64, capacity: capacity, maximumReservation: 1)
        // Published chunks: (segment, chunk) → buffer.
        let published = Mutex<[Int: Int32]>([:])
        let consumed = Atomic<Int>(0)
        await withDiscardingTaskGroup { group in
            group.addTask {
                // The consumer: every segment's chunks in order, released once used.
                for segment in 0..<segments {
                    for chunk in 0..<chunks {
                        var buffer: Int32?
                        while buffer == nil {
                            buffer = published.withLock { $0.removeValue(forKey: segment * chunks + chunk) }
                            if buffer == nil { await Task.yield() }
                        }
                        pool.release(buffer!, segment: segment)
                        consumed.add(1, ordering: .relaxed)
                    }
                }
            }
            await forEachClaimed(segments, workers: 4, state: { () }) { segment, _ in
                guard await pool.reserve(segment, count: min(chunks, pool.maximumReservation)) else { return }
                defer { pool.finish(segment) }
                for chunk in 0..<chunks {
                    guard let buffer = await pool.acquire(segment) else { return }
                    published.withLock { $0[segment * chunks + chunk] = buffer }
                }
            }
        }
        #expect(consumed.load(ordering: .relaxed) == segments * chunks)
        #expect(pool.counts.made <= capacity && pool.counts.unreserved == capacity)
    }

    /// A segment with nothing to decode takes its turn with 0 buffers and finishes: later segments go on, with every
    /// buffer.
    @Test func anEmptySegmentPassesItsTurn() async {
        let pool = AsyncSegmentBufferPool(segments: 3, bufferSize: 64, capacity: 2, maximumReservation: 2)
        await withDiscardingTaskGroup { group in
            group.addTask {
                #expect(await pool.reserve(1, count: 2))
                let buffer = await pool.acquire(1)
                #expect(buffer != nil)
                pool.release(buffer!, segment: 1)
                pool.finish(1)
            }
            await Self.until { pool.waiting.reservations == 1 }
            #expect(await pool.reserve(0, count: 0))
            pool.finish(0)
        }
        #expect(await pool.reserve(2, count: 2))
        pool.finish(2)
        #expect(pool.counts.unreserved == 2 && pool.counts.made == 1)
    }

    /// A second reservation (granted or still waiting), or a buffer without one, would wait forever: they trap.
    @Test func poolMisuseTraps() async {
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let pool = AsyncSegmentBufferPool(segments: 2, bufferSize: 64, capacity: 2, maximumReservation: 1)
            _ = await pool.reserve(0, count: 1)
            _ = await pool.reserve(0, count: 1)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let pool = AsyncSegmentBufferPool(segments: 2, bufferSize: 64, capacity: 2, maximumReservation: 1)
            // Segment 1 waits for segment 0's turn; a second request for it traps rather than queue too.
            let first = Task { await pool.reserve(1, count: 1) }
            await Self.until { pool.waiting.reservations == 1 }
            _ = await pool.reserve(1, count: 1)
            _ = await first.value
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let pool = AsyncSegmentBufferPool(segments: 2, bufferSize: 64, capacity: 2, maximumReservation: 1)
            _ = await pool.acquire(0)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let pool = AsyncSegmentBufferPool(segments: 2, bufferSize: 64, capacity: 2, maximumReservation: 1)
            _ = await pool.reserve(0, count: 1)
            pool.finish(0)
            _ = await pool.acquire(0)
        }
    }

    // MARK: The byte budgets

    /// Tickets are granted in their order, whatever order they ask in; a passed ticket lets later ones go first.
    @Test func orderedBudgetGrantsInTicketOrder() async {
        let budget = AsyncOrderedByteBudget(capacity: 100)
        let log = Log()
        await withDiscardingTaskGroup { group in
            group.addTask {
                #expect(await budget.acquire(3, bytes: 10))
                log.add("3")
            }
            group.addTask {
                #expect(await budget.acquire(1, bytes: 10))
                log.add("1")
            }
            await Self.until { budget.waiting == 2 }
            // Ticket 2 needs nothing: passed before its turn.
            budget.pass(2)
            #expect(budget.waiting == 2 && log.all.isEmpty)
            #expect(await budget.acquire(0, bytes: 10))
            log.add("0")
        }
        #expect(Set(log.all) == ["0", "1", "3"])
        #expect(budget.largestHeld == 30)
        budget.release(30)
        // Ticket 4 goes straight through.
        #expect(await budget.acquire(4, bytes: 100))
        #expect(budget.largestHeld == 100)
    }

    /// A ticket that doesn't fit waits, and holds back later tickets that would; a request over the capacity is granted
    /// alone, once nothing is held.
    @Test func orderedBudgetWaitsForRoomAndGrantsOversizedAlone() async {
        let budget = AsyncOrderedByteBudget(capacity: 10)
        #expect(await budget.acquire(0, bytes: 6))
        await withDiscardingTaskGroup { group in
            group.addTask {
                #expect(await budget.acquire(1, bytes: 25))
            }
            group.addTask {
                #expect(await budget.acquire(2, bytes: 1))
            }
            await Self.until { budget.waiting == 2 }
            budget.release(6)
            // Ticket 1 alone (25 of 10), then ticket 2 waits for it.
            await Self.until { budget.waiting == 1 }
            #expect(budget.largestHeld == 25)
            budget.release(25)
        }
        #expect(budget.largestHeld == 25)
    }

    /// `tryAcquire` takes free bytes at once, outside ticket order; it's refused when they don't fit (never alone past
    /// the capacity), while the ticket whose turn it is waits for room (that room is the ticket's), and once closed.
    @Test func orderedBudgetTakesFreeBytesWithoutWaiting() async {
        let budget = AsyncOrderedByteBudget(capacity: 10)
        #expect(await budget.acquire(0, bytes: 4))
        #expect(budget.tryAcquire(bytes: 5))
        #expect(budget.largestHeld == 9)
        #expect(!budget.tryAcquire(bytes: 2))
        #expect(!budget.tryAcquire(bytes: 11))
        await withDiscardingTaskGroup { group in
            // Ticket 1 waits for 3: free bytes are its, so a take of 1 (which would fit) is refused until it's granted.
            group.addTask { #expect(await budget.acquire(1, bytes: 3)) }
            await Self.until { budget.waiting == 1 }
            #expect(!budget.tryAcquire(bytes: 1))
            budget.release(5)
            await Self.until { budget.waiting == 0 }
        }
        // 4 + 3 held: 3 free.
        #expect(budget.tryAcquire(bytes: 3))
        #expect(!budget.tryAcquire(bytes: 1))
        budget.release(10)
        #expect(budget.tryAcquire(bytes: 10))
        budget.release(10)
        budget.close()
        #expect(!budget.tryAcquire(bytes: 1))
    }

    /// Closing wakes every waiter with `false`, and later requests get `false`.
    @Test func closingABudgetWakesEveryWaiter() async {
        let ordered = AsyncOrderedByteBudget(capacity: 1)
        let fifo = AsyncByteBudget(capacity: 1)
        #expect(await ordered.acquire(0, bytes: 1))
        #expect(await fifo.acquire(bytes: 1))
        await withDiscardingTaskGroup { group in
            group.addTask { #expect(await ordered.acquire(1, bytes: 1) == false) }
            group.addTask { #expect(await ordered.acquire(2, bytes: 1) == false) }
            group.addTask { #expect(await fifo.acquire(bytes: 1) == false) }
            await Self.until { ordered.waiting == 2 && fifo.waiting == 1 }
            ordered.close()
            fifo.close()
        }
        #expect(await ordered.acquire(3, bytes: 0) == false)
        #expect(await fifo.acquire(bytes: 0) == false)
    }

    /// Arrival order: a small request after a large waiting one waits behind it, though it would fit.
    @Test func byteBudgetGrantsInArrivalOrder() async {
        let budget = AsyncByteBudget(capacity: 10)
        #expect(budget.capacity == 10)
        #expect(await budget.acquire(bytes: 8))
        let log = Log()
        await withDiscardingTaskGroup { group in
            group.addTask {
                #expect(await budget.acquire(bytes: 5))
                log.add("5")
            }
            await Self.until { budget.waiting == 1 }
            group.addTask {
                #expect(await budget.acquire(bytes: 1))
                log.add("1")
            }
            await Self.until { budget.waiting == 2 }
            #expect(log.all.isEmpty)
            budget.release(8)
        }
        // Both granted once the 8 came back (the 1 didn't overtake the 5: both were queued above).
        #expect(Set(log.all) == ["5", "1"])
        #expect(budget.largestHeld == 8)
    }

    /// Waits aren't cancellable: a cancelled task stays queued until the budget closes.
    @Test func budgetWaitsOutlastCancellation() async {
        let budget = AsyncOrderedByteBudget(capacity: 1)
        let waiter = Task {
            await budget.acquire(1, bytes: 1)
        }
        await Self.until { budget.waiting == 1 }
        waiter.cancel()
        for _ in 0..<100 {
            await Task.yield()
        }
        #expect(budget.waiting == 1)
        budget.close()
        #expect(await waiter.value == false)
    }

    /// A ticket used twice (granted, passed, or still waiting), or after its turn, traps: its wait would never end.
    @Test func ticketMisuseTraps() async {
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let budget = AsyncOrderedByteBudget(capacity: 10)
            let first = Task { await budget.acquire(1, bytes: 1) }
            await Self.until { budget.waiting == 1 }
            _ = await budget.acquire(1, bytes: 1)
            _ = await first.value
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let budget = AsyncOrderedByteBudget(capacity: 10)
            let first = Task { await budget.acquire(1, bytes: 1) }
            await Self.until { budget.waiting == 1 }
            budget.pass(1)
            _ = await first.value
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let budget = AsyncOrderedByteBudget(capacity: 10)
            _ = await budget.acquire(0, bytes: 1)
            _ = await budget.acquire(0, bytes: 1)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let budget = AsyncOrderedByteBudget(capacity: 10)
            budget.pass(1)
            budget.pass(1)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let budget = AsyncOrderedByteBudget(capacity: 10)
            budget.pass(0)
            _ = await budget.acquire(0, bytes: 1)
        }
    }

    // MARK: forEachClaimed

    /// A worker's state: noncopyable, as a decoder's may be.
    struct Tally: ~Copyable {
        var items: [Int] = []
    }

    /// Every item is claimed exactly once, each worker's in increasing order, for no items, one, and many, with one
    /// worker (inline, in order) and many; one result per worker that ran, each with an item.
    @Test(arguments: [(0, 1), (0, 4), (1, 1), (1, 4), (7, 1), (100, 1), (100, 4), (100, 200)])
    func everyItemClaimedOnce(count: Int, workers: Int) async {
        let results = await forEachClaimed(count, workers: workers, state: { Tally() }) { index, tally in
            tally.items.append(index)
        } finish: { tally in
            tally.items
        }
        #expect(results.count <= min(max(workers, 1), count))
        #expect(count == 0 || !results.isEmpty)
        #expect(results.allSatisfy { !$0.isEmpty })
        #expect(results.joined().sorted() == Array(0..<count))
        for items in results {
            #expect(items == items.sorted())
        }
        if workers == 1, count > 0 {
            #expect(results == [Array(0..<count)])
        }
        // The form without results.
        let seen = Atomic<Int>(0)
        await forEachClaimed(count, workers: workers, state: { Tally() }) { _, _ in
            seen.add(1, ordering: .relaxed)
        }
        #expect(seen.load(ordering: .relaxed) == count)
    }

    /// A worker starts only with an item: when the first workers claim every item before the rest start (items far
    /// faster than starting a task), no worker runs without one, and only the workers that ran made a state.
    @Test(.ownThreads(timeLimit: .minutes(1))) func noWorkerStartsWithoutAnItem() async {
        for _ in 0..<50 {
            let states = Atomic<Int>(0)
            let results = await forEachClaimed(64, workers: 64, state: { () -> Tally in
                states.add(1, ordering: .relaxed)
                return Tally()
            }) { index, tally in
                tally.items.append(index)
            } finish: { tally in
                tally.items
            }
            #expect(results.allSatisfy { !$0.isEmpty })
            #expect(states.load(ordering: .relaxed) == results.count)
            #expect(results.joined().sorted() == Array(0..<64))
        }
    }

    /// Cancelled before the first claim or while a worker waits where cancellation can't reach: `onCancel` runs once
    /// and wakes it, and every item is still claimed, each seeing the cancellation (more workers than items too).
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1, 4, 32]) func cancellationDoesntStopTheClaims(workers: Int) async {
        for cancelFirst in [true, false] {
            let pool = AsyncIndexPool(count: 1)
            let held = await pool.acquire()
            let cancels = Atomic<Int>(0), visited = Atomic<Int>(0), sawCancellation = Atomic<Int>(0)
            let started = Atomic<Bool>(false)
            let run = Task {
                if cancelFirst {
                    // Wait for the cancellation to be in place before running.
                    while !Task.isCancelled {
                        await Task.yield()
                    }
                }
                await forEachClaimed(20, workers: workers, state: { () }, onCancel: {
                    cancels.add(1, ordering: .relaxed)
                    pool.close()
                }) { index, _ in
                    started.store(true, ordering: .relaxed)
                    visited.add(1, ordering: .relaxed)
                    // An uncancellable wait: only `onCancel` closing the pool ends it.
                    if index == 0, let index = await pool.acquire() { pool.release(index) }
                    if Task.isCancelled { sawCancellation.add(1, ordering: .relaxed) }
                }
            }
            if !cancelFirst {
                await Self.until { started.load(ordering: .relaxed) }
            }
            run.cancel()
            await run.value
            #expect(cancels.load(ordering: .relaxed) == 1)
            #expect(visited.load(ordering: .relaxed) == 20)
            // Cancelled first, every item sees it; cancelled midway, at least those after the waiting one (other workers
            // may have run the rest before).
            let saw = sawCancellation.load(ordering: .relaxed)
            #expect(cancelFirst ? saw == 20 : saw >= 1)
            pool.release(held!)
        }
    }

    // MARK: withBackgroundWork

    enum Failure: Error, Equatable { case planning }

    /// The body returns: the work is awaited before the call returns, and `stop` isn't called.
    @Test func backgroundWorkIsAwaited() async {
        let done = Atomic<Bool>(false), stopped = Atomic<Bool>(false)
        let value = await withBackgroundWork {
            for _ in 0..<50 {
                await Task.yield()
            }
            done.store(true, ordering: .relaxed)
        } stoppingWith: {
            stopped.store(true, ordering: .relaxed)
        } _: {
            42
        }
        #expect(value == 42 && done.load(ordering: .relaxed) && !stopped.load(ordering: .relaxed))
    }

    /// The body throws while the work waits where cancellation can't reach: `stop` ends the wait, then the typed error
    /// comes out.
    @Test func throwingStopsTheWork() async {
        let pool = AsyncIndexPool(count: 1)
        let held = await pool.acquire()
        let workEnded = Atomic<Bool>(false)
        do throws(Failure) {
            _ = try await withBackgroundWork {
                #expect(await pool.acquire() == nil)
                workEnded.store(true, ordering: .relaxed)
            } stoppingWith: {
                let ended = workEnded.load(ordering: .relaxed)
                #expect(!ended)
                pool.close()
            } _: { () throws(Failure) in
                await Self.until { pool.waiting == 1 }
                throw .planning
            }
            Issue.record("expected a throw")
        } catch {
            #expect(error == .planning && workEnded.load(ordering: .relaxed))
        }
        pool.release(held!)
    }

    /// Cancelling the calling task reaches the work (a child task); a noncopyable result comes through.
    @Test func cancellationReachesTheWork() async {
        let run = Task {
            await withBackgroundWork {
                while !Task.isCancelled {
                    await Task.yield()
                }
            } stoppingWith: {
                Issue.record("stop is for a throw")
            } _: {
                Tally(items: [1, 2])
            }.items
        }
        run.cancel()
        #expect(await run.value == [1, 2])
    }
}
