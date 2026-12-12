// ARMv8's cryptography instructions, one wrapper per instruction: AES rounds (`aese`, `aesmc`), SHA-1, SHA-256, and
// SHA-512 steps (`sha1c`/`sha1p`/`sha1m`/`sha1h`/`sha1su0`/`sha1su1`, `sha256h`/`sha256h2`/`sha256su0`/`sha256su1`,
// `sha512h`/`sha512h2`/`sha512su0`/`sha512su1`),
// carry-less multiplication (`pmull`, for GHASH), and the byte reversals the hashes' big-endian words need. Swift
// has no public intrinsics; its `Builtin` module (a module with the Builtin feature) reaches some of these (`aese`,
// `aesmc`, `sha256h`, `pmull`) but not overloaded ones such as `tbl1` (LESSONS.md, 2026-11-28), so they stay here.
// Everything else (key schedules, rounds, modes, padding) is Swift, in `BytesCrypto`. Each wrapper is `static
// inline`, so Swift inlines it as the instruction itself.
//
// Only defined where the CPU has them (every Apple silicon Mac and device); `BytesCrypto` uses portable,
// constant-time Swift elsewhere, and on ARM64 with `BYTES_PORTABLE` defined (the package's `Portable` trait).

#ifndef C_BYTES_CRYPTO_H
#define C_BYTES_CRYPTO_H

#include <stdint.h>

#if defined(__aarch64__) && defined(__ARM_FEATURE_AES) && defined(__ARM_FEATURE_SHA2) && !defined(BYTES_PORTABLE)
#define BYTES_HAS_HARDWARE_CRYPTO 1
#include <arm_neon.h>

/// 16 bytes, imported into Swift as `SIMD16<UInt8>`.
typedef uint8_t bytes_crypto_u8x16 __attribute__((ext_vector_type(16)));
/// Four 32-bit words, imported into Swift as `SIMD4<UInt32>`.
typedef uint32_t bytes_crypto_u32x4 __attribute__((ext_vector_type(4)));
/// Two 64-bit words, imported into Swift as `SIMD2<UInt64>`.
typedef uint64_t bytes_crypto_u64x2 __attribute__((ext_vector_type(2)));

#define BYTES_CRYPTO_INLINE static inline __attribute__((always_inline))

// MARK: AES

/// `aese`: AddRoundKey with `key`, then SubBytes and ShiftRows.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_aese(bytes_crypto_u8x16 state, bytes_crypto_u8x16 key) {
    return (bytes_crypto_u8x16)vaeseq_u8((uint8x16_t)state, (uint8x16_t)key);
}

/// `aesmc`: MixColumns.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_aesmc(bytes_crypto_u8x16 state) {
    return (bytes_crypto_u8x16)vaesmcq_u8((uint8x16_t)state);
}

/// `aese` then `aesmc`: one full middle round but its key addition (which the next `aese` does). Apple's cores
/// fuse the pair.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_aes_round(bytes_crypto_u8x16 state, bytes_crypto_u8x16 key) {
    return (bytes_crypto_u8x16)vaesmcq_u8(vaeseq_u8((uint8x16_t)state, (uint8x16_t)key));
}

/// `aesd`: AddRoundKey with `key`, then InvShiftRows and InvSubBytes.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_aesd(bytes_crypto_u8x16 state, bytes_crypto_u8x16 key) {
    return (bytes_crypto_u8x16)vaesdq_u8((uint8x16_t)state, (uint8x16_t)key);
}

/// `aesimc`: InvMixColumns (also the equivalent inverse cipher's middle round keys).
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_aesimc(bytes_crypto_u8x16 state) {
    return (bytes_crypto_u8x16)vaesimcq_u8((uint8x16_t)state);
}

/// `aesd` then `aesimc`: one middle round of the equivalent inverse cipher but its key addition (which the next
/// `aesd` does). Apple's cores fuse the pair.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_aesd_round(bytes_crypto_u8x16 state, bytes_crypto_u8x16 key) {
    return (bytes_crypto_u8x16)vaesimcq_u8(vaesdq_u8((uint8x16_t)state, (uint8x16_t)key));
}

// MARK: SHA-1

/// `sha1c`: four rounds with the "choose" function.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1c(bytes_crypto_u32x4 abcd, uint32_t e, bytes_crypto_u32x4 wk) {
    return (bytes_crypto_u32x4)vsha1cq_u32((uint32x4_t)abcd, e, (uint32x4_t)wk);
}

