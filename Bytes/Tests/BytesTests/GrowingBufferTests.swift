import Bytes
import BytesTesting
import BytesTestSupport
import Testing

/// `ByteBuffer`'s copies in, writes in place, and growth; appending a writer's output to an array.
@Suite struct GrowingBufferTests {
    static func pattern(_ count: Int, seed: UInt8 = 1) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ Int(seed)) }
    }

    /// Bytes for a literal (`[1, 2].span.bytes` would view an `[Int]`).
    static func bytes(_ values: [UInt8]) -> [UInt8] { values }

    // MARK: - append(copying:)

    @Test func appendCopiesAtTheEndWhenItFits() {
        var buffer = ByteBuffer(capacity: 8)
        buffer.append(copying: Self.bytes([1, 2, 3]).span.bytes)
        buffer.consume(1)
        buffer.append(copying: Self.bytes([4, 5]).span.bytes) // 5 free at the end: no move.
        #expect([UInt8](copying: buffer.unread) == [2, 3, 4, 5])
        #expect(buffer.freeCapacity == 3 && buffer.availableCapacity == 4)
    }

    /// Bytes that fit only after the unread ones move to the front: moved first, then copied.
    @Test func appendCompactsWhenTheEndIsTooSmall() {
        var buffer = ByteBuffer(capacity: 8, compactingBelow: 0)
        buffer.append(copying: Self.bytes([1, 2, 3, 4, 5, 6]).span.bytes)
        buffer.consume(4)
        #expect(buffer.freeCapacity == 2 && buffer.availableCapacity == 6)
        buffer.append(copying: Self.bytes([7, 8, 9, 10, 11, 12]).span.bytes)
        #expect([UInt8](copying: buffer.unread) == [5, 6, 7, 8, 9, 10, 11, 12])
        let full = buffer.isFull
        #expect(full)
    }

    @Test func appendingNothingChangesNothing() {
        var buffer = ByteBuffer(capacity: 4)
        buffer.append(copying: [UInt8]().span.bytes)
        #expect(buffer.isEmpty && buffer.freeCapacity == 4)
    }

    @Test func appendingMoreThanTheRoomStops() async {
        await #expect(processExitsWith: .failure) {
            var buffer = ByteBuffer(capacity: 4)
            buffer.append(copying: Self.bytes([1, 2, 3]).span.bytes)
            buffer.consume(1)
            buffer.append(copying: Self.bytes([4, 5, 6]).span.bytes) // 3 bytes, room for 2.
        }
    }

    /// One without room has no memory until it's given some.
    @Test func aBufferOfNothing() {
        var buffer = ByteBuffer(capacity: 0)
        let isFull = buffer.isFull
        #expect(isFull && buffer.isEmpty && buffer.capacity == 0 && buffer.unread.byteCount == 0)
        buffer.append(copying: [UInt8]().span.bytes)
        buffer.consume(0)
        buffer.removeAll()
        buffer.compact()
        let room = buffer.fill { $0.freeCapacity }
        #expect(room == 0)
        buffer.reserveCapacity(4)
        buffer.append(copying: Self.bytes([1, 2, 3]).span.bytes)
        #expect([UInt8](copying: buffer.unread) == [1, 2, 3] && buffer.freeCapacity == 1 && buffer.compactionThreshold == 2)
    }

    // MARK: - reserveCapacity(_:)

    /// Growth keeps the unread bytes, whatever their offset, and moves them to the front.
    @Test(arguments: [(0, 0), (0, 5), (3, 5), (5, 5), (2, 8)])
    func growthKeepsTheUnreadBytes(consumed: Int, filled: Int) {
        var buffer = ByteBuffer(capacity: 8)
        let bytes = Self.pattern(filled)
        buffer.append(copying: bytes.span.bytes)
        buffer.consume(consumed)
        buffer.reserveCapacity(64)
        #expect(buffer.capacity == 64)
        #expect([UInt8](copying: buffer.unread) == Array(bytes[consumed...]))
        #expect(buffer.freeCapacity == 64 - (filled - consumed)) // At the front.
        buffer.append(copying: Self.pattern(40, seed: 9).span.bytes)
        #expect([UInt8](copying: buffer.unread) == Array(bytes[consumed...]) + Self.pattern(40, seed: 9))
    }

    @Test func growthToNoMoreIsANoOp() {
        var buffer = ByteBuffer(capacity: 8)
        buffer.append(copying: Self.bytes([1, 2, 3]).span.bytes)
        buffer.consume(1)
        buffer.reserveCapacity(8)
        buffer.reserveCapacity(2)
        #expect(buffer.capacity == 8)
        #expect(buffer.freeCapacity == 5) // Not moved.
        #expect([UInt8](copying: buffer.unread) == [2, 3])
    }

    /// A default threshold stays half the capacity; one given stays as given.
    @Test func growthScalesOnlyTheDefaultThreshold() {
        var halved = ByteBuffer(capacity: 8)
        halved.reserveCapacity(100)
        #expect(halved.compactionThreshold == 50)
        var fixed = ByteBuffer(capacity: 8, compactingBelow: 3)
        fixed.reserveCapacity(100)
        #expect(fixed.compactionThreshold == 3)
    }

    // MARK: - Large ones

    /// Both sides of 256 KB, past which the memory is the system's pages: the capacity is what was asked for, and the bytes go along.
    @Test(arguments: [(256 << 10, (256 << 10) + 1), ((256 << 10) + 1, 300_001), (8, 700_000), (700_000, 5_000_001)])
    func growthAcrossWhereTheMemoryComesFrom(from: Int, to: Int) {
        var buffer = ByteBuffer(capacity: from)
        let bytes = Self.pattern(from)
        buffer.append(copying: bytes.span.bytes)
        let isFull = buffer.isFull
        #expect(isFull && buffer.capacity == from && buffer.freeCapacity == 0)
        buffer.consume(3)
        buffer.reserveCapacity(to)
        #expect(buffer.capacity == to && buffer.freeCapacity == to - from + 3 && buffer.compactionThreshold == to / 2)
        let rest = Self.pattern(to - from + 3, seed: 5)
        buffer.append(copying: rest.span.bytes)
        #expect([UInt8](copying: buffer.unread) == bytes[3...] + rest)
    }

    /// Grown again and again, whether its memory can be made longer in place or not: something else takes the place after it now and then.
    @Test func growthOfALargeOneKeepsItsBytes() {
        var buffer = ByteBuffer(capacity: 300_000), others: [ByteBufferBox] = [], expected: [UInt8] = []
        for round in 1...20 {
            let bytes = Self.pattern(buffer.availableCapacity, seed: UInt8(round))
            buffer.append(copying: bytes.span.bytes)
            expected += bytes
            buffer.consume(round * 100)
            expected.removeFirst(round * 100)
            if round % 3 == 0 { others.append(ByteBufferBox(capacity: 270_000)) }
            let capacity = buffer.capacity + (round % 5 == 0 ? 1 : 150_000)
            buffer.reserveCapacity(capacity)
            // At the front.
            #expect(buffer.capacity == capacity && buffer.freeCapacity == capacity - expected.count)
        }
        #expect([UInt8](copying: buffer.unread) == expected)
    }

    /// (An array takes no `~Copyable` value.)
    final class ByteBufferBox {
        var buffer: ByteBuffer
        init(capacity: Int) { buffer = ByteBuffer(capacity: capacity) }
    }

    /// A large buffer's memory goes back to the system with it: malloc would keep it. (A process of its own: other tests' memory isn't counted.)
    @Test func aLargeBuffersMemoryGoesBack() async {
        await #expect(processExitsWith: .success) {
            let count = 32 << 20
            let page = [UInt8](repeating: 1, count: 16 << 10)
            let start = ProcessMemory.physicalFootprint
            do {
                // Grown, so that the smaller one it had goes back too, and one that's replaced.
                var buffer = ByteBuffer(capacity: count / 2)
                while !buffer.isFull { buffer.append(copying: page.span.bytes) }
                buffer.reserveCapacity(count)
                while !buffer.isFull { buffer.append(copying: page.span.bytes) }
                precondition(ProcessMemory.physicalFootprint - start >= count, "Not all of it was used")
                precondition(ProcessMemory.physicalFootprint - start < count + count / 4, "The smaller one stayed")
            }
            precondition(ProcessMemory.physicalFootprint - start < count / 8, "The buffer's memory stayed")
        }
    }

    /// Many at once, and again after they're gone, with small blocks made in between that stay: glibc's malloc takes the second round from
    /// the heap, below them (on other threads than the main one, as here, from about 64 of 1 MB on).
    @Test(.unsanitized) func manyBuffersMemoryGoesBackEveryTime() async {
        await #expect(processExitsWith: .success) {
            let page = [UInt8](repeating: 1, count: 64 << 10), count = 128, size = 1 << 20
            var small: [[UInt8]] = []
            let start = ProcessMemory.physicalFootprint
            for _ in 0..<3 {
                let boxes = (0..<count).map { _ in ByteBufferBox(capacity: 16 << 10) }
                for box in boxes {
                    while box.buffer.unreadByteCount < size {
                        box.buffer.reserveCapacity(box.buffer.unreadByteCount + page.count)
                        box.buffer.append(copying: page.span.bytes)
                    }
                    small.append([UInt8](repeating: 1, count: 200 + small.count))
                }
                precondition(ProcessMemory.physicalFootprint - start >= count * size, "Not all of it was used")
                for box in boxes { box.buffer = ByteBuffer(capacity: 0) }
                precondition(ProcessMemory.physicalFootprint - start < count * size / 8, "The buffers' memory stayed")
            }
            precondition(small.count == 3 * count)
        }
    }

    @Test func moreThanThereIsStops() async {
        await #expect(processExitsWith: .failure) { _ = ByteBuffer(capacity: 1 << 60) }
    }

    // MARK: - usedCapacity

    /// How far the memory was ever filled, whichever way the end moves back.
    @Test func usedCapacityOutlivesTheBytes() {
        var buffer = ByteBuffer(capacity: 16, compactingBelow: 0)
        #expect(buffer.usedCapacity == 0)
        buffer.append(copying: Self.pattern(10).span.bytes)
        buffer.consume(4)
        #expect(buffer.usedCapacity == 10)
        // Moved to the front, and filled again to less than before, then to more.
        buffer.compact()
        #expect(buffer.unreadByteCount == 6 && buffer.usedCapacity == 10)
        buffer.append(copying: Self.pattern(2).span.bytes)
        #expect(buffer.usedCapacity == 10)
        buffer.fill { $0.append(copying: Self.pattern(3).span.bytes) }
        #expect(buffer.usedCapacity == 11)
        // All consumed, and all dropped.
        buffer.consume(11)
        #expect(buffer.freeCapacity == 16 && buffer.usedCapacity == 11)
        buffer.append(copying: Self.pattern(12).span.bytes)
        buffer.removeAll()
        #expect(buffer.usedCapacity == 12)
        buffer.append(copying: Self.pattern(1).span.bytes)
        buffer.removeAll()
        #expect(buffer.usedCapacity == 12)
    }

    /// It belongs to the memory: it goes along in a swap and through spare buffers.
    @Test func usedCapacityGoesWithTheMemory() {
        var used = ByteBuffer(capacity: 1_000), new = ByteBuffer(capacity: 1_000)
        used.append(copying: Self.pattern(900).span.bytes)
        used.removeAll()
        swap(&used, &new)
        #expect(used.usedCapacity == 0 && new.usedCapacity == 900)
        var spares = SpareBuffers()
        spares.give(&new)
        #expect(new.usedCapacity == 0)
        let taken = spares.take(1_000)
        #expect(taken.capacity == 1_000 && taken.usedCapacity == 900)
    }

    /// New memory has used what was copied into it.
    @Test func usedCapacityStartsAgainWithNewMemory() {
        var buffer = ByteBuffer(capacity: 100)
        buffer.append(copying: Self.pattern(90).span.bytes)
        buffer.consume(60)
        buffer.reserveCapacity(100)
        #expect(buffer.usedCapacity == 90)
        buffer.reserveCapacity(200)
        #expect(buffer.unreadByteCount == 30 && buffer.usedCapacity == 30)
    }

    /// A large one that grows where it is keeps its pages, so it keeps the mark; one that moved starts again. (The page it ends in always has a byte more.)
    @Test func usedCapacityOfALargeOneThatGrows() {
        let capacity = (256 << 10) + 1
        var buffer = ByteBuffer(capacity: capacity)
        buffer.append(copying: Self.pattern(capacity).span.bytes)
        buffer.consume(capacity - 5)
        buffer.reserveCapacity(capacity + 1)
        #expect(buffer.unreadByteCount == 5 && buffer.freeCapacity == capacity - 4 && buffer.usedCapacity == capacity)
    }

    /// Seven words: a connection has several, and a server a connection for every client.
    @Test func size() { #expect(MemoryLayout<ByteBuffer>.stride <= 56) }

    // MARK: - withFreeCapacity

    @Test func withFreeCapacityAddsWhatIsReported() {
        var buffer = ByteBuffer(capacity: 8)
        buffer.append(copying: Self.bytes([1]).span.bytes)
        let added = buffer.withFreeCapacity { span, written in
            #expect(span.byteCount == 7)
            span.storeBytes(of: 9, toByteOffset: 0, as: UInt8.self)
            span.storeBytes(of: 8, toByteOffset: 1, as: UInt8.self)
            written = 2
            return written
        }
        #expect(added == 2)
        #expect([UInt8](copying: buffer.unread) == [1, 9, 8])
        let limited = buffer.withFreeCapacity(byteCount: 3) { span, _ in span.byteCount }
        #expect(limited == 3 && buffer.unreadByteCount == 3)
    }

    @Test func withFreeCapacityAddsNothingWhenItThrows() {
        var buffer = ByteBuffer(capacity: 8)
        #expect(throws: BytesError.invalidValue) {
            try buffer.withFreeCapacity { span, written throws(BytesError) in
                span.storeBytes(of: 1, toByteOffset: 0, as: UInt8.self)
                written = 1
                throw .invalidValue
            }
        }
        let empty = buffer.isEmpty // (`#expect` can't take a `~Copyable` value's property as its whole condition.)
        #expect(empty)
    }

    // MARK: - [UInt8].append(writingUpTo:)

    @Test func arrayAppendAddsWhatTheBodyWrote() {
        var bytes: [UInt8] = [1, 2]
        let result = bytes.append(writingUpTo: 10) { output in
            #expect(output.freeCapacity == 10)
            output.append(copying: [3, 4, 5].span)
            return output.byteCount
        }
        #expect(result == 3)
        #expect(bytes == [1, 2, 3, 4, 5])
        bytes.append(writingUpTo: 0) { output in #expect(output.freeCapacity == 0) }
        #expect(bytes == [1, 2, 3, 4, 5])
    }

    @Test func arrayAppendAddsNothingWhenItThrows() {
        var bytes: [UInt8] = [1, 2]
        #expect(throws: BytesError.insufficientCapacity) {
            try bytes.append(writingUpTo: 4) { output throws(BytesError) in
                output.append(copying: [3].span)
                throw .insufficientCapacity
            }
        }
        #expect(bytes == [1, 2])
    }
}
