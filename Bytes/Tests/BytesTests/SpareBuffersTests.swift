import Bytes
import BytesTestSupport
import Testing

/// Buffers lent and given back: which one is lent, what's kept, and what isn't taken.
struct SpareBuffersTests {
    /// Where a buffer's memory is.
    private static func address(of buffer: borrowing ByteBuffer) -> UInt { unsafe UInt(bitPattern: buffer._storage.baseAddress) }

    @Test func aBufferComesBack() {
        var spares = SpareBuffers()
        var buffer = spares.take(1000)
        let address = Self.address(of: buffer)
        #expect(buffer.capacity == 1000 && buffer.compactionThreshold == 500 && spares.count == 0 && spares.byteCount == 0)
        buffer.append(copying: SampleBytes.random(3).span.bytes)
        buffer.consume(3)
        let isGiven = spares.give(&buffer)
        #expect(isGiven && buffer.capacity == 0 && spares.count == 1 && spares.byteCount == 1000)
        // For less, and with the next user's threshold.
        buffer = spares.take(600, compactingBelow: 7)
        #expect(Self.address(of: buffer) == address && buffer.capacity == 1000 && buffer.isEmpty && buffer.compactionThreshold == 7)
        #expect(spares.count == 0 && spares.byteCount == 0)
        spares.give(&buffer)
        buffer = spares.take(600)
        #expect(buffer.compactionThreshold == 500)
    }

    /// A buffer with bytes stays where it is, whatever was consumed of them; one without memory needs none taken.
    @Test func whatStays() {
        var spares = SpareBuffers(), buffer = ByteBuffer(capacity: 100), nothing = ByteBuffer(capacity: 0)
        buffer.append(copying: SampleBytes.random(10).span.bytes)
        buffer.consume(9)
        let isGiven = spares.give(&buffer), isNothingGiven = spares.give(&nothing)
        #expect(!isGiven && buffer.capacity == 100 && buffer.unreadByteCount == 1 && isNothingGiven && spares.count == 0)
        buffer.consume(1)
        spares.give(&buffer)
        #expect(spares.count == 1 && spares.byteCount == 100)
    }

    /// The last that's large enough, but not one far too large.
    @Test func theOneThatFits() {
        var spares = SpareBuffers()
        for capacity in [100, 4000, 200, 1 << 20, 130] {
            var buffer = ByteBuffer(capacity: capacity)
            spares.give(&buffer)
        }
        var lent: [Int] = []
        for byteCount in [120, 120, 120, 90, 3000, 3000, 600_000] {
            let buffer = spares.take(byteCount)
            lent.append(buffer.capacity)
        }
        // (120 the third time: 100 is too small, and 4,000 too large. The last: a megabyte serves for more than half of it.)
        #expect(lent == [130, 200, 120, 100, 4000, 3000, 1 << 20])
        #expect(spares.count == 0 && spares.byteCount == 0)
    }

    /// A few of each size, and so many bytes in all: the rest is freed, and the count of what's kept is right.
    @Test func bounds() {
        var spares = SpareBuffers(maximumCountPerSize: 2, maximumByteCount: 10_000)
        for capacity in [1024, 2047, 1500, 2048, 5000, 600, 300] {
            var buffer = ByteBuffer(capacity: capacity)
            let isGiven = spares.give(&buffer)
            #expect(isGiven && buffer.capacity == 0)
        }
        // Not 1500 (the third of its size), nor 5000 (too much together).
        #expect(spares.count == 5 && spares.byteCount == 1024 + 2047 + 2048 + 600 + 300)
        spares.removeAll()
        #expect(spares.count == 0 && spares.byteCount == 0)
        var buffer = spares.take(1)
        #expect(buffer.capacity == 1)
        spares.give(&buffer)
        #expect(spares.count == 1)
    }

    /// What's too much isn't kept by another way: a large one's memory goes back to the system.
    @Test func tooLarge() {
        var spares = SpareBuffers(maximumByteCount: 1 << 20), buffer = ByteBuffer(capacity: (1 << 20) + 1)
        spares.give(&buffer)
        #expect(spares.count == 0 && buffer.capacity == 0)
    }
}
