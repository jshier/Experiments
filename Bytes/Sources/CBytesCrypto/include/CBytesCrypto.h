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

/// `aese`: AddRoundKey with `key`, then SubBytes and ShiftRows. These are three of the four steps of an AES encryption
/// round on one 16-byte block, in one instruction; `aesmc` does the fourth, MixColumns. Encryption runs `aese` then
/// `aesmc` for each middle round, and the last round has `aese` alone followed by an XOR with the final key.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_aese(bytes_crypto_u8x16 state, bytes_crypto_u8x16 key) {
    return (bytes_crypto_u8x16)vaeseq_u8((uint8x16_t)state, (uint8x16_t)key);
}

/// `aesmc`: MixColumns, the step that mixes each four-byte column of the block. Placed right after the `aese` it
/// continues, on the same register, the two run as one fused operation on Apple's cores.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_aesmc(bytes_crypto_u8x16 state) {
    return (bytes_crypto_u8x16)vaesmcq_u8((uint8x16_t)state);
}

/// `aesd`: AddRoundKey with `key`, then InvShiftRows and InvSubBytes: the decryption counterpart of `aese`, three of a
/// decryption round's four steps on one block. `aesimc` does the remaining one.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_aesd(bytes_crypto_u8x16 state, bytes_crypto_u8x16 key) {
    return (bytes_crypto_u8x16)vaesdq_u8((uint8x16_t)state, (uint8x16_t)key);
}

/// `aesimc`: InvMixColumns (also the equivalent inverse cipher's middle round keys). Decryption runs `aesd` then
/// `aesimc` for each middle round; applying it to the encryption round keys, once at key setup, gives the keys the
/// decryption order of operations needs.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_aesimc(bytes_crypto_u8x16 state) {
    return (bytes_crypto_u8x16)vaesimcq_u8((uint8x16_t)state);
}

// MARK: SHA-1

/// `sha1c`: four rounds with the "choose" function (each bit of the result comes from one of two state words,
/// picked by a third). SHA-1's first twenty rounds use it. `abcd` is the state's first four words, `e` the fifth, and
/// `wk` four message words already added to the round constant; the result is the new `abcd`.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1c(bytes_crypto_u32x4 abcd, uint32_t e, bytes_crypto_u32x4 wk) {
    return (bytes_crypto_u32x4)vsha1cq_u32((uint32x4_t)abcd, e, (uint32x4_t)wk);
}

/// `sha1p`: four rounds with the parity function (the XOR of three state words), used for SHA-1's rounds 20 to 39 and
/// 60 to 79. Arguments and result as `sha1c`.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1p(bytes_crypto_u32x4 abcd, uint32_t e, bytes_crypto_u32x4 wk) {
    return (bytes_crypto_u32x4)vsha1pq_u32((uint32x4_t)abcd, e, (uint32x4_t)wk);
}

/// `sha1m`: four rounds with the majority function (each bit is the value most of three state words have), used for
/// SHA-1's rounds 40 to 59. Arguments and result as `sha1c`.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1m(bytes_crypto_u32x4 abcd, uint32_t e, bytes_crypto_u32x4 wk) {
    return (bytes_crypto_u32x4)vsha1mq_u32((uint32x4_t)abcd, e, (uint32x4_t)wk);
}

/// `sha1h`: `e` rotated left by 30. It computes the next group's fifth state word (the old A rotated), which the
/// round instructions do not.
BYTES_CRYPTO_INLINE uint32_t bytes_sha1h(uint32_t e) { return vsha1h_u32(e); }

/// `sha1su0`: the first half of the message schedule update (the schedule expands the block's 16 message words into
/// the 80 the rounds use, four words per update).
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1su0(bytes_crypto_u32x4 w0, bytes_crypto_u32x4 w1, bytes_crypto_u32x4 w2) {
    return (bytes_crypto_u32x4)vsha1su0q_u32((uint32x4_t)w0, (uint32x4_t)w1, (uint32x4_t)w2);
}

/// `sha1su1`: the second half of the message schedule update: finishes the four new words `sha1su0` began, including
/// the rotate by one SHA-1 applies to each.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1su1(bytes_crypto_u32x4 tw, bytes_crypto_u32x4 w3) {
    return (bytes_crypto_u32x4)vsha1su1q_u32((uint32x4_t)tw, (uint32x4_t)w3);
}

// SHA-1's round instructions with E as a vector (in lane 0) and ABCD written in place, as `bytes_sha256h_into` is: E stays
// in the vector register `sha1h` writes it to and is added to the chaining value there (as `uint32_t`, LLVM moved it through
// a general register and back, on the chain into the next block's first round); and the round runs on ABCD's own register,
// not on a copy made just before.

/// `sha1h` on lane 0 of `abcd`: A rotated left by 30, in lane 0 of a vector whose other lanes are zero.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1h_lane(bytes_crypto_u32x4 abcd) {
    bytes_crypto_u32x4 e;
    __asm__("sha1h %s0, %s1" : "=w"(e) : "w"(abcd));
    return e;
}

/// `sha1c` written over `abcd`'s register, E in lane 0 of `e`.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1c_into(bytes_crypto_u32x4 abcd, bytes_crypto_u32x4 e, bytes_crypto_u32x4 wk) {
    __asm__("sha1c %q0, %s1, %2.4s" : "+w"(abcd) : "w"(e), "w"(wk));
    return abcd;
}

/// `sha1p` written over `abcd`'s register, E in lane 0 of `e`.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1p_into(bytes_crypto_u32x4 abcd, bytes_crypto_u32x4 e, bytes_crypto_u32x4 wk) {
    __asm__("sha1p %q0, %s1, %2.4s" : "+w"(abcd) : "w"(e), "w"(wk));
    return abcd;
}