/// `sha1p`: four rounds with the parity function.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1p(bytes_crypto_u32x4 abcd, uint32_t e, bytes_crypto_u32x4 wk) {
    return (bytes_crypto_u32x4)vsha1pq_u32((uint32x4_t)abcd, e, (uint32x4_t)wk);
}

/// `sha1m`: four rounds with the majority function.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1m(bytes_crypto_u32x4 abcd, uint32_t e, bytes_crypto_u32x4 wk) {
    return (bytes_crypto_u32x4)vsha1mq_u32((uint32x4_t)abcd, e, (uint32x4_t)wk);
}

/// `sha1h`: `e` rotated left by 30.
BYTES_CRYPTO_INLINE uint32_t bytes_sha1h(uint32_t e) { return vsha1h_u32(e); }

/// `sha1su0`: the first half of the message schedule update.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1su0(bytes_crypto_u32x4 w0, bytes_crypto_u32x4 w1, bytes_crypto_u32x4 w2) {
    return (bytes_crypto_u32x4)vsha1su0q_u32((uint32x4_t)w0, (uint32x4_t)w1, (uint32x4_t)w2);
}

/// `sha1su1`: the second half of the message schedule update.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1su1(bytes_crypto_u32x4 tw, bytes_crypto_u32x4 w3) {
    return (bytes_crypto_u32x4)vsha1su1q_u32((uint32x4_t)tw, (uint32x4_t)w3);
}

// MARK: SHA-256

/// `sha256h`: four rounds, updating ABCD.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha256h(bytes_crypto_u32x4 abcd, bytes_crypto_u32x4 efgh, bytes_crypto_u32x4 wk) {
    return (bytes_crypto_u32x4)vsha256hq_u32((uint32x4_t)abcd, (uint32x4_t)efgh, (uint32x4_t)wk);
}

/// `sha256h2`: four rounds, updating EFGH.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha256h2(bytes_crypto_u32x4 efgh, bytes_crypto_u32x4 abcd, bytes_crypto_u32x4 wk) {
    return (bytes_crypto_u32x4)vsha256h2q_u32((uint32x4_t)efgh, (uint32x4_t)abcd, (uint32x4_t)wk);
}

/// `sha256su0`: the first half of the message schedule update.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha256su0(bytes_crypto_u32x4 w0, bytes_crypto_u32x4 w1) {
    return (bytes_crypto_u32x4)vsha256su0q_u32((uint32x4_t)w0, (uint32x4_t)w1);
}

/// `sha256su1`: the second half of the message schedule update.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha256su1(bytes_crypto_u32x4 tw, bytes_crypto_u32x4 w2, bytes_crypto_u32x4 w3) {
    return (bytes_crypto_u32x4)vsha256su1q_u32((uint32x4_t)tw, (uint32x4_t)w2, (uint32x4_t)w3);
}

// MARK: SHA-512

// ARMv8.2's SHA-512 instructions (every Apple silicon Mac and A13-or-later device has them). Whether this build
// has them is decided when the module is compiled (`__ARM_FEATURE_SHA512`, which Swift's importer defines for
// arm64 macOS), and exposed to Swift as `BYTES_HAS_SHA512_INSTRUCTIONS`, a constant that folds. Without the
// feature, the wrappers are still declared (with the feature as a target attribute, so they compile) for Swift
// to type-check, and Swift takes its portable path instead of calling them.
#if defined(__ARM_FEATURE_SHA512)
#define BYTES_HAS_SHA512_INSTRUCTIONS 1
#define BYTES_CRYPTO_SHA512_INLINE BYTES_CRYPTO_INLINE
#else
#define BYTES_HAS_SHA512_INSTRUCTIONS 0
#define BYTES_CRYPTO_SHA512_INLINE static inline __attribute__((target("sha3")))
#endif

/// `sha512h`: the first half of two rounds. `sum` is GH plus the rounds' K + W (round i's in the high lane), `fg`
/// and `de` the state words those lane pairs name; returns the two rounds' T1 values (round i's in the high lane).
BYTES_CRYPTO_SHA512_INLINE bytes_crypto_u64x2 bytes_sha512h(bytes_crypto_u64x2 sum, bytes_crypto_u64x2 fg, bytes_crypto_u64x2 de) {
    return (bytes_crypto_u64x2)vsha512hq_u64((uint64x2_t)sum, (uint64x2_t)fg, (uint64x2_t)de);
}

