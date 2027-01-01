import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import Testing
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Where a stream's sent bytes are: in blocks of the connection's pool, whatever is acknowledged, sent again, cut off, or let go of.
struct SendBlocksTests {
    private static var block: Int { BlockPool.blockByteCount }

    /// What `range` of a buffer would put in a packet, `position` bytes in, with nothing else there touched.
    private func sent(_ range: Range<Int>, of buffer: inout SendBuffer, at position: Int = 3) -> [UInt8] {
        var packet = [UInt8](repeating: 0xEE, count: position + range.count + 5)
        do {
            var raw = packet.mutableBytes
            buffer.send(UInt64(range.lowerBound)..<UInt64(range.upperBound), into: &raw, at: position)
        }
        #expect(packet[..<position].allSatisfy { $0 == 0xEE } && packet[(position + range.count)...].allSatisfy { $0 == 0xEE }, "\(range) wrote beside its place")
        return Array(packet[position..<(position + range.count)])
    }

    /// (`elementsEqual` takes seconds for a megabyte in a debug build.)
    private func isEqual(_ one: ArraySlice<UInt8>, _ other: ArraySlice<UInt8>) -> Bool {
        one.count == other.count && one.withUnsafeBytes { one in other.withUnsafeBytes { one.isEmpty || memcmp(one.baseAddress!, $0.baseAddress!, one.count) == 0 } }
    }

    /// Ranges that begin and end at every offset near the borders of blocks, in a buffer whose first block begins with the stream and in one where it doesn't.
    @Test(arguments: [0, 1, 700, 5000]) func borders(first: Int) {
        let data = SampleBytes.random(first + 3 * Self.block + 100, seed: 1)
        var pool = BlockPool(limit: 1 << 20), buffer = SendBuffer(limit: 1 << 20)
        // Bytes that are acknowledged, and gone: the blocks begin after them.
        #expect(buffer.append(data.span.bytes.extracting(first: first), from: &pool) == first)
        _ = sent(0..<first, of: &buffer)
        buffer.acknowledge(0..<UInt64(first), givingBackTo: &pool)
        #expect(buffer.capacity == 0 && buffer.byteCount == 0)
        #expect(buffer.append(data.span.bytes.extracting(first...), from: &pool) == data.count - first)
        #expect(buffer.capacity == 4 * Self.block)
        for border in 1...3 {
            let border = first + border * Self.block
            for start in (border - 3)...(border + 3) {
                for end in Set([start, start + 1, border - 1, border, border + 1, border + 40, border + Self.block - 1, border + Self.block, border + Self.block + 1]) {
                    guard start <= end, end <= data.count else { continue }
                    let bytes = sent(start..<end, of: &buffer)
                    #expect(isEqual(bytes[...], data[start..<end]), "\(start)..<\(end)")
                }
            }
        }
    }

    /// Writes that end at every offset near a border, in place and copied, go on in the next block.
    @Test func writesAcrossBorders() {
        let data = SampleBytes.random(3 * Self.block, seed: 2)
        for first in (Self.block - 3)...(Self.block + 3) {
            for inPlace in [false, true] {
                var pool = BlockPool(limit: 1 << 20), buffer = SendBuffer(limit: 1 << 20), written = buffer.append(data.span.bytes.extracting(first: first), from: &pool)
                while written < data.count {
                    if inPlace {
                        let count = buffer.append(upTo: 5000, from: &pool) { output in
                            output.append(copying: data.span.bytes.extracting(written..<min(data.count, written + output.freeCapacity)))
                        }
                        #expect(count > 0)
                        written += count
                    } else {
                        written += buffer.append(data.span.bytes.extracting(written..<min(data.count, written + 5000)), from: &pool)
                    }
                }
                #expect(sent(0..<data.count, of: &buffer) == data, "\(first) bytes first, in place: \(inPlace)")
            }
        }
    }

