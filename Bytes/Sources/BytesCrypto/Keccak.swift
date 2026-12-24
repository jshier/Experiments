import Bytes
#if HardwareCrypto && arch(arm64) && !Portable
internal import CBytesCrypto
#endif

// Keccak-f[1600], the permutation under SHA-3, SHAKE, and ML-KEM's hashing (FIPS 202): 24 rounds on 25 64-bit lanes. One
// round, written once over `KeccakLane`, and two kinds of lane: a word (plain Swift), and a vector of two words from two
// independent states, on ARM's SHA-3 instructions (`eor3`, `rax1`, `xar`, `bcax`). The vector round is 66 instructions, four a
// cycle on Apple's cores, and permutes two states in the time of one: also one state alone, half of every vector idle, is
// faster than the 125 general-register operations a round needs. Constant-time: no branch and no index depends on the state.

/// What a Keccak round does to its lanes: 64-bit words, one state's or several's side by side.
protocol KeccakLane {
    /// a ⊕ b.
    static func xor(_ a: Self, _ b: Self) -> Self
    /// a ⊕ b ⊕ c.
    static func xor3(_ a: Self, _ b: Self, _ c: Self) -> Self
    /// a ⊕ (b rotated left by 1): θ's change to a column, from its neighbours' parities.
    static func xorRotatedByOne(_ a: Self, _ b: Self) -> Self
    /// (a ⊕ b) rotated left by `count`, one of ρ's (a literal: it chooses the instruction): θ and ρ on one lane.
    static func xorRotated(_ a: Self, _ b: Self, by count: Int) -> Self
    /// a ⊕ (b & ~c): χ.
    static func xorAndNot(_ a: Self, _ b: Self, _ c: Self) -> Self
    /// `word` for every state.
    static func splat(_ word: UInt64) -> Self
    /// `word` for the first state, zero for the others.
    static func first(_ word: UInt64) -> Self
    /// The first state's word.
    var firstWord: UInt64 { get }
}

extension UInt64: KeccakLane {
    @inline(__always) static func xor(_ a: UInt64, _ b: UInt64) -> UInt64 { a ^ b }
    @inline(__always) static func xor3(_ a: UInt64, _ b: UInt64, _ c: UInt64) -> UInt64 { a ^ b ^ c }
    @inline(__always) static func xorRotatedByOne(_ a: UInt64, _ b: UInt64) -> UInt64 { a ^ (b &<< 1 | b &>> 63) }
    @inline(__always) static func xorRotated(_ a: UInt64, _ b: UInt64, by count: Int) -> UInt64 {
        let sum = a ^ b
        return sum &<< UInt64(count) | sum &>> UInt64(64 &- count)
    }

    @inline(__always) static func xorAndNot(_ a: UInt64, _ b: UInt64, _ c: UInt64) -> UInt64 { a ^ (b & ~c) }
    @inline(__always) static func splat(_ word: UInt64) -> UInt64 { word }
    @inline(__always) static func first(_ word: UInt64) -> UInt64 { word }
    @inline(__always) var firstWord: UInt64 { self }
}

#if HardwareCrypto && arch(arm64) && !Portable
extension SIMD2<UInt64>: KeccakLane {
    @inline(__always) static func xor(_ a: Self, _ b: Self) -> Self { a ^ b }
    @inline(__always) static func xor3(_ a: Self, _ b: Self, _ c: Self) -> Self { bytes_eor3(a, b, c) }
    @inline(__always) static func xorRotatedByOne(_ a: Self, _ b: Self) -> Self { bytes_rax1(a, b) }
    @inline(__always) static func xorRotated(_ a: Self, _ b: Self, by count: Int) -> Self {
        // A constant at every call: one instruction is left.
        switch count {
        case 1: bytes_xar_1(a, b)
        case 2: bytes_xar_2(a, b)
        case 3: bytes_xar_3(a, b)
        case 6: bytes_xar_6(a, b)
        case 8: bytes_xar_8(a, b)
        case 10: bytes_xar_10(a, b)
        case 14: bytes_xar_14(a, b)
        case 15: bytes_xar_15(a, b)
        case 18: bytes_xar_18(a, b)
        case 20: bytes_xar_20(a, b)
        case 21: bytes_xar_21(a, b)
        case 25: bytes_xar_25(a, b)
        case 27: bytes_xar_27(a, b)
        case 28: bytes_xar_28(a, b)
        case 36: bytes_xar_36(a, b)
        case 39: bytes_xar_39(a, b)
        case 41: bytes_xar_41(a, b)
        case 43: bytes_xar_43(a, b)
        case 44: bytes_xar_44(a, b)
        case 45: bytes_xar_45(a, b)
        case 55: bytes_xar_55(a, b)
        case 56: bytes_xar_56(a, b)
        case 61: bytes_xar_61(a, b)
        case 62: bytes_xar_62(a, b)
        default: preconditionFailure("Not one of Keccak's rotations")
        }
    }