/// `sha1m` written over `abcd`'s register, E in lane 0 of `e`.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha1m_into(bytes_crypto_u32x4 abcd, bytes_crypto_u32x4 e, bytes_crypto_u32x4 wk) {
    __asm__("sha1m %q0, %s1, %2.4s" : "+w"(abcd) : "w"(e), "w"(wk));
    return abcd;
}

// MARK: SHA-256

/// `sha256h`: four rounds, updating ABCD. `abcd` and `efgh` are SHA-256's eight state words and `wk` four message
/// words already added to their round constants; the result is the new ABCD. Pair it with `sha256h2`, which gives the
/// new EFGH from the same inputs (and the old ABCD), since each instruction produces only one half.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha256h(bytes_crypto_u32x4 abcd, bytes_crypto_u32x4 efgh, bytes_crypto_u32x4 wk) {
    return (bytes_crypto_u32x4)vsha256hq_u32((uint32x4_t)abcd, (uint32x4_t)efgh, (uint32x4_t)wk);
}

/// `sha256h2`: four rounds, updating EFGH: pass the old ABCD (not the one `sha256h` returned) with the same `wk`.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha256h2(bytes_crypto_u32x4 efgh, bytes_crypto_u32x4 abcd, bytes_crypto_u32x4 wk) {
    return (bytes_crypto_u32x4)vsha256h2q_u32((uint32x4_t)efgh, (uint32x4_t)abcd, (uint32x4_t)wk);
}

/// `sha256h` written over `abcd`'s register, as `bytes_sha256h2_into` is over `efgh`'s: four rounds' new ABCD. Each
/// instruction reads its other state half one cycle later than its own (5 cycles against 4, M1 Max), so a block's floor is
/// 16 quads of 5 cycles, met only when neither result is copied after it is made. With the intrinsics LLVM runs
/// `sha256h` on a fresh copy of ABCD and moves the result back, on that chain (93 cycles a block against 83); with both
/// instructions in place, the one copy a quad needs (the old ABCD, for `sha256h2`) is made before them, off the chain.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha256h_into(bytes_crypto_u32x4 abcd, bytes_crypto_u32x4 efgh, bytes_crypto_u32x4 wk) {
    __asm__("sha256h %q0, %q1, %2.4s" : "+w"(abcd) : "w"(efgh), "w"(wk));
    return abcd;
}

/// `sha256h2` written over `efgh`'s register: pass the old ABCD (not the one `sha256h` returned) with the same `wk`.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha256h2_into(bytes_crypto_u32x4 efgh, bytes_crypto_u32x4 abcd, bytes_crypto_u32x4 wk) {
    __asm__("sha256h2 %q0, %q1, %2.4s" : "+w"(efgh) : "w"(abcd), "w"(wk));
    return efgh;
}

/// `sha256su0`: the first half of the message schedule update (the schedule expands the block's 16 message words into
/// the 64 the rounds use, four words per update): adds the lowercase sigma-0 mix of the next words.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_sha256su0(bytes_crypto_u32x4 w0, bytes_crypto_u32x4 w1) {
    return (bytes_crypto_u32x4)vsha256su0q_u32((uint32x4_t)w0, (uint32x4_t)w1);
}

/// `sha256su1`: the second half of the message schedule update: adds the sigma-1 mix and the remaining words, giving
/// the next four schedule words.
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

/// `rev64`: each 64-bit word's bytes reversed, as two words (big-endian words to native). SHA-512 reads its message
/// as big-endian 64-bit words, and the processor is little-endian.
BYTES_CRYPTO_INLINE bytes_crypto_u64x2 bytes_rev64_words(bytes_crypto_u8x16 bytes) {
    return (bytes_crypto_u64x2)vreinterpretq_u64_u8(vrev64q_u8((uint8x16_t)bytes));
}

/// `rev32`: each 32-bit word's bytes reversed (big-endian words to native and back). SHA-1 and SHA-256 read their
/// message as big-endian 32-bit words, and AES-GCM and TLS count in big-endian words.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_rev32(bytes_crypto_u8x16 bytes) {
    return (bytes_crypto_u32x4)vrev32q_u8((uint8x16_t)bytes);
}

/// `rev32` the other way: four native words to bytes, each word's bytes reversed (native words to big-endian).
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_rev32_words(bytes_crypto_u32x4 words) {
    return (bytes_crypto_u8x16)vrev32q_u8(vreinterpretq_u8_u32((uint32x4_t)words));
}

/// `ext` by 8: bytes 8…15 of `a`, then 0…7 of `b` (with `a` as `b`, the halves swapped). Swift's lane swap of a
/// `SIMD2<UInt64>` compiled to lane moves through general registers in GCM's loops.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_ext8(bytes_crypto_u8x16 a, bytes_crypto_u8x16 b) {
    return (bytes_crypto_u8x16)vextq_u8((uint8x16_t)a, (uint8x16_t)b, 8);
}

/// `ext` by 12: the last 4 bytes of a, then the first 12 of b.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_ext12(bytes_crypto_u8x16 a, bytes_crypto_u8x16 b) {
    return (bytes_crypto_u8x16)vextq_u8((uint8x16_t)a, (uint8x16_t)b, 12);
}

/// `trn1`: words 0 of `a` and `b`, then words 2 of both (Swift's lanes, picked one by one, compiled to a lane insert each).
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_trn1_words(bytes_crypto_u32x4 a, bytes_crypto_u32x4 b) {
    return (bytes_crypto_u32x4)vtrn1q_u32((uint32x4_t)a, (uint32x4_t)b);
}