    /// Few bytes are in a small block, and give way to a larger one when more come; an empty buffer has none.
    @Test func sizes() {
        let data = SampleBytes.random(40_000, seed: 3)
        for (count, capacity) in [(0, 0), (1, 1024), (13, 1024), (1024, 1024), (1025, 4096), (4096, 4096), (4097, Self.block), (Self.block, Self.block), (Self.block + 1, 2 * Self.block)] {
            var pool = BlockPool(limit: 1 << 20), buffer = SendBuffer(limit: 1 << 20)
            #expect(buffer.append(data.span.bytes.extracting(first: count), from: &pool) == count)
            #expect(buffer.capacity == capacity, "\(count) bytes")
            buffer.acknowledge(0..<UInt64(count), givingBackTo: &pool)
            #expect(buffer.capacity == 0 && pool.byteCount == capacity + (capacity > Self.block ? 1024 : 0), "\(count) bytes, acknowledged")
        }
        // A byte at a time, with a few kept: it stays small however long it goes on.
        var pool = BlockPool(limit: 1 << 20), buffer = SendBuffer(limit: 1 << 20)
        for index in 0..<data.count {
            _ = buffer.append(data.span.bytes.extracting(index..<(index + 1)), from: &pool)
            let bytes = sent(max(0, index - 9)..<(index + 1), of: &buffer)
            #expect(isEqual(bytes[...], data[max(0, index - 9)...index]))
            buffer.acknowledge(0..<UInt64(max(0, index - 9)), givingBackTo: &pool)
            #expect(buffer.capacity <= 1024)
        }
        #expect(pool.byteCount + buffer.capacity <= 2048)
        // It never has a large block that others left, but one of 4 KB.
        for size in [Self.block, BlockPool.middle] {
            var pool = BlockPool(limit: 1 << 20), buffer = SendBuffer(limit: 1 << 20)
            pool.keep(BlockPool.allocate(size))
            _ = buffer.append(data.span.bytes.extracting(first: 13), from: &pool)
            #expect(buffer.capacity == (size == Self.block ? 1024 : 4096))
        }
    }

    /// Blocks go back as soon as what's in them is acknowledged, and no sooner; what's lost past a gap is still there to be sent again.
    @Test func partialAcknowledgement() {
        let data = SampleBytes.random(10 * Self.block, seed: 4), size = UInt64(Self.block)
        var pool = BlockPool(limit: 1 << 20), buffer = SendBuffer(limit: 1 << 20)
        _ = buffer.append(data.span.bytes, from: &pool)
        _ = sent(0..<data.count, of: &buffer)
        // Out of order: nothing can go.
        buffer.acknowledge((2 * size)..<(4 * size), givingBackTo: &pool)
        #expect(buffer.capacity == 10 * Self.block && pool.byteCount == 0 && buffer.base == 0)
        buffer.acknowledge(0..<(size - 1), givingBackTo: &pool)
        #expect(buffer.capacity == 10 * Self.block)
        buffer.acknowledge((size - 1)..<size, givingBackTo: &pool)
        #expect(buffer.capacity == 9 * Self.block && pool.byteCount == Self.block)
        // Lost, all of it: what's acknowledged isn't sent again.
        buffer.lose(0..<(10 * size))
        #expect(buffer.lost.ranges == [size..<(2 * size), (4 * size)..<(10 * size)])
        var resent: [Range<UInt64>] = []
        while let range = buffer.nextRange(upTo: 1300, newLimit: .max) {
            let bytes = sent(Int(range.lowerBound)..<Int(range.upperBound), of: &buffer)
            #expect(isEqual(bytes[...], data[Int(range.lowerBound)..<Int(range.upperBound)]))
            resent.append(range)
        }
        #expect(resent.reduce(0) { $0 + $1.count } == 7 * Self.block)
        // The gap filled: three blocks go at once.
        buffer.acknowledge(size..<(2 * size), givingBackTo: &pool)
        #expect(buffer.capacity == 6 * Self.block && pool.byteCount == 4 * Self.block && buffer.base == 4 * size)
        buffer.acknowledge((4 * size)..<(10 * size), givingBackTo: &pool)
        // (And the table of their addresses.)
        #expect(buffer.capacity == 0 && pool.byteCount == 10 * Self.block + 1024 && buffer.isAcknowledged)
    }

