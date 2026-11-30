// ARMv8's AES instructions for decryption, one wrapper per instruction: `aesd` (AddRoundKey, InvShiftRows,
// InvSubBytes), `aesimc` (InvMixColumns), and `aese` (for the key schedule's SubWord). Swift has no intrinsics;
// everything else (the key schedule, the rounds, CBC) is Swift, in `Native7z`'s `AESDecryptor`. Each wrapper is
// `static inline`, so Swift inlines it as the instruction itself.
//
// BytesCrypto has the encrypting half (`aese`/`aesmc`) in its own C module; decryption is proposed for it
// (Native7z/RESULTS.md), and this target goes away then.
//
// Only defined where the CPU has the instructions (every Apple silicon Mac); `AESDecryptor` uses a portable Swift
// inverse cipher elsewhere.

#ifndef C_NATIVE_7Z_H
#define C_NATIVE_7Z_H

#include <stdint.h>

#if defined(__aarch64__) && defined(__ARM_FEATURE_AES)
#define NATIVE_7Z_HAS_AES 1
#include <arm_neon.h>

/// 16 bytes, imported into Swift as `SIMD16<UInt8>`.
typedef uint8_t n7z_u8x16 __attribute__((ext_vector_type(16)));

#define N7Z_INLINE static inline __attribute__((always_inline))

/// `aesd`: AddRoundKey with `key`, then InvShiftRows and InvSubBytes.
N7Z_INLINE n7z_u8x16 n7z_aesd(n7z_u8x16 state, n7z_u8x16 key) {
    return (n7z_u8x16)vaesdq_u8((uint8x16_t)state, (uint8x16_t)key);
}

/// `aesimc`: InvMixColumns.
N7Z_INLINE n7z_u8x16 n7z_aesimc(n7z_u8x16 state) {
    return (n7z_u8x16)vaesimcq_u8((uint8x16_t)state);
}

/// `aesd` then `aesimc`: one middle round of the equivalent inverse cipher but its key addition (the next `aesd`
/// does it). Apple's cores fuse the pair.
N7Z_INLINE n7z_u8x16 n7z_aesd_round(n7z_u8x16 state, n7z_u8x16 key) {
    return (n7z_u8x16)vaesimcq_u8(vaesdq_u8((uint8x16_t)state, (uint8x16_t)key));
}

/// `aese` with a zero key: SubBytes and ShiftRows, for the key schedule's SubWord (on a word repeated in every
/// column, ShiftRows changes nothing).
N7Z_INLINE n7z_u8x16 n7z_aese_zero(n7z_u8x16 state) {
    return (n7z_u8x16)vaeseq_u8((uint8x16_t)state, vdupq_n_u8(0));
}

#endif

#endif
