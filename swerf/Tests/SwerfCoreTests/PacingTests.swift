import SwerfCore
import Testing

/// When a stream may send. Times are given, not taken.
struct PacingTests {
    /// Intervals end where they would have without a stall, whose own are left out.
    @Test func `intervals keep to their grid`() {
        func end(_ time: UInt64) -> UInt64 { Tested.intervalEnd(after: 1000, every: 100, notBefore: time) }
        for time in [0, 1000, 1001, 1099] as [UInt64] { #expect(end(time) == 1100) }
        for (time, next) in [(1100, 1200), (1101, 1200), (1199, 1200), (1200, 1300), (1950, 2000)] as [(UInt64, UInt64)] { #expect(end(time) == next, "\(time)") }
    }

    /// A sender that's always there when more is due.
    @Test(arguments: [1_000_000, 100_000_000, 1_000_000_000, 5_000_000_000] as [UInt64], [100, 1448, 8192, 65507]) func `the rate is kept, and never gone ahead of`(rate: UInt64, block: Int) {
        let start: UInt64 = 77_000_000_000, pacing = Pacing(bitsPerSecond: rate, start: start, blockByteCount: block, burst: 0, maximumBatch: 64)
        var time = start, byteCount = 0, callCount = 0
        while time < start + 2_000_000_000 {
            let batch = pacing.batch(at: time, after: byteCount)
            #expect(batch >= 1 && (batch == 1 || batch * block <= Pacing.batchByteCount) && batch <= 64)
            byteCount += batch * block
            callCount += 1
            // No further ahead than a batch, or the one block that must go.
            let owed = Double(time - start) * Double(rate) / 8e9, ahead = Double(byteCount) - owed
            #expect(ahead <= max(Pacing.batchNanoseconds * Double(rate) / 8e9, Double(block)) + 1)
            time = max(time, pacing.due(after: byteCount))
        }
        let expected = Double(rate) / 8 * 2
        #expect(abs(Double(byteCount) - expected) <= max(expected * 0.01, Double(block) * 2))
        // At a high rate many go with each call.
        if rate >= 1_000_000_000, block == 100 { #expect(byteCount / block > callCount * 10) }
    }

    @Test func `one that fell behind catches up, a batch at a time`() {
        let pacing = Pacing(bitsPerSecond: 800_000_000, start: 0, blockByteCount: 1000, burst: 0, maximumBatch: 16)
        // 100 bytes a microsecond: 10 blocks in the 100 µs of a batch.
        #expect(pacing.batch(at: 0, after: 0) == 10)
        #expect(pacing.due(after: 10000) == 100_000)
        // A second late: as many as there may be, and more at once after that.
        #expect(pacing.batch(at: 1_000_000_000, after: 10000) == 16)
        #expect(pacing.due(after: 26000) < 1_000_000_000)
        #expect(pacing.batch(at: 1_000_000_000, after: 100_000_000) == 10)
    }

    @Test func `a burst is exactly that`() {
        let pacing = Pacing(bitsPerSecond: 8_000_000, start: 5, blockByteCount: 1000, burst: 100, maximumBatch: 4)
        for (time, count) in [(5, 0), (5, 100_000), (1_000_000_000, 100_000)] as [(UInt64, Int)] { #expect(pacing.batch(at: time, after: count) == 100) }
        #expect(pacing.due(after: 100_000) == 5 + 100_000_000)
    }

    @Test func `slow, early, and enormous`() {
        let slowest = Pacing(bitsPerSecond: 1, start: 0, blockByteCount: 1 << 20, burst: 0, maximumBatch: 64)
        #expect(slowest.batch(at: 0, after: 0) == 1)
        #expect(slowest.due(after: .max / 2) >= 1_000_000_000_000_000)
        let fastest = Pacing(bitsPerSecond: .max, start: 1000, blockByteCount: 16, burst: 0, maximumBatch: 64)
        #expect(fastest.batch(at: 0, after: 0) == 64)
        #expect(fastest.batch(at: .max, after: 0) == 64)
        #expect(fastest.due(after: 1 << 20) == 1000)
    }
}
