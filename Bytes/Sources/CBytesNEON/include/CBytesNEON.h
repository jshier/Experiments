// Byte shuffles for the Bytes package that Swift can't express, one wrapper per NEON instruction: table lookups (`tbl`,
// `tbx`), the permutes (`uzp1`/`uzp2`, `zip1`/`zip2`), and the pairwise add (`addp`), plus a compiler barrier that is
// no instruction at all. Swift's SIMD swizzle compiles to a scalar loop, and its `Builtin` module doesn't expose
// CPU-specific intrinsics. Everything composed of them (`ByteLanes.deinterleave`/`interleave`, `ByteBlock.gather`) is
// Swift.
//
// `bytes_table4` returns, for every lane i, byte `index[i]` of the four concatenated table vectors, or 0 if
// `index[i]` is past the end: exactly NEON's `vqtbl4q_u8`. Swift imports `bytes_u8x16` as
// `SIMD16<UInt8>`, and the `static inline` function is inlined into Swift code as a single `tbl`
// instruction.
//
// Defined only on ARM64 without `BYTES_PORTABLE` (the package's `Portable` trait): elsewhere the module is empty, and
// Swift's callers (`ByteLanes`, `ByteBlock.gather`) take their own lane-at-a-time paths with the same results, under
// `#if NEONShuffle && arch(arm64) && !Portable`.

#ifndef C_BYTES_NEON_H
#define C_BYTES_NEON_H

#if defined(__aarch64__) && !defined(BYTES_PORTABLE)
#define BYTES_NEON 1

#include <stdint.h>
#include <arm_neon.h>

/// 16 bytes, imported into Swift as `SIMD16<UInt8>`.
typedef uint8_t bytes_u8x16 __attribute__((ext_vector_type(16)));

#define BYTES_INLINE static inline __attribute__((always_inline))

/// A lookup in a 32-byte table: `vqtbl2q_u8`. Result byte i is `table[index[i]]` for the two concatenated registers, or 0
/// when `index[i]` is 32 or more. On Apple's CPUs it costs what a lookup in one register does.
BYTES_INLINE bytes_u8x16 bytes_table2(bytes_u8x16 a, bytes_u8x16 b, bytes_u8x16 index) {
    uint8x16x2_t table = { { (uint8x16_t)a, (uint8x16_t)b } };
    return (bytes_u8x16)vqtbl2q_u8(table, (uint8x16_t)index);
}

/// A lookup in a 48-byte table: `vqtbl3q_u8`. `tbl` is a table lookup done for all 16 lanes at once: result byte i is
/// `table[index[i]]` (the table being the concatenated registers `a`, `b`, `c`), or 0 when `index[i]` is past the
/// table's end. The library uses it to rearrange bytes and to map small values through a 16- to 64-entry table (Base64
/// alphabets, byte gathers) with no loop.
BYTES_INLINE bytes_u8x16 bytes_table3(bytes_u8x16 a, bytes_u8x16 b, bytes_u8x16 c, bytes_u8x16 index) {
    uint8x16x3_t table = { { (uint8x16_t)a, (uint8x16_t)b, (uint8x16_t)c } };
    return (bytes_u8x16)vqtbl3q_u8(table, (uint8x16_t)index);
}

/// A lookup in a 64-byte table: `vqtbl4q_u8`. Result byte i is `table[index[i]]` for the four concatenated registers,
/// or 0 when `index[i]` is 64 or more. The widest single-instruction lookup NEON has.
BYTES_INLINE bytes_u8x16 bytes_table4(bytes_u8x16 a, bytes_u8x16 b, bytes_u8x16 c, bytes_u8x16 d, bytes_u8x16 index) {
    uint8x16x4_t table = { { (uint8x16_t)a, (uint8x16_t)b, (uint8x16_t)c, (uint8x16_t)d } };
    return (bytes_u8x16)vqtbl4q_u8(table, (uint8x16_t)index);
}