    @inline(__always) static func xorAndNot(_ a: Self, _ b: Self, _ c: Self) -> Self { bytes_bcax(a, b, c) }
    @inline(__always) static func splat(_ word: UInt64) -> Self { SIMD2(repeating: word) }
    @inline(__always) static func first(_ word: UInt64) -> Self { SIMD2(word, 0) }
    @inline(__always) var firstWord: UInt64 { self[0] }
}
#endif

/// Keccak's 25 lanes (lane x + 5y is FIPS 202's A[x, y]) as separate values, which stay in registers through a permutation.
struct KeccakLanes<Lane: KeccakLane> {
    var a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15, a16, a17, a18, a19, a20, a21, a22, a23, a24: Lane

    /// The five steps of one round, θ, ρ, π, χ, and ι with its `constant`.
    @inline(__always)
    mutating func round(_ constant: UInt64) {
        let c0 = Lane.xor3(Lane.xor3(a0, a5, a10), a15, a20), c1 = Lane.xor3(Lane.xor3(a1, a6, a11), a16, a21)
        let c2 = Lane.xor3(Lane.xor3(a2, a7, a12), a17, a22), c3 = Lane.xor3(Lane.xor3(a3, a8, a13), a18, a23)
        let c4 = Lane.xor3(Lane.xor3(a4, a9, a14), a19, a24)
        let d0 = Lane.xorRotatedByOne(c4, c1), d1 = Lane.xorRotatedByOne(c0, c2), d2 = Lane.xorRotatedByOne(c1, c3)
        let d3 = Lane.xorRotatedByOne(c2, c4), d4 = Lane.xorRotatedByOne(c3, c0)
        let b0 = Lane.xor(a0, d0)
        let b1 = Lane.xorRotated(a6, d1, by: 44)
        let b2 = Lane.xorRotated(a12, d2, by: 43)
        let b3 = Lane.xorRotated(a18, d3, by: 21)
        let b4 = Lane.xorRotated(a24, d4, by: 14)
        let b5 = Lane.xorRotated(a3, d3, by: 28)
        let b6 = Lane.xorRotated(a9, d4, by: 20)
        let b7 = Lane.xorRotated(a10, d0, by: 3)
        let b8 = Lane.xorRotated(a16, d1, by: 45)
        let b9 = Lane.xorRotated(a22, d2, by: 61)
        let b10 = Lane.xorRotated(a1, d1, by: 1)
        let b11 = Lane.xorRotated(a7, d2, by: 6)
        let b12 = Lane.xorRotated(a13, d3, by: 25)
        let b13 = Lane.xorRotated(a19, d4, by: 8)
        let b14 = Lane.xorRotated(a20, d0, by: 18)
        let b15 = Lane.xorRotated(a4, d4, by: 27)
        let b16 = Lane.xorRotated(a5, d0, by: 36)
        let b17 = Lane.xorRotated(a11, d1, by: 10)
        let b18 = Lane.xorRotated(a17, d2, by: 15)
        let b19 = Lane.xorRotated(a23, d3, by: 56)
        let b20 = Lane.xorRotated(a2, d2, by: 62)
        let b21 = Lane.xorRotated(a8, d3, by: 55)
        let b22 = Lane.xorRotated(a14, d4, by: 39)
        let b23 = Lane.xorRotated(a15, d0, by: 41)
        let b24 = Lane.xorRotated(a21, d1, by: 2)
        a0 = Lane.xor(Lane.xorAndNot(b0, b2, b1), Lane.splat(constant)); a1 = Lane.xorAndNot(b1, b3, b2); a2 = Lane.xorAndNot(b2, b4, b3)
        a3 = Lane.xorAndNot(b3, b0, b4); a4 = Lane.xorAndNot(b4, b1, b0)
        a5 = Lane.xorAndNot(b5, b7, b6); a6 = Lane.xorAndNot(b6, b8, b7); a7 = Lane.xorAndNot(b7, b9, b8)
        a8 = Lane.xorAndNot(b8, b5, b9); a9 = Lane.xorAndNot(b9, b6, b5)
        a10 = Lane.xorAndNot(b10, b12, b11); a11 = Lane.xorAndNot(b11, b13, b12); a12 = Lane.xorAndNot(b12, b14, b13)
        a13 = Lane.xorAndNot(b13, b10, b14); a14 = Lane.xorAndNot(b14, b11, b10)
        a15 = Lane.xorAndNot(b15, b17, b16); a16 = Lane.xorAndNot(b16, b18, b17); a17 = Lane.xorAndNot(b17, b19, b18)
        a18 = Lane.xorAndNot(b18, b15, b19); a19 = Lane.xorAndNot(b19, b16, b15)
        a20 = Lane.xorAndNot(b20, b22, b21); a21 = Lane.xorAndNot(b21, b23, b22); a22 = Lane.xorAndNot(b22, b24, b23)
        a23 = Lane.xorAndNot(b23, b20, b24); a24 = Lane.xorAndNot(b24, b21, b20)
    }

