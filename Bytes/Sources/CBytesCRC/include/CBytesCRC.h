// CPU instructions for CRC-32 that Swift can't express: ARM's carry-less multiply (`pmull`), three-way XOR
// (`eor3`), and CRC32 instructions. Swift's SIMD types have no carry-less multiply, and its `Builtin`
// module doesn't expose CPU-specific intrinsics. Each wrapper is `static inline`, so Swift inlines it as
// the instruction itself. Only defined where the CPU has them (every Apple silicon Mac and device);
// `Bytes` uses a portable table-driven CRC elsewhere, and on ARM64 with `BYTES_PORTABLE` defined (the
// package's `Portable` trait).

#ifndef C_BYTES_CRC_H
#define C_BYTES_CRC_H

#include <stdint.h>

#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32) && defined(__ARM_FEATURE_AES) && defined(__ARM_FEATURE_DOTPROD) && !defined(BYTES_PORTABLE)
#define BYTES_HAS_HARDWARE_CRC 1
#include <arm_acle.h>
#include <arm_neon.h>

/// 16 bytes, imported into Swift as `SIMD16<UInt8>`.
typedef uint8_t bytes_crc_u8x16 __attribute__((ext_vector_type(16)));

#define BYTES_CRC_INLINE static inline __attribute__((always_inline))

/// `pmull`: the low 64-bit lanes of `a` and `b` multiplied carry-less, a 128-bit product. Carry-less means the partial
/// products are combined with XOR instead of addition, so no carries run between bit positions: that is polynomial
/// multiplication over GF(2), the operation a CRC is built from. The library uses it to fold 16 or more bytes of
/// input into the running CRC in one step (`CarrylessFold`), far faster than a table lookup per byte.
BYTES_CRC_INLINE bytes_crc_u8x16 bytes_crc_pmull_low(bytes_crc_u8x16 a, bytes_crc_u8x16 b) {
    poly64x2_t x = vreinterpretq_p64_u8((uint8x16_t)a), y = vreinterpretq_p64_u8((uint8x16_t)b);
    return (bytes_crc_u8x16)vreinterpretq_u8_p128(vmull_p64(vgetq_lane_p64(x, 0), vgetq_lane_p64(y, 0)));
}

/// `pmull2`: the high 64-bit lanes of `a` and `b` multiplied carry-less, a 128-bit product: `pmull`'s twin for the
/// upper halves, so folding a 128-bit value takes one of each.
BYTES_CRC_INLINE bytes_crc_u8x16 bytes_crc_pmull_high(bytes_crc_u8x16 a, bytes_crc_u8x16 b) {
    return (bytes_crc_u8x16)vreinterpretq_u8_p128(vmull_high_p64(vreinterpretq_p64_u8((uint8x16_t)a), vreinterpretq_p64_u8((uint8x16_t)b)));
}

// `eor3` (the SHA-3 extension, every Apple silicon Mac). Whether this build has it is decided when the module is
// compiled (`__ARM_FEATURE_SHA3`), and exposed to Swift as `BYTES_HAS_EOR3`, a constant that folds; without the
// feature the wrapper is still declared (with the feature as a target attribute) for Swift to type-check, and Swift
// XORs twice instead of calling it.
#if defined(__ARM_FEATURE_SHA3)
#define BYTES_HAS_EOR3 1
#define BYTES_CRC_EOR3_INLINE BYTES_CRC_INLINE
#else
#define BYTES_HAS_EOR3 0
#define BYTES_CRC_EOR3_INLINE static inline __attribute__((target("sha3")))
#endif

/// `eor3`: a ⊕ b ⊕ c (bitwise exclusive OR of three vectors in one instruction, where plain NEON needs two). The CRC
/// folds use it to add a pair of products and the next input bytes together, since XOR is carry-less addition.
BYTES_CRC_EOR3_INLINE bytes_crc_u8x16 bytes_crc_eor3(bytes_crc_u8x16 a, bytes_crc_u8x16 b, bytes_crc_u8x16 c) {
    return (bytes_crc_u8x16)veor3q_u8((uint8x16_t)a, (uint8x16_t)b, (uint8x16_t)c);
}

/// Four 32-bit lanes, imported into Swift as `SIMD4<UInt32>`.
typedef uint32_t bytes_crc_u32x4 __attribute__((ext_vector_type(4)));

/// `acc` plus, in each 32-bit lane, the dot product of that lane's four bytes of `a` and of `b` (UDOT, `FEAT_DotProd`:
/// every Apple silicon CPU from the M1 on). Swift's SIMD types have no widening dot product: Adler-32 uses it for
/// the byte sums (against ones) and the position-weighted sums (against weights), 16 bytes in one instruction.
BYTES_CRC_INLINE bytes_crc_u32x4 bytes_crc_udot(bytes_crc_u32x4 acc, bytes_crc_u8x16 a, bytes_crc_u8x16 b) {
    return (bytes_crc_u32x4)vdotq_u32((uint32x4_t)acc, (uint8x16_t)a, (uint8x16_t)b);
}

/// The CRC32 instructions (`crc32x`, `crc32b`): `crc` updated with 8 bytes (little-endian) or one byte, unconditioned
/// (the caller inverts the CRC before and after, as the format requires). They use the polynomial of zlib, gzip, and
/// PNG. The library uses them for inputs too short to fold, for the tail the folding leaves, and to reduce the
/// folded 16 bytes to the final 32-bit CRC; each processes 8 bytes (or 1) in one instruction.
BYTES_CRC_INLINE uint32_t bytes_crc32_u64(uint32_t crc, uint64_t value) { return __crc32d(crc, value); }
BYTES_CRC_INLINE uint32_t bytes_crc32_u8(uint32_t crc, uint8_t value) { return __crc32b(crc, value); }

#endif

#endif