/// `zip1`: the low halves of `a` and `b`.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_low_halves(bytes_crypto_u32x4 a, bytes_crypto_u32x4 b) {
    return (bytes_crypto_u32x4)vzip1q_u64((uint64x2_t)a, (uint64x2_t)b);
}

/// `zip2`: the high halves of `a` and `b`.
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_high_halves(bytes_crypto_u32x4 a, bytes_crypto_u32x4 b) {
    return (bytes_crypto_u32x4)vzip2q_u64((uint64x2_t)a, (uint64x2_t)b);
}

/// `rev64`: each 64-bit word's bytes reversed, kept as bytes. With `ext` by 8 it reverses a whole 16-byte block, which
/// is how a GHASH block arrives in GCM's byte order.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_rev64(bytes_crypto_u8x16 bytes) {
    return (bytes_crypto_u8x16)vrev64q_u8((uint8x16_t)bytes);
}

/// `pmull`: the low 64-bit lanes of `a` and `b` multiplied carry-less, a 128-bit product. Carry-less multiplication
/// combines the shifted partial products with XOR instead of addition (multiplying polynomials over GF(2)), which
/// is the multiplication GHASH needs. AES-GCM uses three per block (Karatsuba) and two per reduction.
BYTES_CRYPTO_INLINE bytes_crypto_u64x2 bytes_pmull_low(bytes_crypto_u64x2 a, bytes_crypto_u64x2 b) {
    return (bytes_crypto_u64x2)vreinterpretq_u64_p128(vmull_p64(vgetq_lane_p64(vreinterpretq_p64_u64((uint64x2_t)a), 0),
                                                                 vgetq_lane_p64(vreinterpretq_p64_u64((uint64x2_t)b), 0)));
}

/// `pmull2`: the high 64-bit lanes of `a` and `b` multiplied carry-less, a 128-bit product: `pmull`'s twin for the
/// upper halves, so a 128-bit by 128-bit product takes `pmull`, `pmull2`, and the cross terms.
BYTES_CRYPTO_INLINE bytes_crypto_u64x2 bytes_pmull_high(bytes_crypto_u64x2 a, bytes_crypto_u64x2 b) {
    return (bytes_crypto_u64x2)vreinterpretq_u64_p128(vmull_high_p64(vreinterpretq_p64_u64((uint64x2_t)a),
                                                                      vreinterpretq_p64_u64((uint64x2_t)b)));
}

// `eor3` (the SHA-3 extension, every Apple silicon Mac), decided when the module is compiled as CBytesCRC's is:
// `BYTES_CRYPTO_HAS_EOR3` folds in Swift, which XORs twice without it. A copy of CBytesCRC's `eor3` wrapper, as
// `bytes_pmull_low` is of its `pmull` one: the HardwareCRC and HardwareCrypto traits are independent, so neither module
// can include the other's header. A third user should move these wrappers into a shared C module.
#if defined(__ARM_FEATURE_SHA3)
#define BYTES_CRYPTO_HAS_EOR3 1
#define BYTES_CRYPTO_EOR3_INLINE BYTES_CRYPTO_INLINE
#else
#define BYTES_CRYPTO_HAS_EOR3 0
#define BYTES_CRYPTO_EOR3_INLINE static inline __attribute__((target("sha3")))
#endif

/// `eor3`: a ⊕ b ⊕ c in one instruction. GHASH's batch loops sum their products with it: `pmull` takes its operands
/// as 64-bit scalars in LLVM, which then splits a plain XOR tree feeding one lane into general-register XORs (`fmov`
/// out and back); LLVM doesn't look through `eor3`, so the sums stay vectors.
BYTES_CRYPTO_EOR3_INLINE bytes_crypto_u64x2 bytes_eor3(bytes_crypto_u64x2 a, bytes_crypto_u64x2 b, bytes_crypto_u64x2 c) {
    return (bytes_crypto_u64x2)veor3q_u64((uint64x2_t)a, (uint64x2_t)b, (uint64x2_t)c);
}

// MARK: SHA-3

// The other three of the SHA-3 extension's four instructions (`eor3` is above, and `BYTES_CRYPTO_HAS_EOR3` says whether
// the build has them all). Each works on two independent 64-bit lanes: two Keccak states a register.

/// `rax1`: a ⊕ (b rotated left by 1), each 64-bit lane: a column's change in Keccak's θ, from its neighbours' parities.
BYTES_CRYPTO_EOR3_INLINE bytes_crypto_u64x2 bytes_rax1(bytes_crypto_u64x2 a, bytes_crypto_u64x2 b) {
    return (bytes_crypto_u64x2)vrax1q_u64((uint64x2_t)a, (uint64x2_t)b);
}

/// `bcax`: a ⊕ (b & ~c): Keccak's χ, one lane.
BYTES_CRYPTO_EOR3_INLINE bytes_crypto_u64x2 bytes_bcax(bytes_crypto_u64x2 a, bytes_crypto_u64x2 b, bytes_crypto_u64x2 c) {
    return (bytes_crypto_u64x2)vbcaxq_u64((uint64x2_t)a, (uint64x2_t)b, (uint64x2_t)c);
}

// `xar`: (a ⊕ b) rotated left by `n` (the instruction's own count is to the right: 64 − n), Keccak's θ and ρ on one lane.
// The count is part of the instruction, so each of Keccak's 24 has a function: `bytes_xar_1`, …
#define BYTES_CRYPTO_XAR(n) \
    BYTES_CRYPTO_EOR3_INLINE bytes_crypto_u64x2 bytes_xar_##n(bytes_crypto_u64x2 a, bytes_crypto_u64x2 b) { \
        return (bytes_crypto_u64x2)vxarq_u64((uint64x2_t)a, (uint64x2_t)b, 64 - n); \
    }
