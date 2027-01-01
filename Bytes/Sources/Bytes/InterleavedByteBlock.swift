#if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
// Public: inlinable code calls the header's `static inline` wrappers.
public import CBytesNEON
#endif

/// Sixty-four bytes tested together into 64-bit masks, as ``ByteBlock``'s are, for a loop that takes many masks of each block.
///
/// ```swift
/// let block = text.interleavedByteBlock(at: offset)
/// let quotes = block.mask { $0.matching(UInt8(ascii: "\"")) }
/// let digits = block.mask { ByteMatches(($0.vector &- SIMD16(repeating: 0x30)) .< SIMD16(repeating: 10)) }
/// ```
///
/// On NEON the bytes are loaded four ways interleaved (`ld4`: byte i in lane i / 4 of vector i % 4), and four vectors of matches gather into a mask by shifts that insert
/// (`sri`, `shrn`): 5 vector instructions a mask against ``ByteBlock``'s 9, for a load that takes longer. A few masks that the next step waits for are faster with a
/// ``ByteBlock``; a dozen are faster with this. Elsewhere it is a ``ByteBlock``.
///
/// The lanes' order isn't part of the API: tests see 16 of the 64 bytes at a time, and which ones doesn't matter to a test of each byte by itself.
@frozen
public struct InterleavedByteBlock: Sendable {
    @usableFromInline var lanes0, lanes1, lanes2, lanes3: ByteLanes

    @inlinable @inline(__always)
    init(_ lanes0: ByteLanes, _ lanes1: ByteLanes, _ lanes2: ByteLanes, _ lanes3: ByteLanes) {
        (self.lanes0, self.lanes1, self.lanes2, self.lanes3) = (lanes0, lanes1, lanes2, lanes3)
    }

    /// Loads 64 bytes.
    ///
    /// - Precondition: Unsafe: 64 bytes are readable at `bytes`; any alignment.
    @unsafe @inlinable @inline(__always)
    public init(loadingFrom bytes: UnsafeRawPointer) {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        // Unsafe: a load of 64 bytes. Safe: the precondition.
        let vectors = unsafe bytes_load4(bytes)
        self.init(ByteLanes(vectors.v0), ByteLanes(vectors.v1), ByteLanes(vectors.v2), ByteLanes(vectors.v3))
        #else
        // Unsafe: loads of 16 bytes each. Safe: the precondition.
        unsafe self.init(ByteLanes(bytes.loadUnaligned(as: SIMD16<UInt8>.self)), ByteLanes(bytes.loadUnaligned(fromByteOffset: 16, as: SIMD16<UInt8>.self)),
                         ByteLanes(bytes.loadUnaligned(fromByteOffset: 32, as: SIMD16<UInt8>.self)), ByteLanes(bytes.loadUnaligned(fromByteOffset: 48, as: SIMD16<UInt8>.self)))
        #endif
    }

    /// The bytes that pass `test`, one bit each: byte i in bit i.
    ///
    /// - Parameter test: Builds the matches for 16 of the bytes.
    @inlinable @inline(__always)
    public func mask(_ test: (ByteLanes) -> ByteMatches) -> UInt64 {
        let (a, b, c, d) = (test(lanes0), test(lanes1), test(lanes2), test(lanes3))
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        // Each step keeps the upper bits and shifts the other's in below them: two matches in a lane's top bits, then four, then those twice, of which a narrowing
        // shift takes one from each lane. Only the matches' high bits are read.
        let fours = bytes_sri2(bytes_sri1(d.highBits, c.highBits), bytes_sri1(b.highBits, a.highBits))
        return bytes_shrn4(bytes_sri4(fours, fours))
        #else
        return ByteBlock.gather(a, b, c, d)
        #endif
    }

    /// The bits that any of four neighbouring bytes has: whether all of the block is ASCII is ``ByteLanes/nonASCII`` of this, or of many blocks' combined with `|`.
    @inlinable @inline(__always)
    public var combinedBits: ByteLanes { ByteLanes((lanes0.vector | lanes1.vector) | (lanes2.vector | lanes3.vector)) }