/// A lookup in a 16-byte table: `vqtbl1q_u8`. Result byte i is `a[index[i]]`, or 0 when `index[i]` is 16 or more:
/// sixteen table reads, or an arbitrary byte permutation of `a`, in one instruction.
BYTES_INLINE bytes_u8x16 bytes_table1(bytes_u8x16 a, bytes_u8x16 index) {
    return (bytes_u8x16)vqtbl1q_u8((uint8x16_t)a, (uint8x16_t)index);
}

/// A lookup in a 16-byte table that keeps `fallback`'s lane where `index[i]` is 16 or more: `vqtbx1q_u8`. This is
/// `tbx`, the sibling of `tbl` that leaves out-of-range lanes alone instead of zeroing them, so lookups in
/// consecutive tables can be chained (each one fills the lanes whose indexes fall in its range).
BYTES_INLINE bytes_u8x16 bytes_table1x(bytes_u8x16 fallback, bytes_u8x16 a, bytes_u8x16 index) {
    return (bytes_u8x16)vqtbx1q_u8((uint8x16_t)fallback, (uint8x16_t)a, (uint8x16_t)index);
}

/// A lookup in a 48-byte table that keeps `fallback`'s lane where `index[i]` is 48 or more: `vqtbx3q_u8`.
BYTES_INLINE bytes_u8x16 bytes_table3x(bytes_u8x16 fallback, bytes_u8x16 a, bytes_u8x16 b, bytes_u8x16 c, bytes_u8x16 index) {
    uint8x16x3_t table = { { (uint8x16_t)a, (uint8x16_t)b, (uint8x16_t)c } };
    return (bytes_u8x16)vqtbx3q_u8((uint8x16_t)fallback, table, (uint8x16_t)index);
}

/// A lookup in a 64-byte table that keeps `fallback`'s lane where `index[i]` is 64 or more: `vqtbx4q_u8`.
BYTES_INLINE bytes_u8x16 bytes_table4x(bytes_u8x16 fallback, bytes_u8x16 a, bytes_u8x16 b, bytes_u8x16 c, bytes_u8x16 d, bytes_u8x16 index) {
    uint8x16x4_t table = { { (uint8x16_t)a, (uint8x16_t)b, (uint8x16_t)c, (uint8x16_t)d } };
    return (bytes_u8x16)vqtbx4q_u8((uint8x16_t)fallback, table, (uint8x16_t)index);
}

/// `uzp1` (unzip): the even-numbered bytes (0, 2, 4, …) of `a`, then of `b`. With `uzp2` it splits interleaved data
/// into its channels (for example the even and odd bytes of a pair stream).
BYTES_INLINE bytes_u8x16 bytes_uzp1(bytes_u8x16 a, bytes_u8x16 b) {
    return (bytes_u8x16)vuzp1q_u8((uint8x16_t)a, (uint8x16_t)b);
}

/// `uzp2` (unzip): the odd-numbered bytes (1, 3, 5, …) of `a`, then of `b`: the other channel `uzp1` leaves.
BYTES_INLINE bytes_u8x16 bytes_uzp2(bytes_u8x16 a, bytes_u8x16 b) {
    return (bytes_u8x16)vuzp2q_u8((uint8x16_t)a, (uint8x16_t)b);
}

/// `zip1` of bytes: a[0], b[0], a[1], b[1], … a[7], b[7]. It interleaves the low halves of two vectors, the inverse of
/// `uzp1`/`uzp2` (it joins two channels into one stream).
BYTES_INLINE bytes_u8x16 bytes_zip1(bytes_u8x16 a, bytes_u8x16 b) {
    return (bytes_u8x16)vzip1q_u8((uint8x16_t)a, (uint8x16_t)b);
}

/// `zip2` of bytes: a[8], b[8], … a[15], b[15]: the same interleave as `zip1`, of the high halves.
BYTES_INLINE bytes_u8x16 bytes_zip2(bytes_u8x16 a, bytes_u8x16 b) {
    return (bytes_u8x16)vzip2q_u8((uint8x16_t)a, (uint8x16_t)b);
}