    /// Keccak-f[1600]: the 24 rounds, four an iteration: 490 cycles for two states (M1 Max), as with all of them written out, in a
    /// sixth of the code. (Two an iteration: 503, from the moves that put the lanes back in their registers.)
    @inline(__always)
    mutating func permute() {
        let constants = Keccak.roundConstants
        for index in constants.indices {
            round(constants[index][0])
            round(constants[index][1])
            round(constants[index][2])
            round(constants[index][3])
        }
    }
}

/// The permutation on states in memory.
package enum Keccak {
    /// ι's constants (FIPS 202, 3.2.5), four rounds' at a time.
    static let roundConstants: InlineArray<6, InlineArray<4, UInt64>> = [
        [0x0000_0000_0000_0001, 0x0000_0000_0000_8082, 0x8000_0000_0000_808A, 0x8000_0000_8000_8000],
        [0x0000_0000_0000_808B, 0x0000_0000_8000_0001, 0x8000_0000_8000_8081, 0x8000_0000_0000_8009],
        [0x0000_0000_0000_008A, 0x0000_0000_0000_0088, 0x0000_0000_8000_8009, 0x0000_0000_8000_000A],
        [0x0000_0000_8000_808B, 0x8000_0000_0000_008B, 0x8000_0000_0000_8089, 0x8000_0000_0000_8003],
        [0x8000_0000_0000_8002, 0x8000_0000_0000_0080, 0x0000_0000_0000_800A, 0x8000_0000_8000_000A],
        [0x8000_0000_8000_8081, 0x8000_0000_0000_8080, 0x0000_0000_8000_0001, 0x8000_0000_8000_8008],
    ]

    /// One state: 25 lanes, little-endian in the sponge's byte order.
    package typealias State = InlineArray<25, UInt64>
    /// Two independent states side by side: lane i of the first in `[i][0]`, of the second in `[i][1]`.
    package typealias PairState = InlineArray<25, SIMD2<UInt64>>

    #if HardwareCrypto && arch(arm64) && !Portable
    /// Whether the C module was compiled with the SHA-3 extension (every Apple silicon Mac): a constant, so tests fold.
    @inline(__always)
    static var hasInstructions: Bool { BYTES_CRYPTO_HAS_EOR3 != 0 }
    #endif

    /// Keccak-f[1600] on `state`.
    package static func permute(_ state: inout State) {
        absorb(RawSpan(), rate: 0, into: &state)
    }

    /// Keccak-f[1600] on both states of a pair: in the time of one, with the SHA-3 instructions.
    ///
    /// Four states are two pairs, one after the other: a pair's rounds already fill the core's vector units, so nothing is
    /// gained by interleaving more.
    package static func permute(_ pair: inout PairState) {
        #if HardwareCrypto && arch(arm64) && !Portable
        if hasInstructions {
            permuteWithInstructions(&pair)
            return
        }
        #endif
        permutePortably(&pair)
    }

    /// Absorbs `blocks`, whole blocks of `rate` bytes: each XORed into the state's first lanes, then the permutation. With no
    /// `blocks`, the permutation alone.
    ///
    /// - Parameters:
    ///   - blocks: Whole blocks, or nothing.
    ///   - rate: A block's size in bytes: 72, 104, 136, 144, or 168 (ignored without blocks).
    ///   - state: The state.
    package static func absorb(_ blocks: RawSpan, rate: Int, into state: inout State) {
        precondition(blocks.byteCount == 0 || (rate >= 72 && rate <= 168 && blocks.byteCount % rate == 0), "SHA-3 blocks must be whole")
        #if HardwareCrypto && arch(arm64) && !Portable
        if hasInstructions {
            absorbWithInstructions(blocks, rate: rate, into: &state)
            return
        }
        #endif
        absorbPortably(blocks, rate: rate, into: &state)
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    @inline(never)
    static func permuteWithInstructions(_ pair: inout PairState) {
        var lanes = KeccakLanes(pair)
        lanes.permute()
        lanes.store(into: &pair)
    }

    @inline(never)
    static func absorbWithInstructions(_ blocks: RawSpan, rate: Int, into state: inout State) {
        var lanes = KeccakLanes<SIMD2<UInt64>>(state)
        absorb(blocks, rate: rate, into: &lanes)
        lanes.store(into: &state)
    }
    #endif

    /// Both states permuted one after the other, without the instructions.
    @inline(never)
    package static func permutePortably(_ pair: inout PairState) {
        for index in 0..<2 {
            var state = State(repeating: 0)
            for lane in 0..<25 {
                state[lane] = pair[lane][index]
            }
            absorbPortably(RawSpan(), rate: 0, into: &state)
            for lane in 0..<25 {
                pair[lane][index] = state[lane]
            }
            // (The caller clears `pair`, not this copy. The lanes in `absorbPortably`'s registers and spills can't be reached.)
            secureZero(&state)
        }
    }

    /// `absorb` without the instructions.
    @inline(never)
    package static func absorbPortably(_ blocks: RawSpan, rate: Int, into state: inout State) {
        var lanes = KeccakLanes<UInt64>(state)
        absorb(blocks, rate: rate, into: &lanes)
        lanes.store(into: &state)
    }

    /// The blocks' loop, the lanes in registers from one block to the next.
    @inline(__always)
    static func absorb<Lane: KeccakLane>(_ blocks: RawSpan, rate: Int, into lanes: inout KeccakLanes<Lane>) {
        guard blocks.byteCount > 0 else {
            lanes.permute()
            return
        }
        var offset = 0
        while blocks.byteCount &- offset >= rate {
            lanes.add(blocks, at: offset, rate: rate)
            lanes.permute()
            offset &+= rate
        }
    }
}

extension KeccakLanes {
    /// XORs the block of `rate` bytes at `offset` into the first lanes. Every rate's lanes start with the next smaller
    /// rate's.
    ///
    /// A message word goes into every state of a vector lane (`ld1r`, one instruction): the other states only take it
    /// along, since every step works lane by lane, and the one state's word is all that's stored. (Put in the first state
    /// alone, each word went through a general register: `ldr`, `fmov` out and back, an `eor`.)
    ///
    /// - Precondition: `rate` bytes from `offset` are in `blocks`.
    @inline(__always)
    mutating func add(_ blocks: RawSpan, at offset: Int, rate: Int) {
        precondition(offset >= 0 && rate <= blocks.byteCount &- offset, "A Keccak block is in the message")
        @inline(__always) func lane(_ index: Int) -> Lane {
            // Unsafe: an unchecked load. Safe: lane `index` is below `rate / 8` at every call, and the block's `rate` bytes
            // are in `blocks` (checked above). Any bytes are a valid word.
            Lane.splat(UInt64(littleEndian: unsafe blocks.unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ 8 &* index, as: UInt64.self)))
        }
        a0 = Lane.xor(a0, lane(0)); a1 = Lane.xor(a1, lane(1)); a2 = Lane.xor(a2, lane(2))
        a3 = Lane.xor(a3, lane(3)); a4 = Lane.xor(a4, lane(4)); a5 = Lane.xor(a5, lane(5))
        a6 = Lane.xor(a6, lane(6)); a7 = Lane.xor(a7, lane(7)); a8 = Lane.xor(a8, lane(8))
        guard rate >= 104 else { return }
        a9 = Lane.xor(a9, lane(9)); a10 = Lane.xor(a10, lane(10)); a11 = Lane.xor(a11, lane(11)); a12 = Lane.xor(a12, lane(12))
        guard rate >= 136 else { return }
        a13 = Lane.xor(a13, lane(13)); a14 = Lane.xor(a14, lane(14)); a15 = Lane.xor(a15, lane(15)); a16 = Lane.xor(a16, lane(16))
        guard rate >= 144 else { return }
        a17 = Lane.xor(a17, lane(17))
        guard rate >= 168 else { return }
        a18 = Lane.xor(a18, lane(18)); a19 = Lane.xor(a19, lane(19)); a20 = Lane.xor(a20, lane(20))
    }

    /// The lanes of one state (the other states of a vector lane zero).
    @inline(__always)
    init(_ state: Keccak.State) {
        self.init(
            a0: .first(state[0]), a1: .first(state[1]), a2: .first(state[2]), a3: .first(state[3]), a4: .first(state[4]),
            a5: .first(state[5]), a6: .first(state[6]), a7: .first(state[7]), a8: .first(state[8]), a9: .first(state[9]),
            a10: .first(state[10]), a11: .first(state[11]), a12: .first(state[12]), a13: .first(state[13]), a14: .first(state[14]),
            a15: .first(state[15]), a16: .first(state[16]), a17: .first(state[17]), a18: .first(state[18]), a19: .first(state[19]),
            a20: .first(state[20]), a21: .first(state[21]), a22: .first(state[22]), a23: .first(state[23]), a24: .first(state[24])
        )
    }

    /// Writes one state back.
    @inline(__always)
    func store(into state: inout Keccak.State) {
        state[0] = a0.firstWord; state[1] = a1.firstWord; state[2] = a2.firstWord; state[3] = a3.firstWord; state[4] = a4.firstWord
        state[5] = a5.firstWord; state[6] = a6.firstWord; state[7] = a7.firstWord; state[8] = a8.firstWord; state[9] = a9.firstWord
        state[10] = a10.firstWord; state[11] = a11.firstWord; state[12] = a12.firstWord; state[13] = a13.firstWord; state[14] = a14.firstWord
        state[15] = a15.firstWord; state[16] = a16.firstWord; state[17] = a17.firstWord; state[18] = a18.firstWord; state[19] = a19.firstWord
        state[20] = a20.firstWord; state[21] = a21.firstWord; state[22] = a22.firstWord; state[23] = a23.firstWord; state[24] = a24.firstWord
    }
}

