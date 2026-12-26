public import BytesSockets
internal import Synchronization

/// What the main thread tells the workers of one direction, and what they tell it.
public final class TransferControl: Sendable {
    /// What `budget` and `goal` are when there's no such end.
    static let unlimited = Int.max

    private let stops = Atomic<Bool>(false)
    private let restarts = Atomic<UInt32>(0)
    /// The blocks still to send, all streams together.
    private let budget = Atomic<Int>(unlimited)
    /// The bytes to receive, all streams together, from ``received`` on.
    private let goal = Atomic<Int>(unlimited)
    private let received = Atomic<Int>(0)
    private let _isDone = Atomic<Bool>(false)
    private let workersLeft: Atomic<Int>
    private let waker: EventQueue.Waker

    /// - Parameters:
    ///   - waker: What the main thread waits on.
    ///   - workerCount: How many threads there are.
    public init(waking waker: EventQueue.Waker, workerCount: Int = 1) {
        self.waker = waker
        workersLeft = Atomic(workerCount)
    }

    var isStopping: Bool {
        @inline(__always) get { stops.load(ordering: .relaxed) }
    }

    /// How many times the counts were started again: once, when the omitted part ends.
    package var restartCount: UInt32 {
        @inline(__always) get { restarts.load(ordering: .relaxed) }
    }

    /// Whether everything that was to be sent, or received, has been, or no more can be.
    package var isDone: Bool { _isDone.load(ordering: .acquiring) }

    /// Whether something is left to send, or missing of what was to be received.
    var isShort: Bool {
        let left = budget.load(ordering: .relaxed), goal = goal.load(ordering: .relaxed)
        return left != Self.unlimited && left > 0 || goal != Self.unlimited && received.load(ordering: .relaxed) < goal
    }

    // MARK: The main thread's side

    public func stop() { stops.store(true, ordering: .releasing) }

    /// The test itself begins, with what's to be sent or received in it.
    public func begin(sending blocks: Int?, receiving bytes: Int?, afterOmission: Bool) {
        received.store(0, ordering: .relaxed)
        if let blocks { budget.store(blocks, ordering: .relaxed) }
        if let bytes { goal.store(bytes, ordering: .relaxed) }
        if afterOmission { restarts.add(1, ordering: .releasing) }
    }

    // MARK: The workers'

    /// Takes up to `count` blocks from what's still to send.
    ///
    /// - Returns: How many: 0 when there's nothing left.
    @inline(__always)
    func claim(_ count: Int) -> Int {
        let left = budget.load(ordering: .relaxed)
        return left == Self.unlimited ? count : claim(count, from: left)
    }

    @inline(never)
    private func claim(_ count: Int, from left: Int) -> Int {
        var left = left
        while left != Self.unlimited {
            let taken = min(count, left)
            guard taken > 0 else { return 0 }
            let (exchanged, original) = budget.compareExchange(expected: left, desired: left - taken, ordering: .relaxed)
            if exchanged { return taken }
            left = original
        }
        return count
    }

    /// Gives back blocks that couldn't be sent.
    func giveBack(_ count: Int) {
        var left = budget.load(ordering: .relaxed)
        while left != Self.unlimited {
            let (exchanged, original) = budget.compareExchange(expected: left, desired: left + count, ordering: .relaxed)
            if exchanged { return }
            left = original
        }
    }

    @inline(__always)
    func didReceive(_ byteCount: Int) {
        if goal.load(ordering: .relaxed) != Self.unlimited { count(byteCount) }
    }

    @inline(never)
    private func count(_ byteCount: Int) {
        if received.add(byteCount, ordering: .relaxed).newValue >= goal.load(ordering: .relaxed) { finish() }
    }

    /// Everything is sent or received: the main thread is told, once.
    private func finish() {
        if !_isDone.exchange(true, ordering: .acquiringAndReleasing) { waker.wake() }
    }

    /// One of the threads has nothing left to send, or no stream that something could still come from.
    func finishWorker() {
        if workersLeft.subtract(1, ordering: .acquiringAndReleasing).newValue <= 0 { finish() }
    }

    /// A stream has broken: the main thread looks which.
    func tellFailure() { waker.wake() }
}
