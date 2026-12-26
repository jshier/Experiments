internal import BytesSockets
internal import Darwin

/// Waits until a stream has enough to be worth waking for.
///
/// Every wake-up costs the receiver a wait and a call, and the system much more: a sender gets an acknowledgement for each, and a turn to answer it. So a
/// stream is watched for as many bytes as come in a little while at its rate, and served without them when that while is over.
struct GatheredReceiving {
    /// The most waited for in one stream, and for how long, in nanoseconds.
    static let largest = 1 << 20, longestWait: UInt64 = 1_000_000

    /// The most for each: what its buffer never holds is never there.
    private let limits: [Int]
    private var batching: [ReceiveBatching]
    /// What each stream is watched for; 1 for any.
    private var marks: [Int]
    /// When each was served last.
    private var times: [UInt64]
    private var byteCounts: [Int]

    init(limits: [Int]) {
        self.limits = limits
        batching = Array(repeating: ReceiveBatching(largest: Self.largest, longestWait: Self.longestWait), count: limits.count)
        marks = Array(repeating: 1, count: limits.count)
        times = Array(repeating: 0, count: limits.count)
        byteCounts = Array(repeating: 0, count: limits.count)
    }

    /// When the first stream that's watched for more than any byte is to be served without them.
    fileprivate var deadline: Deadline {
        var first = UInt64.max
        for index in marks.indices where marks[index] > 1 { first = min(first, times[index] &+ Self.longestWait) }
        return first == .max ? .none : Deadline(time: first)
    }

    fileprivate func isOverdue(_ index: Int, at time: UInt64) -> Bool { marks[index] > 1 && time >= times[index] &+ Self.longestWait }

    /// After a stream was served.
    ///
    /// - Returns: What it's to be watched for, if that's something else than before.
    fileprivate mutating func didServe(_ index: Int, byteCount: Int, wasFull: Bool, at time: UInt64) -> Int? {
        let old = marks[index]
        if old > 1 { batching[index].didWait(for: old, wasFull: wasFull) }
        byteCounts[index] &+= byteCount
        times[index] = time
        let mark = byteCount == 0 ? 1 : batching[index].mark(expecting: limits[index], total: byteCounts[index], now: time)
        guard mark != old else { return nil }
        marks[index] = mark
        return mark
    }
}

extension TransferWorker {
    /// Serves the streams until the test is over.
    ///
    /// - Parameters:
    ///   - didWake: Called after every wait.
    ///   - take: Takes what a stream has, and returns how many bytes that was; `nil` when nothing more will come.
    func receive(didWake: () -> Void = {}, take: (Int) -> Int?) {
        // A datagram that finds the buffer full is lost: there's always room for three times as much as is waited for. (TCP's buffer grows by itself, unless
        // somebody gave its size.)
        var gathering = GatheredReceiving(limits: streams.map { stream in
            guard plan.isDatagrams || plan.windowByteCount > 0 else { return GatheredReceiving.largest }
            return min(Int(SocketOptions.value(stream.descriptor, SOL_SOCKET, SO_RCVBUF) ?? 0) / 4, GatheredReceiving.largest)
        })
        var isOpen = [Bool](repeating: true, count: streams.count), openCount = streams.count
        for stream in streams { queue.watchReading(stream.descriptor, true) }

        func serve(_ index: Int, wasFull: Bool) {
            guard isOpen[index] else { return }
            guard let byteCount = take(index) else {
                isOpen[index] = false
                openCount -= 1
                if openCount == 0 { control.finishWorker() }
                queue.watchReading(streams[index].descriptor, false)
                // (Nothing is waited for any more.)
                _ = gathering.didServe(index, byteCount: 0, wasFull: wasFull, at: now())
                return
            }
            if let mark = gathering.didServe(index, byteCount: byteCount, wasFull: wasFull, at: now()) { queue.watchReading(streams[index].descriptor, atLeast: mark) }
        }

        while !control.isStopping {
            let deadline = gathering.deadline, count = queue.wait(until: deadline)
            didWake()
            for index in 0..<count {
                if case let .readable(descriptor)? = queue.event(at: index), let index = self.index(of: descriptor) { serve(index, wasFull: true) }
            }
            guard !deadline.isNone else { continue }
            // One stream's bytes don't keep another's waiting.
            let time = now()
            for index in streams.indices where gathering.isOverdue(index, at: time) { serve(index, wasFull: false) }
        }
        // What has come was sent in the test.
        for index in streams.indices where isOpen[index] { _ = take(index) }
    }
}
