import BytesSockets
import Testing

/// How much of a TLS download is waited for (``ReceiveBatching``). Times are given, not taken.
struct ReceiveBatchingTests {
    /// Receives of `byteCount` bytes each `microseconds`, and the last mark.
    private static func mark(after count: Int, of byteCount: Int, each microseconds: UInt64, expecting expected: Int = 1 << 30, _ batching: inout ReceiveBatching) -> Int {
        var mark = 1
        for index in 1...count {
            mark = batching.mark(expecting: expected, total: index * byteCount, now: 1_000_000_000 + UInt64(index) * microseconds * 1000)
        }
        return mark
    }

    /// 20 KB each 10 µs is 2 GB/s, each 500 µs 40 MB/s, each 2 ms 10 MB/s, each 5 ms 4 MB/s.
    @Test(arguments: [(10, 64 << 10), (500, 32 << 10), (2000, 8 << 10), (5000, 1), (100_000, 1)] as [(UInt64, Int)]) func rate(_ microseconds: UInt64, _ expected: Int) {
        var batching = ReceiveBatching()
        #expect(Self.mark(after: 20, of: 20000, each: microseconds, &batching) == expected)
    }

    /// Never more than is sure to come.
    @Test(arguments: [(0, 1), (8191, 1), (8192, 8192), (16383, 8192), (16384, 16384), (40000, 32768), (1 << 20, 65536)]) func whatIsLeft(_ expected: Int, _ mark: Int) {
        var batching = ReceiveBatching()
        #expect(Self.mark(after: 20, of: 20000, each: 10, expecting: expected, &batching) == mark)
    }

    /// The first receive has no rate, nor has one after a pause.
    @Test func pauses() {
        var batching = ReceiveBatching()
        #expect(batching.mark(expecting: 1 << 30, total: 1 << 20, now: 1_000_000_000) == 1)
        #expect(batching.mark(expecting: 1 << 30, total: 2 << 20, now: 1_001_000_000) == 64 << 10)
        #expect(batching.mark(expecting: 1 << 30, total: 3 << 20, now: 2_000_000_000) == 1)
    }

    /// Small responses: from 64 bytes, for a fifth of a millisecond at most. 1 KB each 10 µs is 10 KB in half of that; each 100 µs one; each 2 ms 50 bytes, which
    /// aren't worth it.
    @Test(arguments: [(10, 1 << 30, 8192), (100, 1 << 30, 512), (2000, 1 << 30, 1), (10, 700, 512), (10, 64, 64), (10, 63, 1)] as [(UInt64, Int, Int)])
    func smallResponses(_ microseconds: UInt64, _ expected: Int, _ mark: Int) {
        var batching = ReceiveBatching(smallest: 64, largest: 16 << 10, longestWait: 200_000)
        #expect(Self.mark(after: 20, of: 1000, each: microseconds, expecting: expected, &batching) == mark)
        // After a wait that expired and a receive that isn't waited for: half, and never less than the least.
        batching.didWait(for: mark, wasFull: false)
        #expect(Self.mark(after: 2, of: 1000, each: 10, &batching) == max(mark / 2, 64))
    }

    /// A wait that expired: the next is for whatever comes, and the one after for half, down to the least; full ones raise it again.
    @Test func expiry() {
        var batching = ReceiveBatching(), time: UInt64 = 1_000_000_000, total = 0
        func next(_ batching: inout ReceiveBatching) -> Int {
            time += 10000
            total += 20000
            return batching.mark(expecting: 1 << 30, total: total, now: time)
        }
        #expect(next(&batching) == 1)
        for mark in [64 << 10, 32 << 10, 16 << 10, 8 << 10, 8 << 10] {
            #expect(next(&batching) == mark)
            batching.didWait(for: mark, wasFull: false)
            #expect(next(&batching) == 1)
        }
        for mark in [8 << 10, 16 << 10, 32 << 10, 64 << 10, 128 << 10] {
            for _ in 0..<8 {
                #expect(next(&batching) == mark)
                batching.didWait(for: mark, wasFull: true)
            }
        }
        #expect(next(&batching) == 192 << 10)
    }
}