BYTES_CRYPTO_XAR(1) BYTES_CRYPTO_XAR(2) BYTES_CRYPTO_XAR(3) BYTES_CRYPTO_XAR(6) BYTES_CRYPTO_XAR(8) BYTES_CRYPTO_XAR(10)
BYTES_CRYPTO_XAR(14) BYTES_CRYPTO_XAR(15) BYTES_CRYPTO_XAR(18) BYTES_CRYPTO_XAR(20) BYTES_CRYPTO_XAR(21) BYTES_CRYPTO_XAR(25)
BYTES_CRYPTO_XAR(27) BYTES_CRYPTO_XAR(28) BYTES_CRYPTO_XAR(36) BYTES_CRYPTO_XAR(39) BYTES_CRYPTO_XAR(41) BYTES_CRYPTO_XAR(43)
BYTES_CRYPTO_XAR(44) BYTES_CRYPTO_XAR(45) BYTES_CRYPTO_XAR(55) BYTES_CRYPTO_XAR(56) BYTES_CRYPTO_XAR(61) BYTES_CRYPTO_XAR(62)
#undef BYTES_CRYPTO_XAR

/// `eor`: `product` ⊕ `sum`, written over `product`'s register. On Apple's cores a `pmull` or `pmull2` and the `eor` right
/// after it are one operation, with a `pmull`'s latency, if the `eor` overwrites the product's register, and two
/// otherwise (`eor3` never fuses). As `^` LLVM is as likely to overwrite the sum's; tied operands are the one way to say
/// which.
BYTES_CRYPTO_INLINE bytes_crypto_u64x2 bytes_eor_into(bytes_crypto_u64x2 product, bytes_crypto_u64x2 sum) {
    __asm__("eor %0.16b, %0.16b, %1.16b" : "+w"(product) : "w"(sum));
    return product;
}

/// `add`: four 32-bit sums, written over `a`'s register. ChaCha20's four-block passes fill all 32 vector registers: with `&+` LLVM
/// gives some sums a new register, and spills and copies others to have one (59 loads, stores, and moves a double round).
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_add_into(bytes_crypto_u32x4 a, bytes_crypto_u32x4 b) {
    __asm__("add %0.4s, %0.4s, %1.4s" : "+w"(a) : "w"(b));
    return a;
}

/// `xar`: `a` ⊕ `b`, each 64-bit lane then rotated left by 16 (right by 48), written over `a`'s register: one instruction, one
/// vector operation. ChaCha20 keeps every 32-bit word twice in a 64-bit lane, and a 64-bit rotation of two equal halves rotates
/// both of them. There is one wrapper for each of ChaCha20's distances because the instruction encodes it. Only with
/// `BYTES_CRYPTO_HAS_EOR3` (the SHA-3 extension has both).
BYTES_CRYPTO_EOR3_INLINE bytes_crypto_u32x4 bytes_xar_left16_into(bytes_crypto_u32x4 a, bytes_crypto_u32x4 b) {
    __asm__("xar %0.2d, %0.2d, %1.2d, #48" : "+w"(a) : "w"(b));
    return a;
}

/// `xar`, rotating left by 12.
BYTES_CRYPTO_EOR3_INLINE bytes_crypto_u32x4 bytes_xar_left12_into(bytes_crypto_u32x4 a, bytes_crypto_u32x4 b) {
    __asm__("xar %0.2d, %0.2d, %1.2d, #52" : "+w"(a) : "w"(b));
    return a;
}

/// `xar`, rotating left by 8.
BYTES_CRYPTO_EOR3_INLINE bytes_crypto_u32x4 bytes_xar_left8_into(bytes_crypto_u32x4 a, bytes_crypto_u32x4 b) {
    __asm__("xar %0.2d, %0.2d, %1.2d, #56" : "+w"(a) : "w"(b));
    return a;
}

/// `xar`, rotating left by 7.
BYTES_CRYPTO_EOR3_INLINE bytes_crypto_u32x4 bytes_xar_left7_into(bytes_crypto_u32x4 a, bytes_crypto_u32x4 b) {
    __asm__("xar %0.2d, %0.2d, %1.2d, #57" : "+w"(a) : "w"(b));
    return a;
}

// No instructions, only what LLVM may assume: each value goes in and comes out of an empty piece of assembly, so what
// computes them stays before it and what uses them after it. LLVM's scheduler otherwise undoes the interleaving of
// AES rounds and GHASH that AES-GCM's batch loops are written for (`AESGCM.stitchGroups`).

/// `a`, in a vector register: not a lane at a time through general registers, or loaded in halves.
BYTES_CRYPTO_INLINE bytes_crypto_u64x2 bytes_in_register(bytes_crypto_u64x2 a) {
    __asm__("" : "+w"(a));
    return a;
}

/// `a`, in a vector register of its own: a copy where `a` is used again, which LLVM must make before the value it copies is
/// overwritten (SHA-256's old ABCD for `sha256h2`, so that `sha256h` runs in place: `bytes_sha256h_into`).
BYTES_CRYPTO_INLINE bytes_crypto_u32x4 bytes_in_register_words(bytes_crypto_u32x4 a) {
    __asm__("" : "+w"(a));
    return a;
}

/// `index`, as a number LLVM knows nothing about. Passed through this in each turn of a loop, a table's index keeps the loads
/// that use it where they are: LLVM otherwise loads a constant table's vectors before the loop, and spills them when they're more
/// than the registers (SHA-512's 40).
BYTES_CRYPTO_INLINE long bytes_opaque_index(long index) {
    __asm__("" : "+r"(index));
    return index;
}