/// `zip1` of 2-byte pairs: the low four pairs of `a` and `b`, alternating (the same instruction on 16-bit lanes, so
/// two-byte units stay together).
BYTES_INLINE bytes_u8x16 bytes_zip1_pairs(bytes_u8x16 a, bytes_u8x16 b) {
    return (bytes_u8x16)vreinterpretq_u8_u16(vzip1q_u16(vreinterpretq_u16_u8((uint8x16_t)a), vreinterpretq_u16_u8((uint8x16_t)b)));
}

/// `zip2` of 2-byte pairs: the high four pairs of `a` and `b`, alternating.
BYTES_INLINE bytes_u8x16 bytes_zip2_pairs(bytes_u8x16 a, bytes_u8x16 b) {
    return (bytes_u8x16)vreinterpretq_u8_u16(vzip2q_u16(vreinterpretq_u16_u8((uint8x16_t)a), vreinterpretq_u16_u8((uint8x16_t)b)));
}

/// `addp` (pairwise add): the sums of adjacent byte pairs of `a` (a[0] + a[1], a[2] + a[3], …) in the low half of the
/// result, then of `b` in the high half, each wrapping at 256. It adds neighbouring lanes, which a plain vector add
/// cannot, and is the way to combine lane sums into fewer lanes.
BYTES_INLINE bytes_u8x16 bytes_addp(bytes_u8x16 a, bytes_u8x16 b) {
    return (bytes_u8x16)vpaddq_u8((uint8x16_t)a, (uint8x16_t)b);
}

/// `v` unchanged, through an empty `asm` (no instruction): LLVM can't see through it, so shuffles on either side stay
/// apart instead of being merged into four-vector shuffles that ARM64 builds a lane at a time, and loads feeding it
/// stay whole 16-byte loads (`ByteLanes.deinterleave`, `interleave`).
///
/// How the statement reads. `__asm__` is GCC-style inline assembly, which clang accepts: `__asm__(TEMPLATE : OUTPUTS :
/// INPUTS : CLOBBERS)`. The template is the assembly text to emit, and here it is empty, so no instruction is
/// generated. The operand lists still matter: `"+w"(v)` is one operand, numbered `%0` in the template (unused here),
/// that names the C variable `v`. The quoted part is its constraint: `w` asks for a SIMD/FP register (a `v` register
/// on ARM64), and `+` says the statement both reads the value and writes a new one into the same register. There are
/// no inputs or clobbers, so those parts are left out.
///
/// Why an empty template still has an effect. The compiler does not look inside the template: it only trusts the
/// operand lists. So it must assume the statement computes a new `v` from the old one in some way it cannot see. LLVM
/// can no longer know that the value after is the value before, and cannot move or merge operations on `v` across
/// the statement. A shuffle computed before it and a shuffle computed after it therefore stay two shuffles, instead of
/// being folded into one wider shuffle (which ARM64 builds a lane at a time), and a load whose result passes through
/// it must produce the whole register (one 16-byte load). The cost is nothing at run time: the value already sits in
/// a register, and the statement emits nothing.
///
/// There is no `volatile`: `volatile` would stop the compiler deleting or reordering the statement relative to
/// other volatile ones, which an empty barrier on a value does not need. The statement is meant to be removable if
/// `v` is never used, and ordered only by its data dependency on `v`. It touches no memory, so there is no `"memory"`
/// clobber either.
BYTES_INLINE bytes_u8x16 bytes_opaque(bytes_u8x16 v) {
    __asm__("" : "+w"(v));
    return v;
}

/// `bytes_opaque` for a general register (`"+r"`): `optimizerBarrier(_:)`.
BYTES_INLINE uint32_t bytes_opaque_u32(uint32_t v) {
    __asm__("" : "+r"(v));
    return v;
}

BYTES_INLINE uint64_t bytes_opaque_u64(uint64_t v) {
    __asm__("" : "+r"(v));
    return v;
}

/// Waits a moment for another core (`wfe`: until an event, at most about 1.2 µs on Apple's CPUs, where a timer makes one; the core
/// rests meanwhile): `pauseBriefly()`.
BYTES_INLINE void bytes_pause(void) {
#if defined(__APPLE__)
    __builtin_arm_wfe();
#else
    __builtin_arm_yield();
#endif
}

