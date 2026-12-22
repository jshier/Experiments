import BytesAsync
import BytesTesting
import Synchronization
import Testing

/// `checkEach`: what a verification of any format does with its items, whatever a check is.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct CheckEachTests {
    struct Damage: Error, Equatable {
        let item: Int
    }

    /// Items of given sizes (`nil`: nothing to check), and what checking one does.
    struct Items: ItemChecker {
        /// A worker's state, noncopyable as a decoder's may be: the items it checked.
        struct State: ~Copyable {
            var items: [Int] = []
        }

        let sizes: [UInt64?]
        let body: @Sendable (_ item: Int, _ before: [Int]) async -> ItemCheck<Damage>

        var itemCount: Int { sizes.count }
        func size(of item: Int) -> UInt64? { sizes[item] }
        func makeState() -> State { State() }
        nonisolated(nonsending) func check(_ item: Int, with state: inout State) async -> ItemCheck<Damage> {
            defer { state.items.append(item) }
            return await body(item, state.items)
        }
    }

    static let mebibyte: UInt64 = 1 << 20

    static func until(_ condition: () -> Bool) async {
        while !condition(), !Task.isCancelled {
            await Task.yield()
        }
    }

    /// Every item with something to check is checked once; what fails comes back in the items' order, not the checks'.
    @Test(arguments: [1, 2, 8, 200]) func failuresComeInTheItemsOrder(workers: Int) async throws {
        // Sizes in no order, every fifth item without anything to check.
        let sizes = (0..<100).map { $0 % 5 == 4 ? nil : UInt64($0 * 37 % 101) * Self.mebibyte / 10 }
        let visits = Mutex([Int](repeating: 0, count: 100))
        let failures = try #require(await checkEach(Items(sizes: sizes) { item, _ in
            visits.withLock { $0[item] += 1 }
            return item % 3 == 0 ? .failed(Damage(item: item)) : .intact
        }, workers: workers))
        let expected = (0..<100).filter { $0 % 5 != 4 && $0 % 3 == 0 }
        #expect(failures.map(\.item) == expected)
        #expect(failures.map(\.error) == expected.map(Damage.init))
        #expect(visits.withLock { $0 } == sizes.map { $0 == nil ? 0 : 1 })
    }

    @Test func nothingToCheckIsIntact() async {
        for sizes in [[], [nil, nil]] as [[UInt64?]] {
            let failures = await checkEach(Items(sizes: sizes) { item, _ in .failed(Damage(item: item)) }, workers: 4)
            #expect(failures?.isEmpty == true)
        }
    }

    /// One worker asked for, or too little to share: in order, in the calling task, with one state.
    @Test(arguments: [(1, mebibyte), (0, mebibyte), (8, 100)]) func oneWorkerRunsInTheCallingTask(workers: Int, size: UInt64) async {
        // Unsafe: the running task's handle. Safe: only hashed, during the call.
        @Sendable func task() -> Int { unsafe withUnsafeCurrentTask { unsafe $0.hashValue } }
        let own = task()
        let failures = await checkEach(Items(sizes: Array(repeating: size, count: 10)) { item, before in
            task() == own && before == Array(0..<item) ? .intact : .failed(Damage(item: item))
        }, workers: workers)
        #expect(failures?.isEmpty == true, "\(String(describing: failures))")
    }

    /// The largest item is claimed first: here it's the last, and every other check waits until it has started.
    @Test func theLargestGoesFirst() async {
        let started = Atomic(false)
        let failures = await checkEach(Items(sizes: Array(repeating: Self.mebibyte, count: 20) + [2 * Self.mebibyte]) { item, _ in
            if item == 20 { started.store(true, ordering: .relaxed) }
            await Self.until { started.load(ordering: .relaxed) || Task.isCancelled }
            return .intact
        }, workers: 2)
        #expect(failures?.isEmpty == true)
    }

    /// Sizes no file has don't overflow, and take no more workers than asked.
    @Test func hostileSizesSaturate() async {
        let failures = await checkEach(Items(sizes: Array(repeating: .max, count: 5)) { item, _ in .failed(Damage(item: item)) }, workers: 3)
        #expect(failures?.map(\.item) == Array(0..<5))
    }

    /// What `checkEach` returns in a task cancelled before it starts, or as soon as `cancels` holds.
    static func result(_ items: Items, workers: Int, cancelledWhen cancels: (() -> Bool)?) async -> [ItemFailure<Damage>]? {
        await withTaskGroup(of: [ItemFailure<Damage>]?.self) { group in
            if cancels == nil { group.cancelAll() }
            group.addTask { await checkEach(items, workers: workers) }
            if let cancels {
                await until(cancels)
                group.cancelAll()
            }
            return await group.next()!
        }
    }

    /// Cancelled before it starts, or while an item is checked with others left: no result.
    @Test(arguments: [1, 4], [nil, 0, 5]) func cancelledWithItemsLeft(workers: Int, at: Int?) async {
        let started = Atomic(false)
        let items = Items(sizes: Array(repeating: Self.mebibyte, count: 40)) { item, _ in
            if item == at { started.store(true, ordering: .relaxed) }
            // From that item on nothing ends until the cancellation has come.
            await Self.until { item < at ?? 0 || Task.isCancelled }
            return .failed(Damage(item: item))
        }
        let failures = await Self.result(items, workers: workers, cancelledWhen: at == nil ? nil : { started.load(ordering: .relaxed) })
        #expect(failures == nil, "\(String(describing: failures))")
    }

    /// Cancelled while the last items are checked: everything was, and what was found stands.
    @Test(arguments: [1, 4]) func cancelledDuringTheLast(workers: Int) async {
        let started = Atomic(0)
        let items = Items(sizes: Array(repeating: Self.mebibyte, count: 4)) { item, _ in
            started.add(1, ordering: .relaxed)
            // One worker's last item, or each of the four workers' only one.
            if item == 3 || workers == 4 { await Self.until { Task.isCancelled } }
            return .failed(Damage(item: item))
        }
        let failures = await Self.result(items, workers: workers, cancelledWhen: { started.load(ordering: .relaxed) == 4 })
        #expect(failures?.map(\.item) == [0, 1, 2, 3])
    }

    /// A check that stopped says nothing of its item: no result, though the task goes on.
    @Test(arguments: [1, 4]) func aStoppedCheckIsNoResult(workers: Int) async {
        let failures = await checkEach(Items(sizes: Array(repeating: Self.mebibyte, count: 10)) { item, _ in item == 3 ? .stopped : .intact }, workers: workers)
        #expect(failures == nil)
    }
}
