import Bytes
import BytesTestSupport
import Testing

/// `BitRegister` in both orders against a reader that takes one bit at a time.
struct BitRegisterTests {
    /// The bits of `bytes` one at a time, then zeros past them.
    struct ReferenceBits {
        let bytes: [UInt8]
        let order: BitOrder

        func bit(_ position: Int) -> UInt64 {
            guard position < bytes.count * 8 else { return 0 }
            let byte = bytes[position / 8]
            let shift = order == .mostSignificantFirst ? 7 - position % 8 : position % 8
            return UInt64(byte >> UInt8(shift) & 1)
        }

        /// `count` bits from `position`, right-aligned: the first the most significant (`mostSignificantFirst`) or the
        /// least (`leastSignificantFirst`).
        func value(at position: Int, count: Int) -> UInt64 {
            var value: UInt64 = 0
            for index in 0..<count {
                switch order {
                case .mostSignificantFirst: value = value << 1 | bit(position + index)
                case .leastSignificantFirst: value |= bit(position + index) << UInt64(index)
                }
            }
            return value
        }
    }

    static func bytes(_ count: Int, seed: UInt64) -> [UInt8] {
        var generator = SplitMix64(seed: seed)
        return (0..<count).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
    }

    /// `read` for every count of 0 through 56 at every bit position of the first 64, and `peek` for 1 through 56.
    func readsAtEveryOffset<Order: StaticBitOrder>(_: Order.Type) {
        let data = Self.bytes(24, seed: 1)
        let reference = ReferenceBits(bytes: data, order: Order.bitOrder)
        data.withUnsafeBytes { buffer in
            for offset in 0..<64 {
                for count in 0...56 {
                    var bits = BitRegister<Order>()
                    // Unsafe: a seek's 8-byte load. Safe: at most byte 7 of 24.
                    unsafe bits.seek(toBitPosition: offset, from: buffer.baseAddress!)
                    #expect(bits.bitPosition == offset)
                    // A refill, then the bits before `offset` in its byte.
                    #expect(bits.bitCount + offset % 8 >= 56 && bits.bitCount + offset % 8 <= 63)
                    let expected = reference.value(at: offset, count: count)
                    if count > 0 { #expect(bits.peek(bitCount: count) == expected, "offset \(offset), count \(count)") }
                    #expect(bits.read(bitCount: count) == expected, "offset \(offset), count \(count)")
                    #expect(bits.bitPosition == offset + count)
                }
            }
        }
    }

    @Test func readsAtEveryOffsetMostSignificantFirst() { readsAtEveryOffset(MostSignificantFirst.self) }
    @Test func readsAtEveryOffsetLeastSignificantFirst() { readsAtEveryOffset(LeastSignificantFirst.self) }

    /// A long run of reads of random widths, refilled when short (unchecked, from data with 8 bytes of slack), each with
    /// the reference's bits; `alignToByte` now and then.
    func readsAStream<Order: StaticBitOrder>(_: Order.Type) {
        let data = Self.bytes(4096 + 8, seed: 2)
        let reference = ReferenceBits(bytes: data, order: Order.bitOrder)
        var generator = SplitMix64(seed: 3)
        data.withUnsafeBytes { buffer in
            var bits = BitRegister<Order>()
            var position = 0
            while position < 4000 * 8 {
                let count = Int(generator.next() % 57)
                if bits.bitCount < count {
                    // Unsafe: an 8-byte load. Safe: below byte 4000 + 8 of 4104.
                    unsafe bits.refill(from: buffer.baseAddress!)
                    #expect(bits.bitCount >= 56 && bits.bitCount <= 63)
                }
                #expect(bits.read(bitCount: count) == reference.value(at: position, count: count), "at \(position)")
                position += count
                if generator.next() % 16 == 0 {
                    bits.alignToByte()
                    position = (position + 7) & ~7
                }
                #expect(bits.bitPosition == position)
            }
        }
    }

    @Test func readsAStreamMostSignificantFirst() { readsAStream(MostSignificantFirst.self) }
    @Test func readsAStreamLeastSignificantFirst() { readsAStream(LeastSignificantFirst.self) }

    /// The checked refills (`refill(from:byteCount:)` and from a span) for every size of 0 through 16 and every start:
    /// the data's bits, then zeros, with 56 through 63 bits after each refill.
    func checkedRefills<Order: StaticBitOrder>(_: Order.Type) {
        let data = Self.bytes(16, seed: 4)
        for byteCount in 0...16 {
            let prefix = Array(data[..<byteCount])
            let reference = ReferenceBits(bytes: prefix, order: Order.bitOrder)
            for start in 0...(byteCount + 2) {
                // Memory holding exactly `byteCount` bytes, so a read past them would be outside the array.
                prefix.withUnsafeBytes { buffer in
                    var raw = BitRegister<Order>(byteOffset: start)
                    var spanned = BitRegister<Order>(byteOffset: start)
                    var position = start * 8
                    for _ in 0..<6 {
                        // Unsafe: the checked refill. Safe: `byteCount` bytes are readable at the base (any base, when
                        // there are none: nothing is read).
                        unsafe raw.refill(from: buffer.baseAddress ?? UnsafeRawPointer(bitPattern: 8)!, byteCount: byteCount)
                        spanned.refill(from: prefix.span.bytes)
                        #expect(raw.bitCount >= 56 && raw.bitCount <= 63)
                        #expect(raw.bitCount == spanned.bitCount && raw.nextByte == spanned.nextByte)
                        let count = 13
                        let expected = reference.value(at: position, count: count)
                        #expect(raw.read(bitCount: count) == expected, "size \(byteCount), start \(start), at \(position)")
                        #expect(spanned.read(bitCount: count) == expected)
                        position += count
                    }
                }
            }
        }
    }

    @Test func checkedRefillsMostSignificantFirst() { checkedRefills(MostSignificantFirst.self) }
    @Test func checkedRefillsLeastSignificantFirst() { checkedRefills(LeastSignificantFirst.self) }

    /// A refill near the end (a byte at a time) leaves 56 through 63 bits, never 64: a refill from a word after it must
    /// keep the count and the position (64 would move `nextByte` back a byte).
    func slowRefillThenWord<Order: StaticBitOrder>(_: Order.Type) {
        let data = Self.bytes(32, seed: 5)
        let reference = ReferenceBits(bytes: data, order: Order.bitOrder)
        data.withUnsafeBytes { buffer in
            for consumed in 0...63 {
                var bits = BitRegister<Order>()
                // Unsafe: an 8-byte load at byte 0 of 32. Safe: within the data.
                unsafe bits.refill(from: buffer.baseAddress!)
                bits.consume(bitCount: min(consumed, bits.bitCount))
                let position = bits.bitPosition
                // As if only 4 bytes were left: the byte-at-a-time path, then a word refill with the next 8.
                let limit = bits.nextByte + 4
                // Unsafe: the checked refill, then an 8-byte load. Safe: the first reads below byte 11, the second
                // below byte 24, of 32.
                unsafe bits.refill(from: buffer.baseAddress!, byteCount: limit)
                #expect(bits.bitCount >= 56 && bits.bitCount <= 63, "consumed \(consumed)")
                let next = bits.nextByte
                bits.refill(with: unsafe bits.word(at: buffer.baseAddress!))
                #expect(bits.bitCount >= 56 && bits.bitCount <= 63, "consumed \(consumed)")
                #expect(bits.nextByte == next, "consumed \(consumed)")
                #expect(bits.bitPosition == position)
                // Past the 4 bytes the slow refill added zeros: compare the bits before them.
                let valid = min(limit * 8 - position, 56)
                #expect(bits.peek(bitCount: valid) == reference.value(at: position, count: valid), "consumed \(consumed)")
            }
        }
    }

    @Test func slowRefillThenWordMostSignificantFirst() { slowRefillThenWord(MostSignificantFirst.self) }
    @Test func slowRefillThenWordLeastSignificantFirst() { slowRefillThenWord(LeastSignificantFirst.self) }

    /// The span refill with a negative `nextByte` reads nothing outside the span: zeros.
    @Test func spanRefillBeforeTheStart() {
        let data = Self.bytes(16, seed: 6)
        var bits = BitRegister<MostSignificantFirst>(byteOffset: -3)
        bits.refill(from: data.span.bytes)
        #expect(bits.bitCount >= 56)
        #expect(bits.read(bitCount: 24) == 0)
        #expect(bits.read(bitCount: 8) == UInt64(data[0]))
    }

    /// The checked refills with data flush against a guard page: every size of 0 through 16, read well past the end,
    /// fault on no access past the data.
    @Test func checkedRefillsAtAGuardPage() {
        let region = GuardedRegion()
        let data = Self.bytes(16, seed: 7)
        for byteCount in 0...16 {
            let buffer = unsafe region.buffer(byteCount, atEnd: true)
            // Unsafe: copying into the guarded buffer. Safe: `byteCount` bytes fit it.
            unsafe buffer.copyBytes(from: data[..<byteCount])
            let reference = ReferenceBits(bytes: Array(data[..<byteCount]), order: .mostSignificantFirst)
            let lsbReference = ReferenceBits(bytes: Array(data[..<byteCount]), order: .leastSignificantFirst)
            var raw = BitRegister<MostSignificantFirst>()
            var spanned = BitRegister<LeastSignificantFirst>()
            var position = 0
            while position < byteCount * 8 + 128 {
                // Unsafe: the checked refill and a span over the buffer. Safe: `byteCount` readable bytes at its base.
                unsafe raw.refill(from: UnsafeRawPointer(buffer.baseAddress!), byteCount: byteCount)
                unsafe spanned.refill(from: RawSpan(_unsafeBytes: UnsafeRawBufferPointer(buffer)))
                #expect(raw.read(bitCount: 40) == reference.value(at: position, count: 40))
                #expect(spanned.read(bitCount: 40) == lsbReference.value(at: position, count: 40))
                position += 40
            }
        }
    }
}