/// `sha512h2`: the second half of two rounds, from `sha512h`'s T1 values: the new AB.
BYTES_CRYPTO_SHA512_INLINE bytes_crypto_u64x2 bytes_sha512h2(bytes_crypto_u64x2 t1, bytes_crypto_u64x2 cd, bytes_crypto_u64x2 ab) {
    return (bytes_crypto_u64x2)vsha512h2q_u64((uint64x2_t)t1, (uint64x2_t)cd, (uint64x2_t)ab);
}

/// `sha512su0`: the first half of the message schedule update, two words: W[j] + σ0(W[j + 1]).
BYTES_CRYPTO_SHA512_INLINE bytes_crypto_u64x2 bytes_sha512su0(bytes_crypto_u64x2 w0, bytes_crypto_u64x2 w1) {
    return (bytes_crypto_u64x2)vsha512su0q_u64((uint64x2_t)w0, (uint64x2_t)w1);
}

/// `sha512su1`: the second half: adds σ1(W[j + 14]) and W[j + 9] (`w14` and `w9` are the pairs starting there).
BYTES_CRYPTO_SHA512_INLINE bytes_crypto_u64x2 bytes_sha512su1(bytes_crypto_u64x2 partial, bytes_crypto_u64x2 w14, bytes_crypto_u64x2 w9) {
    return (bytes_crypto_u64x2)vsha512su1q_u64((uint64x2_t)partial, (uint64x2_t)w14, (uint64x2_t)w9);
}

// MARK: Byte order and carry-less multiplication

/// `rev64`: each 64-bit word's bytes reversed, as two words (big-endian words to native).
BYTES_CRYPTO_INLINE bytes_crypto_u64x2 bytes_rev64_words(bytes_crypto_u8x16 bytes) {
    return (bytes_crypto_u64x2)vreinterpretq_u64_u8(vrev64q_u8((uint8x16_t)bytes));
}

/// `rev32`: each 32-bit word's bytes reversed (big-endian words to native and back).
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_rev32(bytes_crypto_u8x16 bytes) {
    return (bytes_crypto_u32x4)vrev32q_u8((uint8x16_t)bytes);
}

/// `rev32` the other way: four native words to bytes, each word's bytes reversed (native words to big-endian).
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_rev32_words(bytes_crypto_u32x4 words) {
    return (bytes_crypto_u8x16)vrev32q_u8(vreinterpretq_u8_u32((uint32x4_t)words));
}

/// All sixteen bytes reversed (`rev64` then `ext`): a GCM block as one big-endian 128-bit integer, in two
/// native 64-bit lanes (low, high).
BYTES_CRYPTO_INLINE bytes_crypto_u64x2 bytes_reverse16(bytes_crypto_u8x16 bytes) {
    uint8x16_t swapped = vrev64q_u8((uint8x16_t)bytes);
    return (bytes_crypto_u64x2)vreinterpretq_u64_u8(vextq_u8(swapped, swapped, 8));
}

/// The inverse of `bytes_reverse16`: two native lanes back to sixteen bytes in GCM's order.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_unreverse16(bytes_crypto_u64x2 words) {
    uint8x16_t bytes = vreinterpretq_u8_u64((uint64x2_t)words);
    uint8x16_t swapped = vrev64q_u8(bytes);
    return (bytes_crypto_u8x16)vextq_u8(swapped, swapped, 8);
}

/// `rev64`: each 64-bit word's bytes reversed.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_rev64(bytes_crypto_u8x16 bytes) {
    return (bytes_crypto_u8x16)vrev64q_u8((uint8x16_t)bytes);
}

/// `pmull`: the low 64-bit lanes of `a` and `b` multiplied carry-less, a 128-bit product.
BYTES_CRYPTO_INLINE bytes_crypto_u64x2 bytes_pmull_low(bytes_crypto_u64x2 a, bytes_crypto_u64x2 b) {
    return (bytes_crypto_u64x2)vreinterpretq_u64_p128(vmull_p64(vgetq_lane_p64(vreinterpretq_p64_u64((uint64x2_t)a), 0),
                                                                 vgetq_lane_p64(vreinterpretq_p64_u64((uint64x2_t)b), 0)));
}

/// `pmull2`: the high 64-bit lanes of `a` and `b` multiplied carry-less, a 128-bit product.
BYTES_CRYPTO_INLINE bytes_crypto_u64x2 bytes_pmull_high(bytes_crypto_u64x2 a, bytes_crypto_u64x2 b) {
    return (bytes_crypto_u64x2)vreinterpretq_u64_p128(vmull_high_p64(vreinterpretq_p64_u64((uint64x2_t)a),
                                                                      vreinterpretq_p64_u64((uint64x2_t)b)));
}