/// Whatever computes any of the eight comes before whatever uses any of them afterwards.
BYTES_CRYPTO_INLINE void bytes_in_order8(
    bytes_crypto_u8x16 *a, bytes_crypto_u8x16 *b, bytes_crypto_u8x16 *c, bytes_crypto_u8x16 *d,
    bytes_crypto_u8x16 *e, bytes_crypto_u8x16 *f, bytes_crypto_u8x16 *g, bytes_crypto_u8x16 *h
) {
    __asm__("" : "+w"(*a), "+w"(*b), "+w"(*c), "+w"(*d), "+w"(*e), "+w"(*f), "+w"(*g), "+w"(*h));
}

/// `bytes_in_order8` for nine.
BYTES_CRYPTO_INLINE void bytes_in_order9(
    bytes_crypto_u8x16 *a, bytes_crypto_u8x16 *b, bytes_crypto_u8x16 *c, bytes_crypto_u8x16 *d, bytes_crypto_u8x16 *e,
    bytes_crypto_u8x16 *f, bytes_crypto_u8x16 *g, bytes_crypto_u8x16 *h, bytes_crypto_u8x16 *i
) {
    __asm__("" : "+w"(*a), "+w"(*b), "+w"(*c), "+w"(*d), "+w"(*e), "+w"(*f), "+w"(*g), "+w"(*h), "+w"(*i));
}

/// `bytes_in_order8` for eight vectors of 32-bit words.
BYTES_CRYPTO_INLINE void bytes_in_order8_words(
    bytes_crypto_u32x4 *a, bytes_crypto_u32x4 *b, bytes_crypto_u32x4 *c, bytes_crypto_u32x4 *d,
    bytes_crypto_u32x4 *e, bytes_crypto_u32x4 *f, bytes_crypto_u32x4 *g, bytes_crypto_u32x4 *h
) {
    __asm__("" : "+w"(*a), "+w"(*b), "+w"(*c), "+w"(*d), "+w"(*e), "+w"(*f), "+w"(*g), "+w"(*h));
}

/// `bytes_in_order8` for eight AES states and GHASH's four sums.
BYTES_CRYPTO_INLINE void bytes_in_order12(
    bytes_crypto_u8x16 *a, bytes_crypto_u8x16 *b, bytes_crypto_u8x16 *c, bytes_crypto_u8x16 *d,
    bytes_crypto_u8x16 *e, bytes_crypto_u8x16 *f, bytes_crypto_u8x16 *g, bytes_crypto_u8x16 *h,
    bytes_crypto_u64x2 *i, bytes_crypto_u64x2 *j, bytes_crypto_u64x2 *k, bytes_crypto_u64x2 *l
) {
    __asm__("" : "+w"(*a), "+w"(*b), "+w"(*c), "+w"(*d), "+w"(*e), "+w"(*f), "+w"(*g), "+w"(*h),
                 "+w"(*i), "+w"(*j), "+w"(*k), "+w"(*l));
}

// MARK: ML-KEM

// Arithmetic on eight 16-bit lanes that Swift's SIMD types don't name, and rearrangements of lanes that Swift compiles
// to moves through general registers. (`mul` and `mls` are `&*` and `&-` in Swift.)

/// Eight signed 16-bit words, imported into Swift as `SIMD8<Int16>`.
typedef int16_t bytes_crypto_s16x8 __attribute__((ext_vector_type(8)));
/// Four signed 32-bit words, imported into Swift as `SIMD4<Int32>`.
typedef int32_t bytes_crypto_s32x4 __attribute__((ext_vector_type(4)));

/// `sqrdmulh`: round(2ab / 2¹⁶), each lane.
BYTES_CRYPTO_INLINE bytes_crypto_s16x8 bytes_sqrdmulh(bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s16x8)vqrdmulhq_s16((int16x8_t)a, (int16x8_t)b);
}

/// `sqdmulh`: 2ab / 2¹⁶ rounded down, each lane.
BYTES_CRYPTO_INLINE bytes_crypto_s16x8 bytes_sqdmulh(bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s16x8)vqdmulhq_s16((int16x8_t)a, (int16x8_t)b);
}

/// `smull`: the four low lanes' products, 32 bits each.
BYTES_CRYPTO_INLINE bytes_crypto_s32x4 bytes_smull_low(bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s32x4)vmull_s16(vget_low_s16((int16x8_t)a), vget_low_s16((int16x8_t)b));
}

/// `smull2`: the four high lanes' products.
BYTES_CRYPTO_INLINE bytes_crypto_s32x4 bytes_smull_high(bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s32x4)vmull_high_s16((int16x8_t)a, (int16x8_t)b);
}

/// `smlal`: the four low lanes' products added to `sum`.
BYTES_CRYPTO_INLINE bytes_crypto_s32x4 bytes_smlal_low(bytes_crypto_s32x4 sum, bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s32x4)vmlal_s16((int32x4_t)sum, vget_low_s16((int16x8_t)a), vget_low_s16((int16x8_t)b));
}

/// `smlal2`: the four high lanes' products added to `sum`.
BYTES_CRYPTO_INLINE bytes_crypto_s32x4 bytes_smlal_high(bytes_crypto_s32x4 sum, bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s32x4)vmlal_high_s16((int32x4_t)sum, (int16x8_t)a, (int16x8_t)b);
}