    /// A stream cut short, begun again, or let go of gives back the blocks past its end.
    @Test func cutRewindRelease() {
        let data = SampleBytes.random(6 * Self.block, seed: 5), size = UInt64(Self.block)
        var pool = BlockPool(limit: 1 << 20), buffer = SendBuffer(limit: 1 << 20)
        _ = buffer.append(data.span.bytes, from: &pool)
        _ = sent(0..<(3 * Self.block + 1), of: &buffer)
        // Not what was sent already.
        buffer.cut(at: 5, givingBackTo: &pool)
        #expect(buffer.end == 3 * size + 1 && buffer.capacity == 4 * Self.block && pool.byteCount == 2 * Self.block)
        buffer.rewind()
        buffer.cut(at: 5, givingBackTo: &pool)
        #expect(buffer.end == 5 && buffer.capacity == Self.block && pool.byteCount == 5 * Self.block && buffer.next == 0)
        #expect(sent(0..<5, of: &buffer) == Array(data[..<5]))
        buffer.cut(at: 0, givingBackTo: &pool)
        let isAcknowledged = buffer.isAcknowledged
        #expect(isAcknowledged)
        buffer.release(givingBackTo: &pool)
        #expect(buffer.capacity == 0 && buffer.byteCount == 0 && pool.byteCount == 6 * Self.block + 1024)
        // Cut to nothing before any was sent.
        var other = SendBuffer(limit: 1 << 20)
        _ = other.append(data.span.bytes, from: &pool)
        #expect(pool.byteCount == 0)
        other.cut(at: 0, givingBackTo: &pool)
        #expect(other.capacity == 0 && pool.byteCount == 6 * Self.block + 1024)
    }

    /// Nothing written in place, or an error, leaves nothing behind.
    @Test func writesNothing() {
        struct Failure: Error {}
        let data = SampleBytes.random(Self.block, seed: 6)
        var pool = BlockPool(limit: 1 << 20), buffer = SendBuffer(limit: 1 << 20)
        #expect(buffer.append(upTo: 100, from: &pool) { _ in } == 0)
        #expect(buffer.capacity == 0 && pool.byteCount == 1024)
        func fail() throws(Failure) { _ = try buffer.append(upTo: 100, from: &pool) { output throws(Failure) in output.append(1); throw Failure() } }
        #expect(throws: Failure.self) { try fail() }
        #expect(buffer.capacity == 0 && buffer.byteCount == 0 && pool.byteCount == 1024)
        // At the end of a full block: the empty one after it goes with the others.
        _ = buffer.append(data.span.bytes, from: &pool)
        #expect(throws: Failure.self) { try fail() }
        #expect(buffer.byteCount == Self.block && sent(0..<Self.block, of: &buffer) == data)
        #expect(buffer.append(data.span.bytes.extracting(first: 9), from: &pool) == 9)
        #expect(sent((Self.block - 1)..<(Self.block + 9), of: &buffer) == [data[Self.block - 1]] + data[..<9])
        buffer.acknowledge(0..<UInt64(Self.block + 9), givingBackTo: &pool)
        #expect(buffer.capacity == 0)
    }

