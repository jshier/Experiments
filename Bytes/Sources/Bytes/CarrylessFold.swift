#if HardwareCRC && arch(arm64) && !Portable
// Public: the inlinable fold calls the header's `static inline` wrappers.
public import CBytesCRC

/// One step of carry-less-multiply folding, the building block of folded CRCs: CRC-32 here, and BytesCompression's
/// CRC-64 and bzip2 CRC. Only on ARM64 with the `HardwareCRC` trait and without `Portable`.
public enum CarrylessFold {
    /// Folds `x` forward over the bits that `constants` were made for, and adds (XORs) `data`:
    /// `x.low × constants.low ⊕ x.high × constants.high ⊕ data`, carry-less. Two `pmull`s (`pmull`, `pmull2`) and
    /// an `eor3` (two `eor`s on a CPU without the SHA-3 extension).
    ///
    /// - Parameters:
    ///   - x: The 128 bits to fold forward, as a polynomial in the CRC's bit order.
    ///   - data: The block to add at the folded position.
    ///   - constants: x^(n + 64) and x^n mod P (in the CRC's bit order) for a fold of n bits, low and high lane.
    /// - Returns: The folded block.
    @inlinable @inline(__always)
    public static func fold(_ x: SIMD16<UInt8>, _ data: SIMD16<UInt8>, _ constants: SIMD16<UInt8>) -> SIMD16<UInt8> {
        let low = bytes_crc_pmull_low(x, constants), high = bytes_crc_pmull_high(x, constants)
        return hasEOR3 ? bytes_crc_eor3(low, high, data) : low ^ high ^ data
    }

    /// Whether this build has `eor3` (the SHA-3 extension: every Apple silicon Mac): a constant, so the test folds
    /// away. (A property, not the comparison in place: there it's a "will never be executed" warning.)
    @inlinable @inline(__always)
    static var hasEOR3: Bool { BYTES_HAS_EOR3 != 0 }
}
#endif