/// `uzp1` and `uzp2`: the even lanes of `a`, then of `b`; the odd ones.
BYTES_CRYPTO_INLINE bytes_crypto_s16x8 bytes_uzp1_16(bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s16x8)vuzp1q_s16((int16x8_t)a, (int16x8_t)b);
}
BYTES_CRYPTO_INLINE bytes_crypto_s16x8 bytes_uzp2_16(bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s16x8)vuzp2q_s16((int16x8_t)a, (int16x8_t)b);
}

/// `zip1` and `zip2`: `a`'s and `b`'s lanes alternately, from their low halves; from their high ones.
BYTES_CRYPTO_INLINE bytes_crypto_s16x8 bytes_zip1_16(bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s16x8)vzip1q_s16((int16x8_t)a, (int16x8_t)b);
}
BYTES_CRYPTO_INLINE bytes_crypto_s16x8 bytes_zip2_16(bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s16x8)vzip2q_s16((int16x8_t)a, (int16x8_t)b);
}

/// The same of bytes.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_zip1_8(bytes_crypto_u8x16 a, bytes_crypto_u8x16 b) {
    return (bytes_crypto_u8x16)vzip1q_u8((uint8x16_t)a, (uint8x16_t)b);
}
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_zip2_8(bytes_crypto_u8x16 a, bytes_crypto_u8x16 b) {
    return (bytes_crypto_u8x16)vzip2q_u8((uint8x16_t)a, (uint8x16_t)b);
}

/// `trn1` and `trn2` on pairs of lanes (32 bits) and on fours (64): the steps that transpose a 4 × 4 matrix of pairs.
BYTES_CRYPTO_INLINE bytes_crypto_s16x8 bytes_trn1_32(bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s16x8)vtrn1q_s32((int32x4_t)a, (int32x4_t)b);
}
BYTES_CRYPTO_INLINE bytes_crypto_s16x8 bytes_trn2_32(bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s16x8)vtrn2q_s32((int32x4_t)a, (int32x4_t)b);
}
BYTES_CRYPTO_INLINE bytes_crypto_s16x8 bytes_trn1_64(bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s16x8)vtrn1q_s64((int64x2_t)a, (int64x2_t)b);
}
BYTES_CRYPTO_INLINE bytes_crypto_s16x8 bytes_trn2_64(bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s16x8)vtrn2q_s64((int64x2_t)a, (int64x2_t)b);
}

/// `cmgt`: all ones in the lanes where `a` is the greater, else 0.
BYTES_CRYPTO_INLINE bytes_crypto_s16x8 bytes_cmgt_16(bytes_crypto_s16x8 a, bytes_crypto_s16x8 b) {
    return (bytes_crypto_s16x8)vcgtq_s16((int16x8_t)a, (int16x8_t)b);
}

/// `tbl`: byte i is byte `indices[i]` of `table`, or 0 past its 16.
BYTES_CRYPTO_INLINE bytes_crypto_u8x16 bytes_crypto_tbl(bytes_crypto_u8x16 table, bytes_crypto_u8x16 indices) {
    return (bytes_crypto_u8x16)vqtbl1q_u8((uint8x16_t)table, (uint8x16_t)indices);
}

/// `addv`: the sum of the eight lanes.
BYTES_CRYPTO_INLINE uint16_t bytes_addv_16(bytes_crypto_s16x8 a) { return (uint16_t)vaddvq_s16((int16x8_t)a); }

// MARK: Curve25519 and RSA in lanes

// Products of 32-bit lanes into 64-bit ones, which Swift's SIMD types don't name, and rearrangements that LLVM would otherwise take apart into moves of
// single lanes. Each is one instruction. ("Low" and "high" are a vector's halves.)

/// Two signed 64-bit words, imported into Swift as `SIMD2<Int64>`.
typedef int64_t bytes_crypto_s64x2 __attribute__((ext_vector_type(2)));
/// Two signed 32-bit words, imported into Swift as `SIMD2<Int32>`.
typedef int32_t bytes_crypto_s32x2 __attribute__((ext_vector_type(2)));

/// `smull`, `smull2`: the products of the low lanes, and of the high ones.
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_smull_s32(bytes_crypto_s32x4 a, bytes_crypto_s32x4 b) {
    return (bytes_crypto_s64x2)vmull_s32(vget_low_s32((int32x4_t)a), vget_low_s32((int32x4_t)b));
}
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_smull2_s32(bytes_crypto_s32x4 a, bytes_crypto_s32x4 b) {
    return (bytes_crypto_s64x2)vmull_high_s32((int32x4_t)a, (int32x4_t)b);
}

/// `smlal`, `smlal2`: those products added to `sum`.
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_smlal_s32(bytes_crypto_s64x2 sum, bytes_crypto_s32x4 a, bytes_crypto_s32x4 b) {
    return (bytes_crypto_s64x2)vmlal_s32((int64x2_t)sum, vget_low_s32((int32x4_t)a), vget_low_s32((int32x4_t)b));
}
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_smlal2_s32(bytes_crypto_s64x2 sum, bytes_crypto_s32x4 a, bytes_crypto_s32x4 b) {
    return (bytes_crypto_s64x2)vmlal_high_s32((int64x2_t)sum, (int32x4_t)a, (int32x4_t)b);
}