    /// The pool keeps no more than its limit, rings and blocks together, and has room for small ones when it's full of large ones.
    @Test func poolLimit() {
        var pool = RingPool()
        for _ in 0..<1000 { pool.blocks.keep(BlockPool.allocate(Self.block)) }
        #expect(pool.blocks.byteCount == RingPool.maximumByteCount)
        for _ in 0..<1000 { pool.blocks.keep(BlockPool.allocate(BlockPool.smallest)) }
        #expect(pool.blocks.byteCount <= RingPool.maximumByteCount && pool.blocks.byteCount > RingPool.maximumByteCount - Self.block)
        for _ in 0..<1000 {
            #expect(unsafe pool.blocks.take(1).byteCount == BlockPool.smallest)
        }
        for _ in 0..<100 {
            pool.keep(pool.take(200_000)) // One, again and again.
            var ring = StreamRing()
            ring.reserve(262_144, keeping: 0)
            pool.keep(ring)
            #expect(pool.byteCount + pool.blocks.byteCount <= RingPool.maximumByteCount)
        }
        // The rings leave some to the blocks.
        #expect(pool.byteCount >= RingPool.maximumByteCount / 2 && pool.byteCount <= RingPool.maximumByteCount / 8 * 7)
        for _ in 0..<500 { pool.blocks.keep(BlockPool.allocate(BlockPool.smallest)) }
        #expect(pool.blocks.byteCount >= 500 << 10 && pool.byteCount + pool.blocks.byteCount <= RingPool.maximumByteCount)
        var none = BlockPool(limit: 0)
        none.keep(BlockPool.allocate(BlockPool.smallest))
        #expect(none.byteCount == 0)
    }

    /// A buffer as plain arrays, one entry for each byte ever written: slow to look through, but for C.
    private struct Model {
        var bytes: [UInt8] = []
        /// 1 for what's acknowledged, and what's to be sent again.
        var acknowledged: [UInt8] = [], lost: [UInt8] = []
        var base = 0, next = 0

        /// The first entry from `start` on that's `value`, or the end.
        static func first(_ value: Int32, in flags: [UInt8], from start: Int) -> Int {
            flags.withUnsafeBufferPointer { flags in
                guard start < flags.count, let found = memchr(flags.baseAddress! + start, value, flags.count - start) else { return flags.count }
                return UnsafeRawPointer(found) - UnsafeRawPointer(flags.baseAddress!)
            }
        }

        static func set(_ range: Range<Int>, of flags: inout [UInt8], to value: Int32) {
            flags.withUnsafeMutableBufferPointer { _ = range.isEmpty ? nil : memset($0.baseAddress! + range.lowerBound, value, range.count) }
        }

        mutating func write(_ new: ArraySlice<UInt8>) {
            bytes += new
            acknowledged += [UInt8](repeating: 0, count: new.count)
            lost += [UInt8](repeating: 0, count: new.count)
        }

        mutating func acknowledge(_ range: Range<Int>) {
            Self.set(range, of: &acknowledged, to: 1)
            Self.set(range, of: &lost, to: 0)
            base = max(base, Self.first(0, in: acknowledged, from: base))
        }

        mutating func lose(_ range: Range<Int>) {
            var position = range.lowerBound
            while position < range.upperBound {
                let start = min(range.upperBound, Self.first(0, in: acknowledged, from: position))
                position = min(range.upperBound, Self.first(1, in: acknowledged, from: start))
                Self.set(start..<position, of: &lost, to: 1)
            }
        }
    }

