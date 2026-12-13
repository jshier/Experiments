/// A bit order known at compile time, for ``BitRegister``: ``MostSignificantFirst`` or ``LeastSignificantFirst``.
///
/// The register's shifts switch over ``bitOrder``, which folds to one case once the order is a concrete type (inside
/// generic code, a `switch` over a ``BitOrder`` folds where `==` stays a call).
public protocol StaticBitOrder {
    /// The order, as a run-time value.
    static var bitOrder: BitOrder { get }
}

/// The most significant bit of each byte first (bzip2, RAR, JPEG): the next bit is bit 63 of ``BitRegister/bits``.
public enum MostSignificantFirst: StaticBitOrder {
    @inlinable @inline(__always)
    public static var bitOrder: BitOrder { .mostSignificantFirst }
}

/// The least significant bit of each byte first (DEFLATE, Brotli, LZW): the next bit is bit 0 of
/// ``BitRegister/bits``.
public enum LeastSignificantFirst: StaticBitOrder {
    @inlinable @inline(__always)
    public static var bitOrder: BitOrder { .leastSignificantFirst }
}

// The register's primitives, one switch each: specialized for an order, only its case is left.
extension StaticBitOrder {
    /// 8 bytes loaded little-endian, as the next 64 bits in the register's order.
    @export(implementation) @inline(__always)
    static func _streamWord(_ littleEndian: UInt64) -> UInt64 {
        switch bitOrder {
        case .mostSignificantFirst: littleEndian.byteSwapped
        case .leastSignificantFirst: littleEndian
        }
    }

    /// `bits` with `word` placed after its first `count` bits (0 through 63).
    @export(implementation) @inline(__always)
    static func _append(_ word: UInt64, to bits: UInt64, after count: Int) -> UInt64 {
        switch bitOrder {
        case .mostSignificantFirst: bits | word &>> UInt64(truncatingIfNeeded: count)
        case .leastSignificantFirst: bits | word &<< UInt64(truncatingIfNeeded: count)
        }
    }

    /// One byte placed after the first `count` bits (0 through 56).
    @export(implementation) @inline(__always)
    static func _appendByte(_ byte: UInt64, to bits: UInt64, after count: Int) -> UInt64 {
        switch bitOrder {
        case .mostSignificantFirst: bits | byte &<< UInt64(truncatingIfNeeded: 56 &- count)
        case .leastSignificantFirst: bits | byte &<< UInt64(truncatingIfNeeded: count)
        }
    }

    /// The first `n` bits, right-aligned: 1 through 63 (most significant first gives all of `bits` for 0).
    @export(implementation) @inline(__always)
    static func _peek(_ bits: UInt64, _ n: Int) -> UInt64 {
        switch bitOrder {
        case .mostSignificantFirst: bits &>> UInt64(truncatingIfNeeded: 64 &- n)
        case .leastSignificantFirst: bits & ((1 &<< UInt64(truncatingIfNeeded: n)) &- 1)
        }
    }

    /// The first `n` bits, right-aligned: 0 through 63, 0 giving 0 without a branch.
    @export(implementation) @inline(__always)
    static func _first(_ bits: UInt64, _ n: Int) -> UInt64 {
        switch bitOrder {
        case .mostSignificantFirst: (bits &>> 1) &>> UInt64(truncatingIfNeeded: 63 &- n)
        case .leastSignificantFirst: bits & ((1 &<< UInt64(truncatingIfNeeded: n)) &- 1)
        }
    }

    /// `bits` without its first `n` (0 through 63).
    @export(implementation) @inline(__always)
    static func _dropping(_ n: Int, from bits: UInt64) -> UInt64 {
        switch bitOrder {
        case .mostSignificantFirst: bits &<< UInt64(truncatingIfNeeded: n)
        case .leastSignificantFirst: bits &>> UInt64(truncatingIfNeeded: n)
        }
    }
}