/// `smull`, `smlal` by one lane of `b` (1, 2), and `smull2`, `smlal2` by lane 3.
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_smull_s32_by1(bytes_crypto_s32x4 a, bytes_crypto_s32x4 b) {
    return (bytes_crypto_s64x2)vmull_laneq_s32(vget_low_s32((int32x4_t)a), (int32x4_t)b, 1);
}
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_smlal_s32_by1(bytes_crypto_s64x2 sum, bytes_crypto_s32x4 a, bytes_crypto_s32x4 b) {
    return (bytes_crypto_s64x2)vmlal_laneq_s32((int64x2_t)sum, vget_low_s32((int32x4_t)a), (int32x4_t)b, 1);
}
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_smlal_s32_by2(bytes_crypto_s64x2 sum, bytes_crypto_s32x4 a, bytes_crypto_s32x4 b) {
    return (bytes_crypto_s64x2)vmlal_laneq_s32((int64x2_t)sum, vget_low_s32((int32x4_t)a), (int32x4_t)b, 2);
}
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_smull2_s32_by3(bytes_crypto_s32x4 a, bytes_crypto_s32x4 b) {
    return (bytes_crypto_s64x2)vmull_high_laneq_s32((int32x4_t)a, (int32x4_t)b, 3);
}
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_smlal2_s32_by3(bytes_crypto_s64x2 sum, bytes_crypto_s32x4 a, bytes_crypto_s32x4 b) {
    return (bytes_crypto_s64x2)vmlal_high_laneq_s32((int64x2_t)sum, (int32x4_t)a, (int32x4_t)b, 3);
}

/// `smlal` of two vectors of two lanes.
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_smlal_s32_halves(bytes_crypto_s64x2 sum, bytes_crypto_s32x2 a, bytes_crypto_s32x2 b) {
    return (bytes_crypto_s64x2)vmlal_s32((int64x2_t)sum, (int32x2_t)a, (int32x2_t)b);
}

/// `shrn` by 25: bits 25 to 56 of each lane.
BYTES_CRYPTO_INLINE bytes_crypto_s32x2 bytes_shrn_25(bytes_crypto_s64x2 a) { return (bytes_crypto_s32x2)vshrn_n_s64((int64x2_t)a, 25); }

/// `sshll2` by 26: the high lanes, 2²⁶ times.
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_sshll2_26(bytes_crypto_s32x4 a) { return (bytes_crypto_s64x2)vshll_high_n_s32((int32x4_t)a, 26); }

/// `saddw`: the low lanes of `b` added to `a`.
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_saddw_s32(bytes_crypto_s64x2 a, bytes_crypto_s32x4 b) {
    return (bytes_crypto_s64x2)vaddw_s32((int64x2_t)a, vget_low_s32((int32x4_t)b));
}

/// `sshl`: each lane shifted left by its own count, or right if that's negative.
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_sshl_s64(bytes_crypto_s64x2 a, bytes_crypto_s64x2 counts) {
    return (bytes_crypto_s64x2)vshlq_s64((int64x2_t)a, (int64x2_t)counts);
}

/// `addp`: a[0] + a[1], b[0] + b[1].
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_addp_s64(bytes_crypto_s64x2 a, bytes_crypto_s64x2 b) {
    return (bytes_crypto_s64x2)vpaddq_s64((int64x2_t)a, (int64x2_t)b);
}

/// `mla`: sum + a·b, each lane.
BYTES_CRYPTO_INLINE bytes_crypto_s32x4 bytes_mla_s32(bytes_crypto_s32x4 sum, bytes_crypto_s32x4 a, bytes_crypto_s32x4 b) {
    return (bytes_crypto_s32x4)vmlaq_s32((int32x4_t)sum, (int32x4_t)a, (int32x4_t)b);
}

/// `uzp1` of words: the low 32 bits of a[0], a[1], b[0], b[1].
BYTES_CRYPTO_INLINE bytes_crypto_s32x4 bytes_uzp1_s64_words(bytes_crypto_s64x2 a, bytes_crypto_s64x2 b) {
    return (bytes_crypto_s32x4)vuzp1q_s32((int32x4_t)(int64x2_t)a, (int32x4_t)(int64x2_t)b);
}

/// `trn1`, `trn2`: a[0], b[0], a[2], b[2], and a[1], b[1], a[3], b[3].
BYTES_CRYPTO_INLINE bytes_crypto_s32x4 bytes_trn1_s32(bytes_crypto_s32x4 a, bytes_crypto_s32x4 b) { return (bytes_crypto_s32x4)vtrn1q_s32((int32x4_t)a, (int32x4_t)b); }
BYTES_CRYPTO_INLINE bytes_crypto_s32x4 bytes_trn2_s32(bytes_crypto_s32x4 a, bytes_crypto_s32x4 b) { return (bytes_crypto_s32x4)vtrn2q_s32((int32x4_t)a, (int32x4_t)b); }

/// `rev64`: neighbouring words changed places.
BYTES_CRYPTO_INLINE bytes_crypto_s32x4 bytes_rev64_s32(bytes_crypto_s32x4 a) { return (bytes_crypto_s32x4)vrev64q_s32((int32x4_t)a); }

/// `ext`: a's halves changed places; and a[1], b[0].
BYTES_CRYPTO_INLINE bytes_crypto_s32x4 bytes_ext_halves(bytes_crypto_s32x4 a) { return (bytes_crypto_s32x4)vextq_s32((int32x4_t)a, (int32x4_t)a, 2); }
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_ext_s64(bytes_crypto_s64x2 a, bytes_crypto_s64x2 b) { return (bytes_crypto_s64x2)vextq_s64((int64x2_t)a, (int64x2_t)b, 1); }

/// `cmeq`: all ones in the lanes where a and b are equal, else 0.
BYTES_CRYPTO_INLINE bytes_crypto_s32x4 bytes_cmeq_s32(bytes_crypto_s32x4 a, bytes_crypto_s32x4 b) { return (bytes_crypto_s32x4)vceqq_s32((int32x4_t)a, (int32x4_t)b); }