/// `eor3`: three-way XOR (SHA-3 extension), or two `eor`s without it.
BYTES_CRYPTO_INLINE bytes_crypto_u64x2 bytes_xor3(bytes_crypto_u64x2 a, bytes_crypto_u64x2 b, bytes_crypto_u64x2 c) {
#if defined(__ARM_FEATURE_SHA3)
    return (bytes_crypto_u64x2)veor3q_u64((uint64x2_t)a, (uint64x2_t)b, (uint64x2_t)c);
#else
    return (bytes_crypto_u64x2)veorq_u64(veorq_u64((uint64x2_t)a, (uint64x2_t)b), (uint64x2_t)c);
#endif
}

// MARK: Data-independent timing

// PSTATE.DIT (ARMv8.4's FEAT_DIT): while set, the instructions Arm's DIT list names (and, per Apple, others on its
// cores) take their worst-case time whatever their operands; branches and memory addresses are the code's own
// business.
//
// On Apple platforms BytesCrypto sets it the way Apple's "Writing ARM64 code for Apple platforms" says to:
// `timingsafe_enable_if_supported()` and `timingsafe_restore_if_supported(_:)` (macOS 15.2, iOS 18.2; Bytes targets
// 27), which set DIT only where the CPU has it, follow the write with a speculation barrier, and restore per thread.
// Swift's `Darwin` module doesn't export them, hence the wrappers. (An enable and restore cost about 38 ns on an M1
// Max, against 20 for the bare `msr` pair below: Writeups/Crypto-Performance-Round2-2026-11-29.md.)
//
// The bare register access below stays for reading the state (tests, CryptoTiming's `--dit`). Written by the register's
// generic name, S3_3_C4_C2_5, so it assembles for any target; setting it traps on a CPU without FEAT_DIT, so callers
// check `hw.optional.arm.FEAT_DIT` first.

#if defined(__APPLE__)
#include <timingsafe.h>

/// Sets every timing-safety feature the CPU has (DIT), with Apple's barrier; returns the token for
/// `bytes_timingsafe_restore`.
__attribute__((warn_unused_result)) BYTES_CRYPTO_INLINE uint64_t bytes_timingsafe_enable(void) {
    return timingsafe_enable_if_supported();
}

/// Puts the features back as `bytes_timingsafe_enable` found them.
BYTES_CRYPTO_INLINE void bytes_timingsafe_restore(uint64_t token) {
    timingsafe_restore_if_supported(token);
}
#endif

/// Sets PSTATE.DIT and returns the register as it was, for `bytes_dit_restore`.
BYTES_CRYPTO_INLINE uint64_t bytes_dit_set(void) {
    uint64_t previous;
    __asm__ volatile("mrs %0, S3_3_C4_C2_5" : "=r"(previous));
    __asm__ volatile("msr S3_3_C4_C2_5, %0" : : "r"((uint64_t)1 << 24) : "memory");
    return previous;
}

/// Puts PSTATE.DIT back as `bytes_dit_set` found it.
BYTES_CRYPTO_INLINE void bytes_dit_restore(uint64_t previous) {
    __asm__ volatile("msr S3_3_C4_C2_5, %0" : : "r"(previous) : "memory");
}

/// PSTATE.DIT now: 1 when set.
BYTES_CRYPTO_INLINE uint64_t bytes_dit_current(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, S3_3_C4_C2_5" : "=r"(value));
    return (value >> 24) & 1;
}

// MARK: P-256's field

// The Montgomery product of P-256's field (`P256Field.*` in Swift, the same algorithm: the 512-bit product by rows,
// four reduction rounds for −p⁻¹ = 1, one conditional subtraction), with clang's carry builtins: Swift's UInt128
// carries compiled to longer chains and saved the flags between interleaved ones.

/// Four 64-bit limbs, least significant first.
typedef struct {
    uint64_t w0, w1, w2, w3;
} bytes_p256_limbs;

// The carry through an `unsigned long long` local: casting a `uint64_t *` (an `unsigned long` on LP64 Linux) would pun
// types.
BYTES_CRYPTO_INLINE uint64_t bytes_p256_adc(uint64_t a, uint64_t b, uint64_t *carry) {
    unsigned long long carryOut;
    unsigned long long out = __builtin_addcll(a, b, *carry, &carryOut);
    *carry = carryOut;
    return out;
}