/// A fast bit reader's state as a plain value: up to 63 bits in a register and the next byte to load, refilled 8 bytes
/// at a time. The memory it reads isn't stored: each refill is given it.
///
/// For decode loops that keep their state in registers. A loop copies the register into a local, passes it by value to
/// the static functions it calls, and stores it back after; ``BitBuffer`` is the safe reader over a span for everything
/// else.
///
/// ```swift
/// var bits = BitRegister<MostSignificantFirst>()
/// while decoding {
///     unsafe bits.refill(from: input)                      // 8 readable bytes at `input + bits.nextByte`
///     let entry = table[Int(bits.peek(bitCount: 11))]     // an 11-bit lookup
///     bits.consume(bitCount: Int(entry & 31))
///     let extra = bits.read(bitCount: Int(entry >> 5 & 31))
/// }
/// ```
///
/// A refill guarantees 56 bits (``bitCount`` becomes 56 through 63). The unchecked refills ``refill(from:)-(UnsafeRawPointer)``
/// and ``seek(toBitPosition:from:)`` load 8 bytes at ``nextByte``, so a decoder keeps 8 bytes of slack past its data
/// (zeros past its end, which read as data: it checks ``bitPosition`` against its data's end where that matters).
/// ``refill(from:byteCount:)`` and ``refill(from:)-(RawSpan)`` read nothing past the data and add zeros there.
///
/// The stored properties are public and settable: decoders move ``nextByte`` when they move their input, and load a
/// refill's word ahead (``word(at:)`` then ``refill(with:)``). Keep ``bitCount`` within 0 through 63 and ``nextByte``
/// at least 0: outside them refills stay within the data (the span refill checks every load) but don't keep their
/// promise of 56 bits, and a far negative ``bitCount`` makes a slow refill loop for as long as it takes to count up.
@frozen
public struct BitRegister<Order: StaticBitOrder>: BitwiseCopyable, Sendable {
    /// The buffered bits: the next at bit 63 (``MostSignificantFirst``) or bit 0 (``LeastSignificantFirst``).
    /// ``bitCount`` of them are valid; the bits past them hold zeros or the next bytes' bits, which the next refill ORs
    /// in again at the same places.
    public var bits: UInt64
    /// The valid bits in ``bits``: 0 through 63, and at least 56 after a refill.
    public var bitCount: Int
    /// The next byte to load, from the start of the memory refills are given.
    public var nextByte: Int

    /// Creates an empty register whose first refill loads from `byteOffset`.
    ///
    /// - Parameter byteOffset: The first byte to load, at least 0.
    @export(implementation) @inline(__always)
    public init(byteOffset: Int = 0) {
        bits = 0
        bitCount = 0
        nextByte = byteOffset
    }

    /// The next bit's position: bits consumed from the start of the memory.
    @export(implementation) @inline(__always)
    public var bitPosition: Int { nextByte &<< 3 &- bitCount }

    /// Fills ``bits`` to at least 56 valid bits from `word`, the 8 bytes at ``nextByte`` in stream order
    /// (``word(at:)``, loaded before the last bits were consumed: ``nextByte`` doesn't move until a refill).
    ///
    /// Afterwards all 64 bits of ``bits`` are the stream's from ``bitPosition``, not only the ``bitCount`` it counts
    /// (provided the bits past ``bitCount`` held zeros or the stream's, as every refill and consume leaves them). Until
    /// the next refill, after consuming `n` bits, the first `64 - n` are still the stream's: a decoder that bounds what
    /// a symbol consumes can look its next symbol up before refilling, beyond ``bitCount``, by reading ``bits``
    /// directly (RAR's fast loops do). The byte-at-a-time refills near the end of the data don't promise this: they
    /// leave zeros past ``bitCount``.
    ///
    /// - Parameter word: The bytes at ``nextByte``.
    @export(implementation) @inline(__always)
    public mutating func refill(with word: UInt64) {
        bits = Order._append(word, to: bits, after: bitCount)
        // The whole bytes that fit: the count becomes 56 + (count % 8), which is count | 56.
        nextByte &+= (63 &- bitCount) &>> 3
        bitCount |= 56
    }

    /// The 8 bytes at ``nextByte`` in stream order, for ``refill(with:)``.
    ///
    /// - Parameter base: The start of the memory.
    /// - Returns: The bytes as ``refill(with:)`` takes them.
    /// - Precondition: 8 bytes are readable at `base + nextByte`.
    @unsafe @export(implementation) @inline(__always)
    public func word(at base: UnsafeRawPointer) -> UInt64 {
        // Unsafe: an unchecked 8-byte load. Safe: the caller guarantees 8 readable bytes there.
        Order._streamWord(UInt64(littleEndian: unsafe base.loadUnaligned(fromByteOffset: nextByte, as: UInt64.self)))
    }

    /// Fills ``bits`` to at least 56 valid bits: one unchecked 8-byte load. As ``refill(with:)``, it leaves all 64
    /// bits of ``bits`` the stream's from ``bitPosition``.
    ///
    /// - Parameter base: The start of the memory.
    /// - Precondition: 8 bytes are readable at `base + nextByte` (the caller's slack past its data).
    @unsafe @export(implementation) @inline(__always)
    public mutating func refill(from base: UnsafeRawPointer) {
        refill(with: unsafe word(at: base))
    }

    /// Fills ``bits`` to at least 56 valid bits from the `byteCount` bytes at `base`, zeros past them: one load while 8
    /// bytes remain, then a byte at a time out of line.
    ///
    /// - Parameters:
    ///   - base: The start of the memory.
    ///   - byteCount: The bytes readable at `base`.
    /// - Precondition: `byteCount` bytes are readable at `base`, and ``nextByte`` is at least 0.
    @unsafe @export(implementation) @inline(__always)
    public mutating func refill(from base: UnsafeRawPointer, byteCount: Int) {
        if likely(byteCount &- nextByte >= 8) {
            refill(with: unsafe word(at: base))
        } else {
            // Values in and out, not `inout`: the fields' addresses would keep them in memory on the fast path too.
            (bits, bitCount, nextByte) = unsafe Self._refillSlowly(bits, bitCount, nextByte, base, byteCount)
        }
    }