/// The same 16 bytes (no instruction).
BYTES_CRYPTO_INLINE bytes_crypto_s32x4 bytes_s64_as_words(bytes_crypto_s64x2 a) { return (bytes_crypto_s32x4)a; }
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_words_as_s64(bytes_crypto_s32x4 a) { return (bytes_crypto_s64x2)a; }

/// `bytes_in_register` for signed words, and double words: nothing is known about the value's parts afterwards.
BYTES_CRYPTO_INLINE bytes_crypto_s32x4 bytes_in_register_s32(bytes_crypto_s32x4 a) {
    __asm__("" : "+w"(a));
    return a;
}
BYTES_CRYPTO_INLINE bytes_crypto_s64x2 bytes_in_register_s64(bytes_crypto_s64x2 a) {
    __asm__("" : "+w"(a));
    return a;
}

/// `bytes_in_order8` for vectors and words together, so that LLVM's scheduler leaves work in both kinds of registers interleaved as it's written.
BYTES_CRYPTO_INLINE void bytes_in_order_4_and_4(
    bytes_crypto_s32x4 *a, bytes_crypto_s32x4 *b, bytes_crypto_s32x4 *c, bytes_crypto_s32x4 *d, uint64_t *w, uint64_t *x, uint64_t *y, uint64_t *z
) {
    __asm__("" : "+w"(*a), "+w"(*b), "+w"(*c), "+w"(*d), "+r"(*w), "+r"(*x), "+r"(*y), "+r"(*z));
}
BYTES_CRYPTO_INLINE void bytes_in_order_8_and_8(
    bytes_crypto_s32x4 *a, bytes_crypto_s32x4 *b, bytes_crypto_s32x4 *c, bytes_crypto_s32x4 *d,
    bytes_crypto_s32x4 *e, bytes_crypto_s32x4 *f, bytes_crypto_s32x4 *g, bytes_crypto_s32x4 *h,
    uint64_t *i, uint64_t *j, uint64_t *k, uint64_t *l, uint64_t *m, uint64_t *n, uint64_t *o, uint64_t *p
) {
    __asm__("" : "+w"(*a), "+w"(*b), "+w"(*c), "+w"(*d), "+w"(*e), "+w"(*f), "+w"(*g), "+w"(*h),
                 "+r"(*i), "+r"(*j), "+r"(*k), "+r"(*l), "+r"(*m), "+r"(*n), "+r"(*o), "+r"(*p));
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
// Max, against 20 for the bare `msr` pair below: CryptoComparison/RESULTS.md, "Round 2 in detail".)
//
// The bare register access below stays for reading the state (tests, CryptoTiming's `--dit`): one `mrs` and one `msr`,
// composed in Swift (`DataIndependentTiming`). Written by the register's generic name, S3_3_C4_C2_5, so it assembles
// for any target; writing it traps on a CPU without FEAT_DIT, so callers check `hw.optional.arm.FEAT_DIT` first.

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

/// `mrs`: the DIT register (PSTATE.DIT in bit 24).
///
/// `mrs` ("move from system register") copies a system register, one the program cannot name as an ordinary
/// operand, into a general register. `S3_3_C4_C2_5` is DIT's encoding written numerically (op0 = 3, op1 = 3,
/// CRn = 4, CRm = 2, op2 = 5, the fields an `mrs` instruction carries), so that assemblers which predate the name
/// `DIT` still accept it. PSTATE.DIT is the bit that says "data-independent timing is on": while it is set, the
/// instructions Arm lists (most integer arithmetic, logic, shifts, and multiplies, and many vector and cryptographic
/// instructions; the Arm Architecture Reference Manual has the list) take the same time whatever values they operate
/// on, so a secret cannot be inferred from how long they ran. Branches and the addresses of loads and stores are not
/// covered. PSTATE.DIT is bit 24 of the value this reads.
///
/// `__builtin_arm_rsr64` is clang's one-instruction builtin for `mrs` (ACLE's `__arm_rsr64`), not inline assembly:
/// the compiler emits the instruction itself, choosing its register. Clang lowers it to LLVM's
/// `llvm.read_volatile_register`, which has side effects: each read runs where it is written, never removed when its
/// result goes unused nor merged with another read, since the register can change between two (a `bytes_dit_write`).
BYTES_CRYPTO_INLINE uint64_t bytes_dit_read(void) {
    return __builtin_arm_rsr64("S3_3_C4_C2_5");
}

/// `msr`: writes the DIT register (bit 24 sets PSTATE.DIT).
///
/// `msr` ("move to system register") is `mrs`'s opposite: it copies a general register into a system register
/// (`bytes_dit_read` explains the numeric name `S3_3_C4_C2_5` and what PSTATE.DIT guarantees). Writing a value
/// with bit 24 set turns data-independent timing on for this thread's following instructions, and clearing it turns
/// it off. On a CPU without FEAT_DIT the instruction traps (the process takes an illegal-instruction fault), which is
/// why callers check `hw.optional.arm.FEAT_DIT` first.
///
/// `__builtin_arm_wsr64` is clang's one-instruction builtin for `msr` (ACLE's `__arm_wsr64`). Clang lowers it to
/// LLVM's `llvm.write_register`, which LLVM treats as reading and writing any memory, as the `"memory"` clobber of
/// the inline assembly this replaced did: the compiler must not move loads or stores across it, nor keep memory
/// values in registers across it. The write needs that because what follows it is timing-sensitive code that reads
/// secrets from memory: if the compiler hoisted such a load above the `msr`, the load would run before DIT was on.
/// The same side effects keep the write from being deleted or reordered against other register accesses.
BYTES_CRYPTO_INLINE void bytes_dit_write(uint64_t value) {
    __builtin_arm_wsr64("S3_3_C4_C2_5", value);
}

#endif

#endif