/// `condition ? a : b` as one conditional select (`csel`), whatever LLVM would guess about the condition:
/// `unpredictableSelect(_:_:_:)`. No assembly: `__builtin_unpredictable` marks the `select` in LLVM's IR as
/// `!unpredictable`, and the passes that turn selections back into branches (AArch64's select optimization, jump
/// threading) leave a marked one alone.
BYTES_INLINE uint32_t bytes_select_u32(_Bool condition, uint32_t a, uint32_t b) {
    return __builtin_unpredictable(condition) ? a : b;
}

BYTES_INLINE uint64_t bytes_select_u64(_Bool condition, uint64_t a, uint64_t b) {
    return __builtin_unpredictable(condition) ? a : b;
}

/// Four vectors, imported into Swift as a struct of four `SIMD16<UInt8>`s.
typedef struct { bytes_u8x16 v0, v1, v2, v3; } bytes_u8x16x4;

/// `bytes_opaque` on four vectors at once, one empty `asm` (no instruction): four separate ones let LLVM order the
/// steps around them differently, which cost Base64's decoder a spill. The statement is `bytes_opaque`'s (see there
/// for the template, the operand lists, and the constraints) with four `"+w"` operands, `%0` to `%3`, each a vector
/// the statement may rewrite: after it, none of the four values can be traced to its source, and all four must be
/// complete registers at that one point. Still no instruction, no `volatile`, no `"memory"`.
BYTES_INLINE bytes_u8x16x4 bytes_opaque4(bytes_u8x16 a, bytes_u8x16 b, bytes_u8x16 c, bytes_u8x16 d) {
    __asm__("" : "+w"(a), "+w"(b), "+w"(c), "+w"(d));
    bytes_u8x16x4 result = { a, b, c, d };
    return result;
}

/// `ld4`: 64 bytes in four vectors, byte i in lane i / 4 of vector i % 4.
BYTES_INLINE bytes_u8x16x4 bytes_load4(const void *_Nonnull bytes) {
    uint8x16x4_t v = vld4q_u8((const uint8_t *)bytes);
    bytes_u8x16x4 result = { (bytes_u8x16)v.val[0], (bytes_u8x16)v.val[1], (bytes_u8x16)v.val[2], (bytes_u8x16)v.val[3] };
    return result;
}

/// `sri` by 1, 2, and 4: `b` shifted right into the bits below `a`'s highest 1, 2, or 4 of each lane.
BYTES_INLINE bytes_u8x16 bytes_sri1(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vsriq_n_u8((uint8x16_t)a, (uint8x16_t)b, 1); }
BYTES_INLINE bytes_u8x16 bytes_sri2(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vsriq_n_u8((uint8x16_t)a, (uint8x16_t)b, 2); }
BYTES_INLINE bytes_u8x16 bytes_sri4(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vsriq_n_u8((uint8x16_t)a, (uint8x16_t)b, 4); }

/// `sli` by 4: `b`'s low half of each lane shifted left into the bits above `a`'s.
BYTES_INLINE bytes_u8x16 bytes_sli4(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vsliq_n_u8((uint8x16_t)a, (uint8x16_t)b, 4); }

/// `shrn` by 4: the middle eight bits of each 16-bit lane, as one word.
BYTES_INLINE uint64_t bytes_shrn4(bytes_u8x16 v) {
    return vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8((uint8x16_t)v), 4)), 0);
}