    /// Each of the eight bits of every byte: all that ``mask(_:)`` could be asked, for the price of three or four masks.
    ///
    /// Where a loop needs ten masks or more, it's cheaper to work them out from these, 64 bytes an operation (Cameron's "parallel bit streams"): `b6 & b5 & ~b4 & …`.
    @inlinable @inline(__always)
    public var bitPlanes: BitPlanes {
        #if NEONShuffle && (arch(arm64) || arch(arm64_32)) && !Portable
        // A transposition: neighbours' bits side by side, then pairs of them, then halves of bytes. Bits 0, 2, 4, 6 of two lanes in one, and bits 1, 3, 5, 7.
        let ones = SIMD16<UInt8>(repeating: 0x55), twos = SIMD16<UInt8>(repeating: 0x33)
        let one = SIMD16<UInt8>(repeating: 1), two = SIMD16<UInt8>(repeating: 2)
        let (a, b, c, d) = (lanes0.vector, lanes1.vector, lanes2.vector, lanes3.vector)
        let evenAB = a & ones | (b &<< one) & ~ones, oddAB = (a &>> one) & ones | b & ~ones
        let evenCD = c & ones | (d &<< one) & ~ones, oddCD = (c &>> one) & ones | d & ~ones
        // Bits 0 and 4, 2 and 6, 1 and 5, 3 and 7, of four lanes that are neighbours in the text.
        // (Behind barriers, which are no instructions: LLVM moved these steps past the `uzp`s below and did them for a few bytes at a time.)
        let bits04 = bytes_opaque(evenAB & twos | (evenCD &<< two) & ~twos), bits26 = bytes_opaque((evenAB &>> two) & twos | evenCD & ~twos)
        let bits15 = bytes_opaque(oddAB & twos | (oddCD &<< two) & ~twos), bits37 = bytes_opaque((oddAB &>> two) & twos | oddCD & ~twos)
        let first = bytes_uzp1(bits04, bits26), second = bytes_uzp2(bits04, bits26), third = bytes_uzp1(bits15, bits37), fourth = bytes_uzp2(bits15, bits37)
        let bits02 = bitCast(bytes_sli4(first, second), to: SIMD2<UInt64>.self), bits46 = bitCast(bytes_sri4(second, first), to: SIMD2<UInt64>.self)
        let bits13 = bitCast(bytes_sli4(third, fourth), to: SIMD2<UInt64>.self), bits57 = bitCast(bytes_sri4(fourth, third), to: SIMD2<UInt64>.self)
        return BitPlanes(bits02[0], bits13[0], bits02[1], bits13[1], bits46[0], bits57[0], bits46[1], bits57[1])
        #else
        return BitPlanes(bit(0), bit(1), bit(2), bit(3), bit(4), bit(5), bit(6), bit(7))
        #endif
    }

    /// Eight classes of bytes, as the bits of ``BitPlanes``: a byte is in class i if bit i is set in both tables, in `low` at its lower half and in `high` at its upper half.
    ///
    /// What a tokenizer asks of every byte, for two lookups each 16 bytes and one ``bitPlanes``, whatever the classes are. (Langdale and Lemire, "Parsing Gigabytes of JSON per Second", 2019.)
    ///
    /// ```swift
    /// // Bit 0: a comma 0x2C. Bit 1: a digit 0x30 to 0x39.
    /// let low = SIMD16<UInt8>(2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 0, 0, 1, 0, 0, 0), high = SIMD16<UInt8>(0, 0, 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    /// let classes = block.classes(low: low, high: high) // classes.bit0: the commas
    /// ```
    ///
    /// Two halves that are each in a class of the same bit are in it together as well: classes with several halves on both sides need care, or a bit each.
    ///
    /// - Note: Where lookups aren't single instructions (``ByteLanes/isLookupVectorized``), masks from ``bitPlanes`` are faster.
    @inlinable @inline(__always)
    public func classes(low: SIMD16<UInt8>, high: SIMD16<UInt8>) -> BitPlanes {
        // (Written out: as a nested function for each vector it was called and not inlined.)
        let half = SIMD16<UInt8>(repeating: 0x0F), four = SIMD16<UInt8>(repeating: 4)
        let a = ByteLanes(lanes0.vector & half).lookup(in: low) & ByteLanes(lanes0.vector &>> four).lookup(in: high)
        let b = ByteLanes(lanes1.vector & half).lookup(in: low) & ByteLanes(lanes1.vector &>> four).lookup(in: high)
        let c = ByteLanes(lanes2.vector & half).lookup(in: low) & ByteLanes(lanes2.vector &>> four).lookup(in: high)
        let d = ByteLanes(lanes3.vector & half).lookup(in: low) & ByteLanes(lanes3.vector &>> four).lookup(in: high)
        return InterleavedByteBlock(ByteLanes(a), ByteLanes(b), ByteLanes(c), ByteLanes(d)).bitPlanes
    }

    /// Bit `index` of every byte.
    @inlinable @inline(__always)
    public func bit(_ index: Int) -> UInt64 {
        mask { ByteMatches(highBits: $0.vector &<< SIMD16(repeating: UInt8(truncatingIfNeeded: 7 &- index))) }
    }
}

/// The bits of 64 bytes by their place: byte i's bit 3 is bit i of ``bit3`` (``InterleavedByteBlock/bitPlanes``).
@frozen
public struct BitPlanes: Sendable {
    public let bit0, bit1, bit2, bit3, bit4, bit5, bit6, bit7: UInt64

    @inlinable @inline(__always)
    init(_ bit0: UInt64, _ bit1: UInt64, _ bit2: UInt64, _ bit3: UInt64, _ bit4: UInt64, _ bit5: UInt64, _ bit6: UInt64, _ bit7: UInt64) {
        (self.bit0, self.bit1, self.bit2, self.bit3) = (bit0, bit1, bit2, bit3)
        (self.bit4, self.bit5, self.bit6, self.bit7) = (bit4, bit5, bit6, bit7)
    }
}

public extension RawSpan {
    /// The 64 bytes at `offset`, for many masks.
    ///
    /// - Precondition: `offset >= 0` and `offset + 64 <= byteCount`.
    @inlinable @inline(__always)
    func interleavedByteBlock(at offset: Int) -> InterleavedByteBlock {
        precondition(offset >= 0 && offset <= byteCount &- 64, "a 64-byte block past the span's end")
        // Unsafe: a load through the span's pointer. Safe: the precondition puts the 64 bytes inside the span.
        return withUnsafeBytes { unsafe InterleavedByteBlock(loadingFrom: $0.baseAddress.unsafelyUnwrapped + offset) }
    }
}