    /// Buffers and their pool against arrays: everything the buffers can do, at random.
    @Test(arguments: 0..<24) func differential(seed: UInt64) {
        var random = SplitMix64(seed: seed)
        func pick(_ count: Int) -> Int { Int(random.next() % UInt64(count + 1)) }
        let limit = [3000, 40_000, 300_000, 5 << 20][Int(seed % 4)], largest = [50, 3000, 40_000, 600_000][pick(3)]
        let data = SampleBytes.random(700_000, seed: seed)
        var pool = BlockPool(limit: [0, 100_000, 8 << 20][pick(2)])
        for _ in 0..<3 {
            var buffer = SendBuffer(limit: limit), model = Model()
            for _ in 0..<120 {
                let kept = model.bytes.count - model.base
                switch pick(9) {
                case 0...2:
                    let count = pick(largest), start = pick(data.count - count), taken = min(count, limit - kept)
                    var written = 0
                    if pick(1) == 0 {
                        written = buffer.append(data.span.bytes.extracting(start..<(start + count)), from: &pool)
                        #expect(written == taken)
                    } else {
                        let part = pick(count)
                        written = buffer.append(upTo: count, from: &pool) { output in
                            output.append(copying: data.span.bytes.extracting(start..<(start + min(output.freeCapacity, part))))
                        }
                        #expect(written <= taken)
                    }
                    model.write(data[start..<(start + written)])
                case 3...5:
                    for _ in 0..<pick(20) {
                        let lost = Model.first(1, in: model.lost, from: model.base), first = lost < model.bytes.count ? lost : model.next
                        guard let range = buffer.nextRange(upTo: 1 + pick(16_000), newLimit: .max) else { #expect(first == model.bytes.count); break }
                        let places = Int(range.lowerBound)..<Int(range.upperBound)
                        #expect(places.lowerBound == first)
                        #expect(isEqual(sent(places, of: &buffer)[...], model.bytes[places]), "\(range)")
                        Model.set(places, of: &model.lost, to: 0)
                        model.next = max(model.next, places.upperBound)
                    }
                case 6, 7:
                    let start = pick(1) == 0 ? model.base : pick(model.next), end = start + pick(model.next - start)
                    buffer.acknowledge(UInt64(start)..<UInt64(end), givingBackTo: &pool)
                    model.acknowledge(start..<end)
                case 8:
                    let start = pick(model.next), end = start + pick(model.next - start)
                    buffer.lose(UInt64(start)..<UInt64(end))
                    model.lose(start..<end)
                default:
                    guard model.base == 0, Model.first(1, in: model.acknowledged, from: 0) == model.bytes.count else { continue }
                    buffer.rewind()
                    model.next = 0
                    Model.set(0..<model.lost.count, of: &model.lost, to: 0)
                }
                let hasLost = Model.first(1, in: model.lost, from: model.base) < model.bytes.count, keptNow = model.bytes.count - model.base
                #expect(Int(buffer.base) == model.base && Int(buffer.end) == model.bytes.count && Int(buffer.next) == model.next && buffer.hasLost == hasLost)
                // The memory follows what's kept: part of a block before it, and of one after it.
                #expect(buffer.capacity <= (keptNow == 0 ? 0 : max(4096, keptNow + 2 * Self.block)) && buffer.capacity >= keptNow)
                #expect(pool.byteCount <= pool.limit)
            }
            if pick(1) == 0, model.bytes.count > model.next {
                let bound = model.next + pick(model.bytes.count - model.next)
                buffer.cut(at: UInt64(bound), givingBackTo: &pool)
                #expect(Int(buffer.end) == bound && buffer.capacity <= (bound == model.base ? 0 : max(4096, bound - model.base + 2 * Self.block)))
            }
            // (Or freed with the buffer.)
            if pick(1) == 0 { buffer.release(givingBackTo: &pool); #expect(buffer.capacity == 0) }
        }
    }

    /// A connection has all its blocks back once its streams are over, however they end, and those it keeps hold no more than was written.
    @Test func connectionGivesBack() {
        let link = QUICTestLink(QUICTestServer.Options(), QUICConfiguration())
        #expect(link.connect())
        let ids = (0..<20).map { _ in link.client.openStream()! }, data = SampleBytes.random(100_000, seed: 7)
        for (index, id) in ids.enumerated() {
            _ = link.client.write(data.span.bytes.extracting(first: index % 2 == 0 ? 13 : data.count), to: id)
        }
        for (index, id) in ids.enumerated() {
            if index % 5 == 0 { link.client.reset(id, code: 1) } else { link.client.finish(id) }
        }
        #expect(link.run { link in ids.allSatisfy { link.client.isDelivered($0) } && link.isQuiet })
        #expect(link.client.sendBuffer.kept == 0 && link.client.sendingMemory.kept == 0)
        #expect(link.client.sendingMemory.spare > 0 && link.client.sendingMemory.spare <= RingPool.maximumByteCount)
        #expect(link.client.error == nil)
    }
}
