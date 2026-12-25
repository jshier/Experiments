/// When a stream may send, so that it keeps to a rate: what it has sent since the test began never gets ahead of the rate, as iperf3 has it, and
/// a stream that fell behind catches up.
package struct Pacing: Sendable {
    /// What's due in this time goes at once: a wake-up for every datagram costs more than sending it.
    package static let batchNanoseconds = 100_000.0
    /// But no more than this, which is what Linux's segmentation offload sends at once.
    package static let batchByteCount = 64 << 10

    private let start: UInt64
    private let bytesPerNanosecond: Double
    private let blockByteCount: Int
    /// `-b RATE/BURST`: this many blocks at a time, exactly. 0 for none.
    private let burst: Int
    private let largestBatch: Int

    /// - Parameters:
    ///   - bitsPerSecond: The rate; more than 0.
    ///   - maximumBatch: The most blocks at once, where `burst` doesn't say.
    package init(bitsPerSecond: UInt64, start: UInt64, blockByteCount: Int, burst: Int, maximumBatch: Int) {
        self.start = start
        self.blockByteCount = blockByteCount
        self.burst = burst
        bytesPerNanosecond = Double(bitsPerSecond) / 8e9
        largestBatch = burst > 0 ? burst : max(min(maximumBatch, Self.batchByteCount / blockByteCount), 1)
    }

    /// When the next batch may go, `byteCount` having been sent.
    @inline(__always)
    package func due(after byteCount: Int) -> UInt64 {
        // (An hour of the slowest rate is as good as never.)
        start &+ UInt64(min(Double(byteCount) / bytesPerNanosecond, 1e18))
    }

    /// How many blocks may go at `time`: at least one.
    @inline(__always)
    package func batch(at time: UInt64, after byteCount: Int) -> Int {
        guard burst == 0 else { return burst }
        let elapsed = Double(time &- min(start, time)) + Self.batchNanoseconds
        let owed = elapsed * bytesPerNanosecond - Double(byteCount)
        return max(Int(min(owed, 1e15)) / blockByteCount, 1) > largestBatch ? largestBatch : max(Int(min(owed, 1e15)) / blockByteCount, 1)
    }
}