BYTES_CRYPTO_INLINE uint64_t bytes_p256_sbb(uint64_t a, uint64_t b, uint64_t *borrow) {
    unsigned long long borrowOut;
    unsigned long long out = __builtin_subcll(a, b, *borrow, &borrowOut);
    *borrow = borrowOut;
    return out;
}

// Loops here have constant bounds only, and the product is one function: inside Swift's compilation of the header,
// LLVM left a row helper's loops over computed bounds rolled with the limbs in stack arrays (twice the instructions),
// and the reduction as a function of its own, taking the limbs by pointer, cost 8% more cycles.

/// a·b·2⁻²⁵⁶ mod p, for a and b below p: the 512-bit product by rows (each row's lows and highs summed in one chain,
/// added at its offset in another), then the Montgomery reduction, four rounds clearing a limb each (−p⁻¹ = 1: the
/// multiplier is the limb itself), and one conditional subtraction; constant time.
BYTES_CRYPTO_INLINE bytes_p256_limbs bytes_p256_multiply(bytes_p256_limbs a, bytes_p256_limbs b) {
    const uint64_t p0 = 0xFFFFFFFFFFFFFFFFull, p1 = 0x00000000FFFFFFFFull, p3 = 0xFFFFFFFF00000001ull;
    const uint64_t x[4] = {a.w0, a.w1, a.w2, a.w3}, y[4] = {b.w0, b.w1, b.w2, b.w3};
    uint64_t z[9] = {0};
    for (int i = 0; i < 4; i++) {
        uint64_t lo[4], hi[4];
        for (int j = 0; j < 4; j++) {
            unsigned __int128 product = (unsigned __int128)x[j] * y[i];
            lo[j] = (uint64_t)product;
            hi[j] = (uint64_t)(product >> 64);
        }
        uint64_t rc = 0;
        uint64_t r1 = bytes_p256_adc(lo[1], hi[0], &rc), r2 = bytes_p256_adc(lo[2], hi[1], &rc);
        uint64_t r3 = bytes_p256_adc(lo[3], hi[2], &rc), r4 = hi[3] + rc;
        uint64_t c = 0;
        z[i] = bytes_p256_adc(z[i], lo[0], &c);
        z[i + 1] = bytes_p256_adc(z[i + 1], r1, &c);
        z[i + 2] = bytes_p256_adc(z[i + 2], r2, &c);
        z[i + 3] = bytes_p256_adc(z[i + 3], r3, &c);
        z[i + 4] = bytes_p256_adc(z[i + 4], r4, &c);
    }
    for (int i = 0; i < 4; i++) {
        // z + m·p clears limb i (z[i] + m·(2⁶⁴ − 1) = m·2⁶⁴): the next limbs gain m·2³² and m·p₃.
        uint64_t m = z[i];
        unsigned __int128 product = (unsigned __int128)m * p3;
        uint64_t c = 0;
        z[i + 1] = bytes_p256_adc(z[i + 1], m << 32, &c);
        z[i + 2] = bytes_p256_adc(z[i + 2], m >> 32, &c);
        z[i + 3] = bytes_p256_adc(z[i + 3], (uint64_t)product, &c);
        z[i + 4] = bytes_p256_adc(z[i + 4], (uint64_t)(product >> 64), &c);
        for (int k = i + 5; k < 9; k++) {
            z[k] = bytes_p256_adc(z[k], 0, &c);
        }
    }
    // z[4…7] with z[8] is below 2p: subtract p unless that goes negative.
    uint64_t borrow = 0;
    uint64_t d0 = bytes_p256_sbb(z[4], p0, &borrow), d1 = bytes_p256_sbb(z[5], p1, &borrow);
    uint64_t d2 = bytes_p256_sbb(z[6], 0, &borrow), d3 = bytes_p256_sbb(z[7], p3, &borrow);
    bytes_p256_sbb(z[8], 0, &borrow);
    uint64_t keep = 0 - borrow;
    bytes_p256_limbs r = {(z[4] & keep) | (d0 & ~keep), (z[5] & keep) | (d1 & ~keep), (z[6] & keep) | (d2 & ~keep),
                          (z[7] & keep) | (d3 & ~keep)};
    return r;
}

// (Each row's reduction round right after it, coarsely integrated operand scanning with five words of running sum,
// measured slower: 721 K instructions an ECDH and 215 K cycles, against 537 K and 164 K.)
// (A dedicated square, the six cross products once and doubled, measured slower: 520 K instructions an ECDH against
// 537 K, but 170 K cycles against 164 K. The doubling's shifts are one serial chain.)

#endif

#endif
