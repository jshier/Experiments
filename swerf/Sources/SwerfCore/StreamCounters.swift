internal import Synchronization

/// What a worker says about one of its streams, for the main thread to read while it goes on.
///
/// Only the worker writes. Bytes are a number by themselves; what's known of datagrams belongs together, and has a number before and after it, so that
/// a reader never sees half of a change.
public final class StreamCounters: Sendable {
    private let _byteCount = Atomic<Int>(0)
    /// Odd while the group is being written.
    private let version = Atomic<UInt32>(0)
    private let packetCount = Atomic<Int>(0), errorCount = Atomic<Int>(0), outOfOrderCount = Atomic<Int>(0), jitter = Atomic<UInt64>(0)
    /// How often jitter was started again (``TransferControl/restartCount``).
    private let restartCount = Atomic<UInt32>(0)
    private let _failure = Atomic<Int32>(0)
    private let _lastTime = Atomic<UInt64>(0)

    public init() {}

    /// Bytes sent, or received.
    public var byteCount: Int { _byteCount.load(ordering: .relaxed) }

    /// The error that ended the stream; 0 for none.
    package var failure: Int32 { _failure.load(ordering: .relaxed) }

    @inline(__always)
    func setByteCount(_ count: Int) { _byteCount.store(count, ordering: .relaxed) }

    func setFailure(_ error: Int32) { _failure.store(error, ordering: .relaxed) }

    /// When the last bytes came; 0 for never.
    var lastTime: UInt64 { _lastTime.load(ordering: .relaxed) }

    @inline(__always)
    func setLastTime(_ time: UInt64) { _lastTime.store(time, ordering: .relaxed) }

    /// A sender's datagrams.
    @inline(__always)
    func setPacketCount(_ count: Int) { packetCount.store(count, ordering: .relaxed) }

    func set(_ statistics: DatagramStatistics, restartCount: UInt32) {
        let next = version.load(ordering: .relaxed) &+ 1
        version.store(next, ordering: .relaxed)
        // Whoever reads one of the values below reads this version too, or a later one.
        atomicMemoryFence(ordering: .releasing)
        packetCount.store(statistics.packetCount, ordering: .relaxed)
        errorCount.store(statistics.errorCount, ordering: .relaxed)
        outOfOrderCount.store(statistics.outOfOrderCount, ordering: .relaxed)
        jitter.store(statistics.jitter.bitPattern, ordering: .relaxed)
        self.restartCount.store(restartCount, ordering: .relaxed)
        version.store(next &+ 1, ordering: .releasing)
    }

    /// What's known of the datagrams, all of one moment.
    ///
    /// - Parameter expected: ``TransferControl/restartCount``: while the worker hasn't seen it, jitter is still the omitted part's, and is given as 0.
    package func statistics(restartCount expected: UInt32) -> DatagramStatistics {
        var result = DatagramStatistics()
        while true {
            let before = version.load(ordering: .acquiring)
            result.packetCount = packetCount.load(ordering: .relaxed)
            result.errorCount = errorCount.load(ordering: .relaxed)
            result.outOfOrderCount = outOfOrderCount.load(ordering: .relaxed)
            result.jitter = restartCount.load(ordering: .relaxed) == expected ? Double(bitPattern: jitter.load(ordering: .relaxed)) : 0
            atomicMemoryFence(ordering: .acquiring)
            if before & 1 == 0, version.load(ordering: .relaxed) == before { return result }
        }
    }
}
