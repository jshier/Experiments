/// The CRC-16 of ARC, LHA, and StuffIt (CRC-16/ARC, also called CRC-16/IBM: polynomial 0x8005, reflected, initial
/// and final value 0), computed incrementally.
///
/// ```swift
/// var crc = CRC16ARC()
/// crc.update(chunk)            // as many times as needed
/// guard crc.value == expected else { … }
///
/// let checksum = CRC16ARC.checksum(data.span.bytes)
/// ```
///
/// Folded with carry-less multiplies from 64 bytes on ARM64 (with the `HardwareCRC` trait, as CRC-32), and sixteen bytes at a
/// time from tables otherwise: a byte at a time, about 400 MB/s, took longer than decoding the LHA files it checks.
public struct CRC16ARC: Hashable, Sendable {
    /// The checksum of everything added so far.
    public var value: UInt16 {
        @inlinable @inline(__always) get { storedValue }
    }

    /// `value`'s storage: internal, for the inlinable `update` to set.
    @export(implementation)
    var storedValue: UInt16

    /// Creates a CRC of no bytes yet, or continuing from the checksum of earlier bytes.
    ///
    /// - Parameter value: The checksum of the earlier bytes; 0 for none.
    @inlinable @inline(__always)
    public init(continuing value: UInt16 = 0) {
        storedValue = value
    }

    /// Adds `bytes` to the checksum.
    ///
    /// - Parameter bytes: The bytes to add.
    @inlinable @inline(__always)
    public mutating func update(_ bytes: RawSpan) {
        storedValue = Self._update(storedValue, bytes)
    }

    /// Adds `bytes` to the checksum.
    ///
    /// - Parameter bytes: The bytes to add.
    @inlinable @inline(__always)
    public mutating func update(_ bytes: Span<UInt8>) {
        update(bytes.bytes)
    }

    /// Computes the checksum of `bytes`.
    ///
    /// - Parameters:
    ///   - bytes: The bytes to checksum.
    ///   - value: The checksum of earlier bytes; 0 for none.
    /// - Returns: The CRC-16 of the earlier bytes followed by `bytes`.
    @inlinable @inline(__always)
    public static func checksum(_ bytes: RawSpan, continuing value: UInt16 = 0) -> UInt16 {
        _update(value, bytes)
    }

    /// Computes the checksum of `bytes`.
    ///
    /// - Parameters:
    ///   - bytes: The bytes to checksum.
    ///   - value: The checksum of earlier bytes; 0 for none.
    /// - Returns: The CRC-16 of the earlier bytes followed by `bytes`.
    @inlinable @inline(__always)
    public static func checksum(_ bytes: Span<UInt8>, continuing value: UInt16 = 0) -> UInt16 {
        _update(value, bytes.bytes)
    }

    /// The register after `bytes`. Not inlinable: the table stays in Bytes.
    ///
    /// - Parameters:
    ///   - state: The register: the checksum so far.
    ///   - bytes: The bytes to add.
    /// - Returns: The updated register.
    @usableFromInline
    static func _update(_ state: UInt16, _ bytes: RawSpan) -> UInt16 {
        guard bytes.byteCount > 0 else { return state }
        let tables = Self.tables
        let table = tables.span
        precondition(table.count == 2048) // Folds every lookup's check.
        #if HardwareCRC && arch(arm64) && !Portable
        if bytes.byteCount >= 64 {
            let folded = bytes.withUnsafeBytes { buffer in
                // Unsafe: the base address of a nonempty buffer. Safe: `fold` reads its `count` bytes, at least 64.
                unsafe fold(state, buffer.baseAddress!, buffer.count)
            }
            let words = bitCast(folded.state, to: SIMD2<UInt64>.self)
            let state = slice(slice(0, UInt64(littleEndian: words[0]), table), UInt64(littleEndian: words[1]), table)
            return update(state, bytes.extracting(droppingFirst: folded.count), table)
        }
        #endif
        return update(state, bytes, table)
    }