/// `uabd`: |a - b| in each lane.
BYTES_INLINE bytes_u8x16 bytes_uabd(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vabdq_u8((uint8x16_t)a, (uint8x16_t)b); }
/// `uhadd`: (a + b) / 2 in each lane, the sum in nine bits, rounded down.
BYTES_INLINE bytes_u8x16 bytes_uhadd(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vhaddq_u8((uint8x16_t)a, (uint8x16_t)b); }
/// `umin`: the smaller one in each lane.
BYTES_INLINE bytes_u8x16 bytes_umin(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vminq_u8((uint8x16_t)a, (uint8x16_t)b); }
/// `cmhs`: all ones in each lane where a >= b.
BYTES_INLINE bytes_u8x16 bytes_cmhs(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vcgeq_u8((uint8x16_t)a, (uint8x16_t)b); }
/// `cmeq`: all ones in each lane where a == b.
BYTES_INLINE bytes_u8x16 bytes_cmeq(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vceqq_u8((uint8x16_t)a, (uint8x16_t)b); }
/// `bsl`: a's bits where the mask has ones, b's elsewhere.
BYTES_INLINE bytes_u8x16 bytes_bsl(bytes_u8x16 mask, bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vbslq_u8((uint8x16_t)mask, (uint8x16_t)a, (uint8x16_t)b); }
/// `ext`: the bytes of a from the 4th, 8th, or 12th on, then the first of b.
BYTES_INLINE bytes_u8x16 bytes_ext_4_lanes(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vextq_u8((uint8x16_t)a, (uint8x16_t)b, 4); }
BYTES_INLINE bytes_u8x16 bytes_ext_8_lanes(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vextq_u8((uint8x16_t)a, (uint8x16_t)b, 8); }
BYTES_INLINE bytes_u8x16 bytes_ext_12_lanes(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vextq_u8((uint8x16_t)a, (uint8x16_t)b, 12); }
/// `zip1` and `zip2` of words and of double words.
BYTES_INLINE bytes_u8x16 bytes_zip1_words(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vzip1q_u32((uint32x4_t)a, (uint32x4_t)b); }
BYTES_INLINE bytes_u8x16 bytes_zip2_words(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vzip2q_u32((uint32x4_t)a, (uint32x4_t)b); }
BYTES_INLINE bytes_u8x16 bytes_zip1_doublewords(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vzip1q_u64((uint64x2_t)a, (uint64x2_t)b); }
BYTES_INLINE bytes_u8x16 bytes_zip2_doublewords(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vzip2q_u64((uint64x2_t)a, (uint64x2_t)b); }

// The upper half of twice the product of two signed numbers (`sqdmulh`): a division by a constant, for numbers far below the lanes' size.
BYTES_INLINE bytes_u8x16 bytes_sqdmulh_halfwords(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vqdmulhq_s16((int16x8_t)a, (int16x8_t)b); }
BYTES_INLINE bytes_u8x16 bytes_sqdmulh_words(bytes_u8x16 a, bytes_u8x16 b) { return (bytes_u8x16)vqdmulhq_s32((int32x4_t)a, (int32x4_t)b); }

// Shifts by a count for each lane, signed: to the left, or to the right if it's negative (`ushl`). Of wider lanes the lowest byte is the count.
BYTES_INLINE bytes_u8x16 bytes_ushl(bytes_u8x16 a, bytes_u8x16 counts) { return (bytes_u8x16)vshlq_u8((uint8x16_t)a, (int8x16_t)counts); }
BYTES_INLINE bytes_u8x16 bytes_ushl_halfwords(bytes_u8x16 a, bytes_u8x16 counts) { return (bytes_u8x16)vshlq_u16((uint16x8_t)a, (int16x8_t)counts); }
BYTES_INLINE bytes_u8x16 bytes_ushl_words(bytes_u8x16 a, bytes_u8x16 counts) { return (bytes_u8x16)vshlq_u32((uint32x4_t)a, (int32x4_t)counts); }
BYTES_INLINE bytes_u8x16 bytes_ushl_doublewords(bytes_u8x16 a, bytes_u8x16 counts) { return (bytes_u8x16)vshlq_u64((uint64x2_t)a, (int64x2_t)counts); }
BYTES_INLINE bytes_u8x16 bytes_rbit(bytes_u8x16 a) { return (bytes_u8x16)vrbitq_u8((uint8x16_t)a); }
/// Eight sums of 16 bits, and two neighbouring lanes of `a` added to each (`uadalp`).
BYTES_INLINE bytes_u8x16 bytes_uadalp(bytes_u8x16 sums, bytes_u8x16 a) { return (bytes_u8x16)vpadalq_u8((uint16x8_t)sums, (uint8x16_t)a); }

#endif // BYTES_NEON

#endif
