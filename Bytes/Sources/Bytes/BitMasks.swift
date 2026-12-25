// Arithmetic on masks of 64 bytes, a bit each (`ByteBlock`).

#if HardwareCRC && arch(arm64) && !Portable
// Public: the inlinable property calls the header's `static inline` function.
public import CBytesCRC
#endif

public extension UInt64 {
    /// Each bit the XOR of itself and all below it: from a mask of quotes (``ByteBlock/mask(_:)``), what's inside them, each opening quote's bit included and each closing
    /// one's not.
    ///
    /// ```swift
    /// (0b0100_0010 as UInt64).prefixXOR // 0b0011_1110
    /// ```
    ///
    /// A carry-less product with all ones (`pmull`) with the `HardwareCRC` trait on ARM64; six shifts and XORs elsewhere.
    @inlinable @inline(__always)
    var prefixXOR: UInt64 {
        #if HardwareCRC && arch(arm64) && !Portable
        let product = bytes_crc_pmull_low(bitCast(SIMD2(self, 0), to: SIMD16<UInt8>.self), SIMD16(repeating: 0xFF))
        return bitCast(product, to: SIMD2<UInt64>.self)[0]
        #else
        var bits = self
        bits ^= bits &<< 1
        bits ^= bits &<< 2
        bits ^= bits &<< 4
        bits ^= bits &<< 8
        bits ^= bits &<< 16
        return bits ^ bits &<< 32
        #endif
    }
}