    /// The register after `bytes`, eight at a time with the tables (slicing by 8), or sixteen in the builds that have only
    /// this.
    private static func update(_ state: UInt16, _ bytes: RawSpan, _ table: Span<UInt16>) -> UInt16 {
        // As CRC-64's: no checks once the table's size is known, as every index is a byte plus a multiple of 256.
        precondition(table.count == 2048)
        var state = state
        #if !HardwareCRC || !arch(arm64) || Portable
        // Sixteen at a time first: only two of the lookups wait for the last step's, so twice the bytes take little longer.
        let upperTables = Self.upperTables
        let upper = upperTables.span
        precondition(upper.count == 2048)
        let pairs = bytes.chunks(of: InlineArray<16, UInt8>.self)
        for index in pairs.indices {
            let words = bitCast(pairs[index], to: SIMD2<UInt64>.self)
            state = slice(0, UInt64(littleEndian: words[1]), table) ^ slice(state, UInt64(littleEndian: words[0]), upper)
        }
        let bytes = bytes.extracting(droppingFirst: bytes.byteCount & ~15)
        #endif
        let words = bytes.chunks(of: InlineArray<8, UInt8>.self)
        for index in words.indices {
            state = slice(state, UInt64(littleEndianBytes: words[index]), table)
        }
        let tail = Span<UInt8>(viewing: bytes.extracting(droppingFirst: bytes.byteCount & ~7))
        for index in tail.indices {
            state = table[Int((state ^ UInt16(tail[index])) & 0xFF)] ^ state &>> 8
        }
        return state
    }

    /// The register after the 8 bytes `word` (little-endian): only the first two mix with the register.
    @inline(__always)
    private static func slice(_ state: UInt16, _ word: UInt64, _ table: Span<UInt16>) -> UInt16 {
        let word = word ^ UInt64(state)
        return table[7 &* 256 &+ Int(word & 0xFF)] ^ table[6 &* 256 &+ Int(word &>> 8 & 0xFF)]
            ^ table[5 &* 256 &+ Int(word &>> 16 & 0xFF)] ^ table[4 &* 256 &+ Int(word &>> 24 & 0xFF)]
            ^ table[3 &* 256 &+ Int(word &>> 32 & 0xFF)] ^ table[2 &* 256 &+ Int(word &>> 40 & 0xFF)]
            ^ table[256 &+ Int(word &>> 48 & 0xFF)] ^ table[Int(word &>> 56)]
    }
}

// MARK: - Apple silicon

#if HardwareCRC && arch(arm64) && !Portable
extension CRC16ARC {
    // Folding constants, as CRC-64's: x^(d + 63) and x^(d - 1) mod P, bit-reflected, here 16 bits at the top of each
    // 64-bit lane. The tests check the folded CRC against the definition at every length to 600 bytes.
    private static var fold512: SIMD16<UInt8> {
        bitCast(SIMD2<UInt64>(0xC450_0000_0000_0000, 0x8101_0000_0000_0000), to: SIMD16<UInt8>.self)
    }

    private static var fold128: SIMD16<UInt8> {
        bitCast(SIMD2<UInt64>(0xCCD0_0000_0000_0000, 0xC100_0000_0000_0000), to: SIMD16<UInt8>.self)
    }

    /// ``CRCFold/fold(_:_:_:reversed:fold512:fold128:)`` for this CRC: the register XORed into the first two bytes.
    @inline(never)
    private static func fold(_ state: UInt16, _ input: UnsafeRawPointer, _ count: Int) -> (state: SIMD16<UInt8>, count: Int) {
        // Unsafe and safe as `CRCFold.fold`: `count` bytes at `input`, at least 64 (the caller checks).
        unsafe CRCFold.fold(
            bitCast(SIMD2<UInt64>(UInt64(state), 0), to: SIMD16<UInt8>.self), input, count, reversed: false, fold512: fold512, fold128: fold128
        )
    }
}
#endif