    /// Fills ``bits`` to at least 56 valid bits from `span`, zeros past its end: one load while 8 bytes remain, then a
    /// byte at a time out of line. Checked: any ``nextByte`` reads only within `span`.
    ///
    /// - Parameter span: The memory, from its start.
    @export(implementation) @inline(__always)
    public mutating func refill(from span: RawSpan) {
        if likely(nextByte >= 0 && span.byteCount &- nextByte >= 8) {
            // Unsafe: an unchecked load. Safe: the branch checked that 8 bytes remain at a nonnegative offset.
            let word = unsafe span.unsafeLoadUnaligned(fromUncheckedByteOffset: nextByte, as: UInt64.self)
            refill(with: Order._streamWord(UInt64(littleEndian: word)))
        } else {
            (bits, bitCount, nextByte) = Self._refillSlowly(bits, bitCount, nextByte, span)
        }
    }

    /// Within 8 bytes of the end: adds bytes one at a time until 56 bits are valid, zeros past the end.
    @unsafe @export(implementation) @inline(never)
    static func _refillSlowly(
        _ bits: UInt64, _ count: Int, _ next: Int, _ base: UnsafeRawPointer, _ byteCount: Int
    ) -> (UInt64, Int, Int) {
        var bits = bits
        var count = count
        var next = next
        // Below 56, so the count ends at 56 through 63, as the fast path's does.
        while count < 56 {
            // Unsafe: a byte load. Safe: below `byteCount`, which the caller guarantees readable.
            let byte = UInt(bitPattern: next) < UInt(bitPattern: byteCount)
                ? UInt64(unsafe base.load(fromByteOffset: next, as: UInt8.self)) : 0
            bits = Order._appendByte(byte, to: bits, after: count)
            next &+= 1
            count &+= 8
        }
        return (bits, count, next)
    }

    /// ``refill(from:)-(RawSpan)``'s bytes one at a time, checked.
    @export(implementation) @inline(never)
    static func _refillSlowly(_ bits: UInt64, _ count: Int, _ next: Int, _ span: RawSpan) -> (UInt64, Int, Int) {
        var bits = bits
        var count = count
        var next = next
        while count < 56 {
            let byte = UInt(bitPattern: next) < UInt(bitPattern: span.byteCount)
                ? UInt64(span.load(fromByteOffset: next, as: UInt8.self)) : 0
            bits = Order._appendByte(byte, to: bits, after: count)
            next &+= 1
            count &+= 8
        }
        return (bits, count, next)
    }

    /// The next bits, right-aligned, without consuming them.
    ///
    /// - Parameter count: The number of bits, 1 through 56; they must be valid (``bitCount``). (Most significant
    ///   first gives all of ``bits`` for 0: use ``read(bitCount:)`` where a count can be 0.)
    /// - Returns: The bits; the first is the most significant for ``MostSignificantFirst``, the least significant for
    ///   ``LeastSignificantFirst``.
    @export(implementation) @inline(__always)
    public func peek(bitCount count: Int) -> UInt64 {
        assert(count >= 1 && count <= 56, "Peeked \(count) bits: 1 through 56")
        return Order._peek(bits, count)
    }

    /// Drops the next bits.
    ///
    /// - Parameter count: The number of bits, 0 through ``bitCount``.
    @export(implementation) @inline(__always)
    public mutating func consume(bitCount count: Int) {
        bits = Order._dropping(count, from: bits)
        bitCount &-= count
    }

    /// Reads and consumes the next bits, without a branch for 0. Doesn't refill.
    ///
    /// - Parameter count: The number of bits, 0 through 56; they must be valid (``bitCount``). More than 56 gives wrong
    ///   bits.
    /// - Returns: The bits, right-aligned, as ``peek(bitCount:)`` returns them; 0 for 0 bits.
    @export(implementation) @inline(__always)
    public mutating func read(bitCount count: Int) -> UInt64 {
        assert(count >= 0 && count <= 56, "Read \(count) bits: 0 through 56")
        let value = Order._first(bits, count)
        consume(bitCount: count)
        return value
    }

    /// Consumes the bits up to the next byte boundary; nothing if already on one.
    @export(implementation) @inline(__always)
    public mutating func alignToByte() {
        consume(bitCount: bitCount & 7)
    }

    /// Moves to bit `position` and refills, unchecked.
    ///
    /// - Parameters:
    ///   - position: The bit to read next, from `base`; at least 0.
    ///   - base: The start of the memory.
    /// - Precondition: 8 bytes are readable at `base + position / 8`.
    @unsafe @export(implementation) @inline(__always)
    public mutating func seek(toBitPosition position: Int, from base: UnsafeRawPointer) {
        nextByte = position &>> 3
        bits = 0
        bitCount = 0
        unsafe refill(from: base)
        consume(bitCount: position & 7)
    }
}
