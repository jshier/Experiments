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