#if HardwareCrypto && arch(arm64) && !Portable
extension KeccakLanes where Lane == SIMD2<UInt64> {
    /// The lanes of a pair of states.
    @inline(__always)
    init(_ pair: Keccak.PairState) {
        self.init(
            a0: pair[0], a1: pair[1], a2: pair[2], a3: pair[3], a4: pair[4],
            a5: pair[5], a6: pair[6], a7: pair[7], a8: pair[8], a9: pair[9],
            a10: pair[10], a11: pair[11], a12: pair[12], a13: pair[13], a14: pair[14],
            a15: pair[15], a16: pair[16], a17: pair[17], a18: pair[18], a19: pair[19],
            a20: pair[20], a21: pair[21], a22: pair[22], a23: pair[23], a24: pair[24]
        )
    }

    /// Writes both states back.
    @inline(__always)
    func store(into pair: inout Keccak.PairState) {
        pair[0] = a0; pair[1] = a1; pair[2] = a2; pair[3] = a3; pair[4] = a4
        pair[5] = a5; pair[6] = a6; pair[7] = a7; pair[8] = a8; pair[9] = a9
        pair[10] = a10; pair[11] = a11; pair[12] = a12; pair[13] = a13; pair[14] = a14
        pair[15] = a15; pair[16] = a16; pair[17] = a17; pair[18] = a18; pair[19] = a19
        pair[20] = a20; pair[21] = a21; pair[22] = a22; pair[23] = a23; pair[24] = a24
    }
}
#endif
