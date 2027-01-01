internal import Bytes
#if HardwareCrypto && arch(arm64) && !Portable
internal import CBytesCrypto

/// `aese` then `aesmc`: one full middle round but its key addition (which the next `aese` does). Apple's cores fuse
/// the pair, which LLVM keeps adjacent (its scheduler models the fusion).
@inline(__always)
func aesRound(_ state: SIMD16<UInt8>, _ key: SIMD16<UInt8>) -> SIMD16<UInt8> {
    bytes_aesmc(bytes_aese(state, key))
}

/// `aesd` then `aesimc`: one middle round of the equivalent inverse cipher but its key addition (which the next `aesd`
/// does). Apple's cores fuse the pair.
@inline(__always)
func aesdRound(_ state: SIMD16<UInt8>, _ key: SIMD16<UInt8>) -> SIMD16<UInt8> {
    bytes_aesimc(bytes_aesd(state, key))
}
#endif

// AES (FIPS 197) encryption with 128-, 192-, and 256-bit keys, and counter mode (NIST SP 800-38A) in the three
// counter layouts formats use (`Counter.Layout`): a 128-bit little-endian counter (WinZip AES), a 64-bit big-endian
// one, and a 32-bit big-endian one in the last four bytes (GCM). Counter mode and GCM never run the inverse cipher;
// decryption and CBC are in AESDecryption.swift, for archives.
//
// On Apple silicon (the `HardwareCrypto` trait, the default) each round is one `aese` + `aesmc` pair through
// `CBytesCrypto`, twelve blocks interleaved in counter mode (`counterModeBatches12`, then eight, then one) so the
// pipelined AES units stay busy. Elsewhere, and in `Portable` builds, the cipher is bitsliced (`AESBitsliced`,
// BearSSL's `aes_ct64`: four blocks in eight 64-bit planes, the S-box as a Boolean circuit), so no memory access or
// branch depends on the key or data (table-based AES leaks its key through cache timing). The arithmetic S-box below
// (the field inversion and affine map on sixteen lanes) runs only in the portable builds' key schedule and in
// `encryptPortably`, the tests' second reference; with the instructions the key schedule's SubWord is an `aese`.

/// An AES key schedule, for encrypting blocks (counter mode and GCM) and decrypting them (``CBCDecryptor``). 128-,
/// 192-, or 256-bit keys.
///
/// ```swift
/// let aes = AES(key: key)                                // 16, 24, or 32 bytes
/// var counter = AES.Counter(littleEndianFrom: 1)         // WinZip AES's
/// aes.counterMode(ciphertext, into: &plaintext, counter: &counter)
/// ```
public struct AES: Sendable, BitwiseCopyable {
    /// The round keys: one per round and one more, 11, 13, or 15.
    @export(implementation) var roundKeys: InlineArray<15, SIMD16<UInt8>>
    /// The number of rounds: 10, 12, or 14.
    public let rounds: Int
    #if !(HardwareCrypto && arch(arm64) && !Portable)
    /// The round keys bitsliced, eight words a round (``AESBitsliced``): the portable builds' cipher.
    @export(implementation) let bitslicedKeys: InlineArray<120, UInt64>
    #endif

    /// A key schedule for `key`.
    ///
    /// - Parameter key: 16, 24, or 32 bytes.
    /// - Precondition: `key` is 16, 24, or 32 bytes.
    public init(key: RawSpan) {
        let wordCount = key.byteCount / 4
        precondition(key.byteCount == 16 || key.byteCount == 24 || key.byteCount == 32, "AES keys are 16, 24, or 32 bytes")
        rounds = wordCount &+ 6
        #if HardwareCrypto && arch(arm64) && !Portable
        if wordCount != 6 {
            roundKeys = InlineArray(repeating: .zero)
            wordCount == 4 ? expand128(key) : expand256(key)
            return
        }
        #endif
        // FIPS 197, 5.2: words of the expanded key, little-endian in memory order (byte 0 lowest).
        var words = InlineArray<60, UInt32>(repeating: 0)
        for index in 0..<wordCount {
            words[index] = UInt32(littleEndian: key.load(fromByteOffset: 4 &* index, as: UInt32.self))
        }
        var roundConstant: UInt32 = 1
        for index in wordCount..<(4 &* (rounds &+ 1)) {
            var word = words[index &- 1]
            if index % wordCount == 0 {
                // RotWord, SubWord, then the round constant in the first byte.
                word = AES.subWord(word.rotatedRight(by: 8)) ^ roundConstant
                roundConstant = UInt32(AES.double(UInt8(truncatingIfNeeded: roundConstant)))
            } else if wordCount > 6 && index % wordCount == 4 {
                word = AES.subWord(word)
            }
            words[index] = words[index &- wordCount] ^ word
        }
        var keys = InlineArray<15, SIMD16<UInt8>>(repeating: .zero)
        for round in 0...rounds {
            let block = SIMD4(words[4 &* round], words[4 &* round &+ 1], words[4 &* round &+ 2], words[4 &* round &+ 3])
            keys[round] = SIMD16<UInt8>(truncatingIfNeeded: SIMD16<UInt32>(
                block[0], block[0] >> 8, block[0] >> 16, block[0] >> 24, block[1], block[1] >> 8, block[1] >> 16, block[1] >> 24,
                block[2], block[2] >> 8, block[2] >> 16, block[2] >> 24, block[3], block[3] >> 8, block[3] >> 16, block[3] >> 24
            ))
        }
        roundKeys = keys
        #if !(HardwareCrypto && arch(arm64) && !Portable)
        bitslicedKeys = AESBitsliced.roundKeys(keys, rounds: rounds)
        #endif
        secureZero(&words)
        secureZero(&keys)
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// A 128-bit key's round keys, each from the one before in vector registers: nothing of it goes through memory but the keys themselves.
    /// 74 cycles a key on an M3 Ultra, and 98 for a 256-bit one; a word at a time, as FIPS 197 has it and as 192-bit keys still are, took 276 and 930.
    @inline(__always)
    private mutating func expand128(_ key: RawSpan) {
        var last = key.load(fromByteOffset: 0, as: SIMD16<UInt8>.self)
        roundKeys[0] = last
        var roundConstant: UInt8 = 1
        for round in 1...10 {
            last = AES.nextRoundKey(last, substituting: AES.lastWordRotated(last), roundConstant: roundConstant)
            roundKeys[round] = last
            roundConstant = AES.double(roundConstant)
        }
    }

    /// A 256-bit key's, in pairs: the first of each with RotWord and a round constant, the second with neither.
    @inline(__always)
    private mutating func expand256(_ key: RawSpan) {
        var even = key.load(fromByteOffset: 0, as: SIMD16<UInt8>.self), odd = key.load(fromByteOffset: 16, as: SIMD16<UInt8>.self)
        roundKeys[0] = even
        roundKeys[1] = odd
        var roundConstant: UInt8 = 1
        for pair in 1...6 {
            even = AES.nextRoundKey(even, substituting: AES.lastWordRotated(odd), roundConstant: roundConstant)
            odd = AES.nextRoundKey(odd, substituting: AES.lastWord(even), roundConstant: 0)
            roundKeys[2 &* pair] = even
            roundKeys[2 &* pair &+ 1] = odd
            roundConstant = AES.double(roundConstant)
        }
        roundKeys[14] = AES.nextRoundKey(even, substituting: AES.lastWordRotated(odd), roundConstant: roundConstant)
    }

    /// The four words after `key`'s (the round key one key length back): each its own word there, XORed with the word before it, and the first of
    /// them with SubWord of `word` (which is in all four columns, so that `aese`'s ShiftRows changes nothing) and the round constant.
    @inline(__always)
    private static func nextRoundKey(_ key: SIMD16<UInt8>, substituting word: SIMD16<UInt8>, roundConstant: UInt8) -> SIMD16<UInt8> {
        let constant = bitCast(SIMD4<UInt32>(repeating: UInt32(roundConstant)), to: SIMD16<UInt8>.self)
        let sums = key ^ whole(bytes_ext12(.zero, key))
        return whole(sums ^ whole(bytes_ext8(.zero, sums)) ^ whole(bytes_aese(word, .zero)) ^ constant)
    }

    /// `bytes`, which LLVM leaves whole (no instruction): it takes a shuffle that's XORed with something apart, into moves and XORs of single bytes through
    /// general registers, three times as many cycles.
    @inline(__always)
    private static func whole(_ bytes: SIMD16<UInt8>) -> SIMD16<UInt8> {
        bitCast(bytes_in_register(bitCast(bytes, to: SIMD2<UInt64>.self)), to: SIMD16<UInt8>.self)
    }

    /// The last word of `key`, rotated by a byte (RotWord), in all four columns.
    @inline(__always)
    private static func lastWordRotated(_ key: SIMD16<UInt8>) -> SIMD16<UInt8> {
        whole(bytes_crypto_tbl(key, [13, 14, 15, 12, 13, 14, 15, 12, 13, 14, 15, 12, 13, 14, 15, 12]))
    }

    /// The last word of `key` in all four columns.
    @inline(__always)
    private static func lastWord(_ key: SIMD16<UInt8>) -> SIMD16<UInt8> {
        whole(bytes_crypto_tbl(key, [12, 13, 14, 15, 12, 13, 14, 15, 12, 13, 14, 15, 12, 13, 14, 15]))
    }
    #endif

    /// Clears the key schedule with a store the optimizer keeps, and what the cipher's calls left of it on the stack
    /// (``eraseDeadStack(depth:)``): once the key is of no use any more. The cipher can't be used afterwards; copies of it
    /// aren't reached.
    public mutating func wipe() {
        secureZero(&self)
        eraseDeadStack()
    }

    /// The S-box applied to each byte of `word`, constant-time.
    ///
    /// With the AES instructions, `aese` with a zero round key on the word in all four columns: SubBytes on every
    /// byte, and ShiftRows, which moves bytes between columns, changes nothing when the columns are equal. About ten
    /// instructions a word; the arithmetic S-box below took about 600 (a 128-bit key schedule 7,269 instructions).
    @inline(__always)
    static func subWord(_ word: UInt32) -> UInt32 {
        #if HardwareCrypto && arch(arm64) && !Portable
        let columns = bitCast(SIMD4<UInt32>(repeating: word), to: SIMD16<UInt8>.self)
        return bitCast(bytes_aese(columns, .zero), to: SIMD4<UInt32>.self)[0]
        #else
        let lanes = SIMD16<UInt8>(truncatingIfNeeded: SIMD16<UInt32>(word, word >> 8, word >> 16, word >> 24, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        let substituted = AES.substitute(lanes)
        return UInt32(substituted[0]) | UInt32(substituted[1]) << 8 | UInt32(substituted[2]) << 16 | UInt32(substituted[3]) << 24
        #endif
    }

    /// `x × 2` in AES's field, GF(2⁸) modulo x⁸ + x⁴ + x³ + x + 1.
    @inline(__always)
    static func double(_ x: UInt8) -> UInt8 {
        (x &<< 1) ^ (0x1B & (0 &- (x &>> 7)))
    }

    // MARK: Encryption

    /// Encrypts one 16-byte block.
    ///
    /// - Parameter block: The plaintext block, byte 0 in lane 0.
    /// - Returns: The ciphertext block.
    public func encrypt(_ block: SIMD16<UInt8>) -> SIMD16<UInt8> { encryptOne(block) }

    /// ``encrypt(_:)``, inlined: the keys read where they are, for a cipher that's part of something larger.
    @inline(__always)
    func encryptOne(_ block: SIMD16<UInt8>) -> SIMD16<UInt8> {
        #if HardwareCrypto && arch(arm64) && !Portable
        var blocks = InlineArray<1, SIMD16<UInt8>>(repeating: block)
        encryptBlocks(&blocks)
        return blocks[0]
        #else
        var blocks = InlineArray<4, SIMD16<UInt8>>(repeating: .zero)
        blocks[0] = block
        // Unsafe: the bitsliced keys' storage, read inside the closure only; the cipher reads words 0 to 8·rounds + 7,
        // at most 119 for 14 rounds, of the 120.
        bitslicedKeys.span.withUnsafeBufferPointer { keys in
            unsafe AESBitsliced.encrypt(&blocks, keys: keys.baseAddress!, rounds: rounds)
        }
        return blocks[0]
        #endif
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// Encrypts `count` blocks at once, each round applied to all of them before the next (independent chains for
    /// the fused rounds' 3-cycle latency): short messages' counter blocks and J₀ in one pass.
    ///
    /// The round keys are read at constant indices, all fifteen once, then a `switch` on the round count: indexing
    /// the stored `InlineArray` with the loop's variable copied the whole array to the stack around every round
    /// (7 `ldp` and 7 `stp` a round, in the release object of 2026-11-28), as the batches had found.
    @inline(__always)
    func encryptBlocks<let count: Int>(_ blocks: inout InlineArray<count, SIMD16<UInt8>>) {
        let k0 = roundKeys[0], k1 = roundKeys[1], k2 = roundKeys[2], k3 = roundKeys[3], k4 = roundKeys[4]
        let k5 = roundKeys[5], k6 = roundKeys[6], k7 = roundKeys[7], k8 = roundKeys[8], k9 = roundKeys[9]
        let k10 = roundKeys[10], k11 = roundKeys[11], k12 = roundKeys[12], k13 = roundKeys[13], k14 = roundKeys[14]
        AES.round(&blocks, k0)
        AES.round(&blocks, k1)
        AES.round(&blocks, k2)
        AES.round(&blocks, k3)
        AES.round(&blocks, k4)
        AES.round(&blocks, k5)
        AES.round(&blocks, k6)
        AES.round(&blocks, k7)
        AES.round(&blocks, k8)
        switch rounds {
        case 10:
            AES.lastRound(&blocks, k9, k10)
        case 12:
            AES.round(&blocks, k9)
            AES.round(&blocks, k10)
            AES.lastRound(&blocks, k11, k12)
        default:
            AES.round(&blocks, k9)
            AES.round(&blocks, k10)
            AES.round(&blocks, k11)
            AES.round(&blocks, k12)
            AES.lastRound(&blocks, k13, k14)
        }
    }

    /// One full round (`aese` + `aesmc`) on every block.
    @inline(__always)
    static func round<let count: Int>(_ blocks: inout InlineArray<count, SIMD16<UInt8>>, _ key: SIMD16<UInt8>) {
        for index in 0..<count {
            blocks[index] = aesRound(blocks[index], key)
        }
    }

    /// The last round (`aese` without MixColumns) and the final key, on every block.
    @inline(__always)
    static func lastRound<let count: Int>(_ blocks: inout InlineArray<count, SIMD16<UInt8>>, _ key: SIMD16<UInt8>, _ last: SIMD16<UInt8>) {
        for index in 0..<count {
            blocks[index] = bytes_aese(blocks[index], key) ^ last
        }
    }
    #endif

    /// The portable cipher: SubBytes by field arithmetic on all lanes, ShiftRows as a constant shuffle,
    /// MixColumns with doublings and lane rotations.
    @usableFromInline
    package func encryptPortably(_ block: SIMD16<UInt8>) -> SIMD16<UInt8> {
        var state = block ^ roundKeys[0]
        for round in 1...rounds {
            state = AES.substitute(state)
            state = AES.shiftRows(state)
            if round < rounds { state = AES.mixColumns(state) }
            state ^= roundKeys[round]
        }
        return state
    }

    /// ShiftRows: row r (bytes r, r+4, r+8, r+12 of the column-major state) rotated left by r.
    @inline(__always)
    static func shiftRows(_ s: SIMD16<UInt8>) -> SIMD16<UInt8> {
        SIMD16(s[0], s[5], s[10], s[15], s[4], s[9], s[14], s[3], s[8], s[13], s[2], s[7], s[12], s[1], s[6], s[11])
    }

    /// MixColumns: each column times {02, 03, 01, 01} circulant, as `2a ⊕ 3b ⊕ c ⊕ d` per byte.
    @inline(__always)
    static func mixColumns(_ s: SIMD16<UInt8>) -> SIMD16<UInt8> {
        // Each byte's column neighbours: rotations by one, two, and three within each 4-byte column.
        let r1 = SIMD16(s[1], s[2], s[3], s[0], s[5], s[6], s[7], s[4], s[9], s[10], s[11], s[8], s[13], s[14], s[15], s[12])
        let r2 = SIMD16(s[2], s[3], s[0], s[1], s[6], s[7], s[4], s[5], s[10], s[11], s[8], s[9], s[14], s[15], s[12], s[13])
        let r3 = SIMD16(s[3], s[0], s[1], s[2], s[7], s[4], s[5], s[6], s[11], s[8], s[9], s[10], s[15], s[12], s[13], s[14])
        let sum = s ^ r1
        return doubled(sum) ^ r1 ^ r2 ^ r3
    }

    /// Each lane doubled in the field.
    @inline(__always)
    static func doubled(_ x: SIMD16<UInt8>) -> SIMD16<UInt8> {
        // The high bit spread to a mask (0 or 0xFF) by an arithmetic shift, without a branch or comparison.
        let high = SIMD16<UInt8>(truncatingIfNeeded: SIMD16<Int8>(truncatingIfNeeded: x) &>> 7)
        return (x &<< 1) ^ (high & 0x1B)
    }

    /// Each lane times each lane of `b` in the field, constant-time: eight shift-and-add steps on masks.
    @inline(__always)
    static func multiply(_ a: SIMD16<UInt8>, _ b: SIMD16<UInt8>) -> SIMD16<UInt8> {
        var product = SIMD16<UInt8>.zero
        var a = a
        var b = b
        for _ in 0..<8 {
            let low = SIMD16<UInt8>(truncatingIfNeeded: SIMD16<Int8>(truncatingIfNeeded: b &<< 7) &>> 7)
            product ^= a & low
            a = doubled(a)
            b &>>= 1
        }
        return product
    }

    /// SubBytes on all lanes: the inverse (x²⁵⁴, which maps 0 to 0) then the affine map, by arithmetic alone.
    static func substitute(_ x: SIMD16<UInt8>) -> SIMD16<UInt8> {
        let x2 = multiply(x, x)
        let x3 = multiply(x2, x)
        let x6 = multiply(x3, x3)
        let x12 = multiply(x6, x6)
        let x15 = multiply(x12, x3)
        let x30 = multiply(x15, x15)
        let x60 = multiply(x30, x30)
        let x120 = multiply(x60, x60)
        let x126 = multiply(x120, x6)
        let x127 = multiply(x126, x)
        let inverse = multiply(x127, x127) // x²⁵⁴
        // The affine map: b ⊕ rotl(b, 1) ⊕ rotl(b, 2) ⊕ rotl(b, 3) ⊕ rotl(b, 4) ⊕ 0x63.
        @inline(__always) func rotl(_ v: SIMD16<UInt8>, _ n: UInt8) -> SIMD16<UInt8> { (v &<< n) | (v &>> (8 &- n)) }
        return inverse ^ rotl(inverse, 1) ^ rotl(inverse, 2) ^ rotl(inverse, 3) ^ rotl(inverse, 4) ^ 0x63
    }

    // MARK: Counter mode

    /// A counter block for ``counterMode(_:into:counter:)``: its next value, and how it counts.
    public struct Counter: Sendable, BitwiseCopyable {
        /// How the block counts.
        @usableFromInline enum Layout: Sendable, BitwiseCopyable {
            /// The whole block, a 128-bit little-endian counter (WinZip).
            case littleEndian128
            /// The last four bytes, big-endian, wrapping (GCM).
            case bigEndian32
            /// The last eight bytes, big-endian, wrapping without a carry into the first eight: CommonCrypto's CTR
            /// mode (`kCCModeOptionCTR_BE`; checked: a counter at 2⁶⁴ − 1 goes to 0 with the first half unchanged),
            /// which Apple Encrypted Archives use.
            case bigEndian64
        }

        /// The next counter block, in memory order.
        @export(implementation) var block: SIMD2<UInt64>
        @export(implementation) let layout: Layout
        /// Keystream bytes made but not yet used, from a call that ended mid-block.
        @export(implementation) var pending = SIMD16<UInt8>.zero
        @export(implementation) var pendingCount = 0

        /// A 128-bit little-endian counter starting at `value`: WinZip AES's (which starts at 1).
        ///
        /// - Parameter value: The first counter value.
        @inlinable
        public init(littleEndianFrom value: UInt64) {
            block = SIMD2(value.littleEndian, 0)
            layout = .littleEndian128
        }

        /// A block whose last four bytes count big-endian, wrapping: GCM's (`J0 + 1` onward).
        ///
        /// - Parameter block: The first counter block, 16 bytes.
        /// - Precondition: `block` is 16 bytes.
        @inlinable
        public init(bigEndian32BitCounterIn block: RawSpan) {
            precondition(block.byteCount == 16, "A counter block is 16 bytes")
            self.block = SIMD2(block.load(fromByteOffset: 0, as: UInt64.self), block.load(fromByteOffset: 8, as: UInt64.self))
            layout = .bigEndian32
        }

        /// GCM's counter from J₀ (in memory order): J₀ + 1 onward.
        @inlinable
        package init(gcmJ0 j0: SIMD2<UInt64>) {
            block = j0
            layout = .bigEndian32
            _ = next()
        }

        /// A block whose last eight bytes count big-endian, wrapping without a carry into the first eight:
        /// CommonCrypto's CTR mode (`kCCModeOptionCTR_BE`), which Apple Encrypted Archives use from an IV their key
        /// derivation gives.
        ///
        /// - Parameter block: The first counter block, 16 bytes.
        /// - Precondition: `block` is 16 bytes.
        @inlinable
        public init(bigEndian64BitCounterIn block: RawSpan) {
            precondition(block.byteCount == 16, "A counter block is 16 bytes")
            self.block = SIMD2(block.load(fromByteOffset: 0, as: UInt64.self), block.load(fromByteOffset: 8, as: UInt64.self))
            layout = .bigEndian64
        }

        /// Moves the counter `blocks` blocks on, as `blocks` calls to ``next()`` would (each layout's wrapping): where
        /// a lane's chunk of a message starts. Only between whole blocks (no keystream pending).
        @inlinable
        package mutating func advance(by blocks: UInt64) {
            precondition(pendingCount == 0, "A counter advanced mid-block")
            switch layout {
            case .littleEndian128:
                let (low, carry) = UInt64(littleEndian: block[0]).addingReportingOverflow(blocks)
                block[0] = low.littleEndian
                if carry { block[1] = (UInt64(littleEndian: block[1]) &+ 1).littleEndian }
            case .bigEndian32:
                let word = UInt32(bigEndian: UInt32(truncatingIfNeeded: block[1] &>> 32)) &+ UInt32(truncatingIfNeeded: blocks)
                block[1] = block[1] & 0xFFFF_FFFF | UInt64(word.bigEndian) &<< 32
            case .bigEndian64:
                block[1] = (UInt64(bigEndian: block[1]) &+ blocks).bigEndian
            }
        }

        #if HardwareCrypto && arch(arm64) && !Portable
        /// The next eight blocks, as eight calls to ``next()`` give them, in vectors.
        @inline(__always)
        mutating func nextGroup() -> BlockGroup {
            let bytes = bitCast(block, to: SIMD16<UInt8>.self)
            switch layout {
            case .bigEndian32:
                // The words in native order, so the last is the counter, which wraps by itself.
                let native = bytes_rev32(bytes)
                let (n, next) = BlockGroup.counts(native, SIMD4(0, 0, 0, 1), SIMD4(0, 0, 0, 2), SIMD4(0, 0, 0, 4)) { $0 &+ $1 }
                block = bitCast(bytes_rev32_words(next), to: SIMD2<UInt64>.self)
                return BlockGroup(
                    b0: bytes, b1: bytes_rev32_words(n[1]), b2: bytes_rev32_words(n[2]), b3: bytes_rev32_words(n[3]),
                    b4: bytes_rev32_words(n[4]), b5: bytes_rev32_words(n[5]), b6: bytes_rev32_words(n[6]), b7: bytes_rev32_words(n[7])
                )
            case .bigEndian64:
                // Both halves byte-swapped, so the second is the counter.
                let native = bytes_rev64_words(bytes)
                let (n, next) = BlockGroup.counts(native, SIMD2(0, 1), SIMD2(0, 2), SIMD2(0, 4)) { $0 &+ $1 }
                @inline(__always) func inOrder(_ words: SIMD2<UInt64>) -> SIMD16<UInt8> { bytes_rev64(bitCast(words, to: SIMD16<UInt8>.self)) }
                block = bitCast(inOrder(next), to: SIMD2<UInt64>.self)
                return BlockGroup(
                    b0: bytes, b1: inOrder(n[1]), b2: inOrder(n[2]), b3: inOrder(n[3]), b4: inOrder(n[4]), b5: inOrder(n[5]), b6: inOrder(n[6]),
                    b7: inOrder(n[7])
                )
            case .littleEndian128:
                let native = block
                guard native[0] <= UInt64.max &- 8 else {
                    // A carry into the high word: block by block.
                    return BlockGroup { next() }
                }
                let (n, next) = BlockGroup.counts(native, SIMD2(1, 0), SIMD2(2, 0), SIMD2(4, 0)) { $0 &+ $1 }
                block = next
                @inline(__always) func bytes(_ words: SIMD2<UInt64>) -> SIMD16<UInt8> { bitCast(words, to: SIMD16<UInt8>.self) }
                return BlockGroup(
                    b0: bytes(native), b1: bytes(n[1]), b2: bytes(n[2]), b3: bytes(n[3]), b4: bytes(n[4]), b5: bytes(n[5]), b6: bytes(n[6]),
                    b7: bytes(n[7])
                )
            }
        }
        #endif

        /// The current block as bytes, then advances by one.
        @inlinable @inline(__always)
        package mutating func next() -> SIMD16<UInt8> {
            let current = bitCast(block, to: SIMD16<UInt8>.self)
            switch layout {
            case .littleEndian128:
                let low = UInt64(littleEndian: block[0]) &+ 1
                block[0] = low.littleEndian
                if low == 0 { block[1] = (UInt64(littleEndian: block[1]) &+ 1).littleEndian }
            case .bigEndian32:
                // The last four bytes: the high 32 bits of the second word, big-endian.
                let word = UInt32(bigEndian: UInt32(truncatingIfNeeded: block[1] &>> 32)) &+ 1
                block[1] = block[1] & 0xFFFF_FFFF | UInt64(word.bigEndian) &<< 32
            case .bigEndian64:
                // The second word, big-endian, wrapping.
                block[1] = (UInt64(bigEndian: block[1]) &+ 1).bigEndian
            }
            return current
        }
    }

    // The two `counterMode` entry points are not inlinable: measured, per-key or per-message work. (Inlinable over
    // an `@usableFromInline` body, a 1 KiB call changed by −2.5 instructions of 1,853: CryptoComparison/RESULTS.md,
    // 2026-12-21.)

    /// XORs `input` with the keystream from `counter` into `output`: counter-mode encryption and decryption
    /// (the same operation). The counter advances past the blocks used; a call that ends mid-block keeps the
    /// rest of that block's keystream for the next call, so a stream can be processed in pieces of any size.
    ///
    /// - Parameters:
    ///   - input: The bytes to encrypt or decrypt.
    ///   - output: Where the result goes, at least as long as `input` (it may be `input`'s own memory, read
    ///     through another span, only if they coincide exactly: each block is read before it's written).
    ///   - counter: The counter, advanced.
    /// - Precondition: `output` holds at least `input.byteCount` bytes.
    public func counterMode(_ input: RawSpan, into output: inout MutableRawSpan, counter: inout Counter) {
        precondition(output.byteCount >= input.byteCount, "The output is shorter than the input")
        // Unsafe: raw pointers for the loads and stores. Safe: every access is within `input.byteCount` bytes of
        // both (the output is at least as long, checked above), and the pointers don't outlive the closures.
        // (Checked, the 16 loads and stores per eight blocks were 27 compares and 24 branches of 400 instructions.)
        input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { target in
                unsafe counterMode(source.baseAddress, target.baseAddress, count: source.count, counter: &counter)
            }
        }
    }

    /// Encrypts or decrypts `bytes` in place with the keystream from `counter`, as
    /// ``counterMode(_:into:counter:)``.
    ///
    /// - Parameters:
    ///   - bytes: The bytes, replaced by the result.
    ///   - counter: The counter, advanced.
    public func counterMode(_ bytes: inout MutableRawSpan, counter: inout Counter) {
        // Unsafe: one raw buffer read and written in place. Safe: each block is loaded before it's stored, within
        // the buffer, and the pointer doesn't outlive the closure.
        bytes.withUnsafeMutableBytes { buffer in
            unsafe counterMode(UnsafeRawPointer(buffer.baseAddress), buffer.baseAddress, count: buffer.count, counter: &counter)
        }
    }

    /// Counter mode over `count` bytes of raw memory; `source` and `target` may be the same.
    ///
    /// Safety: the caller guarantees `count` readable bytes at `source` and `count` writable bytes at `target` for the
    /// call (a nil pointer does nothing), and that the two either coincide exactly or don't overlap (each
    /// block is loaded before it's stored, so in place is safe; a partial overlap would read bytes already written).
    /// Everything this calls is held to offsets under `count`: whole blocks while 16 bytes remain, then one partial
    /// block of the bytes left.
    @unsafe
    func counterMode(_ source: UnsafeRawPointer?, _ target: UnsafeMutableRawPointer?, count: Int, counter: inout Counter) {
        guard count > 0, let source = unsafe source, let target = unsafe target else { return }
        var offset = 0
        // Unsafe (throughout): the caller's `count` bytes at `source` and `target` (see the callers); every access
        // below is at an offset under `count`: a whole 16-byte block that fits, or a partial block's loads and stores
        // within the bytes left (`xorPartialBlock`).
        // Finish the keystream block a previous call started (out of line: only streams in pieces get here).
        if counter.pendingCount > 0 {
            offset = unsafe Self.finishPending(source, target, count: count, counter: &counter)
        }
        #if HardwareCrypto && arch(arm64) && !Portable
        // Unsafe: the same buffers, 192 bytes at a time while that many remain, then 128, then the rest in one pass.
        if count &- offset >= 192 { offset = unsafe counterModeBatches12(source, target, count: count, counter: &counter, from: offset) }
        if count &- offset >= 128 { offset = unsafe counterModeBatches(source, target, count: count, counter: &counter, from: offset) }
        unsafe counterModeTail(source, target, count: count, counter: &counter, from: offset)
        #else
        // Four blocks at a time through the bitsliced cipher. Unsafe: its keys' storage, read inside the closure only
        // (words 0 to 8·rounds + 7, at most 119 of the 120), and the caller's buffers, 64 bytes from `offset` while
        // that many remain.
        if count &- offset >= 64 {
            offset = bitslicedKeys.span.withUnsafeBufferPointer { keys in
                var offset = offset
                while count &- offset >= 64 {
                    var blocks = InlineArray<4, SIMD16<UInt8>>(repeating: .zero)
                    for index in 0..<4 {
                        blocks[index] = counter.next()
                    }
                    unsafe AESBitsliced.encrypt(&blocks, keys: keys.baseAddress!, rounds: rounds)
                    for index in 0..<4 {
                        let at = offset &+ 16 &* index
                        let block = unsafe source.loadUnaligned(fromByteOffset: at, as: SIMD16<UInt8>.self) ^ blocks[index]
                        unsafe target.storeBytes(of: block, toByteOffset: at, as: SIMD16<UInt8>.self)
                    }
                    offset &+= 64
                }
                return offset
            }
        }
        while count &- offset >= 16 {
            let stream = encrypt(counter.next())
            let block = unsafe source.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self) ^ stream
            unsafe target.storeBytes(of: block, toByteOffset: offset, as: SIMD16<UInt8>.self)
            offset &+= 16
        }
        if offset < count {
            // A partial block: use what's needed, keep the rest.
            let stream = encrypt(counter.next())
            let used = count &- offset
            unsafe xorPartialBlock(source + offset, target + offset, count: used, stream)
            counter.pending = stream
            counter.pendingCount = 16 &- used
        }
        #endif
    }

    /// XORs the first bytes of `count` (at least 1) with the keystream `counter` has pending, as many as both have:
    /// its unused bytes (the last `pendingCount`) shifted down to the start, then one partial block. Returns how many.
    ///
    /// Safety: `count` (at least 1) bytes readable at `source` and writable at `target`, as for
    /// ``counterMode(_:_:count:counter:)``; `counter.pendingCount` is 1…15, so at most `min(pendingCount, count)`
    /// bytes are touched.
    @unsafe @inline(never)
    static func finishPending(_ source: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, count: Int, counter: inout Counter) -> Int {
        let take = min(counter.pendingCount, count)
        let shift = UInt128(truncatingIfNeeded: 8 &* (16 &- counter.pendingCount))
        let stream = UInt128(littleEndian: bitCast(counter.pending, to: UInt128.self)) &>> shift
        // Unsafe: the caller's first `count` bytes at each pointer; `take` (1…15) of them.
        unsafe xorPartialBlock(source, target, count: take, bitCast(stream.littleEndian, to: SIMD16<UInt8>.self))
        counter.pendingCount &-= take
        return take
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// Counter mode from `start` to `count`, after the batches, which leave under 128 bytes (`counterModeBatches`
    /// runs while 128 remain): the rest in one pass of 1, 2, 4, or 8 blocks, the smallest that holds it, its blocks independent
    /// chains. The counter advances once per block used; a partial last block keeps its unused keystream as `pending`.
    ///
    /// Safety: `count` bytes at `source` and `target` as for ``counterMode(_:_:count:counter:)``, and `start` at most
    /// `count`. Only the `count - start` (under 128, checked) bytes from `start` are touched; for the partial block
    /// only the last `used` of them.
    @unsafe
    func counterModeTail(_ source: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, count: Int, counter: inout Counter, from start: Int) {
        let left = count &- start
        // A pass holds at most 128 bytes: more left would be dropped, not encrypted.
        precondition(left < 128, "Counter mode's batches left 128 bytes or more")
        guard left > 0 else { return }
        let blocks = (left &+ 15) &>> 4
        // Unsafe (each call): the caller's `left` bytes from `start`, which take at most the pass's blocks.
        let source = unsafe source + start, target = unsafe target + start
        if blocks == 1 {
            unsafe finishTail([counter.next()], source, target, left, &counter)
            return
        }
        // Eight counter blocks, those past `blocks` never used, and the counter moved past the ones that are.
        var ahead = counter
        let group = ahead.nextGroup()
        counter.advance(by: UInt64(truncatingIfNeeded: blocks))
        if blocks == 2 {
            unsafe finishTail([group.b0, group.b1], source, target, left, &counter)
        } else if blocks <= 4 {
            unsafe finishTail([group.b0, group.b1, group.b2, group.b3], source, target, left, &counter)
        } else {
            unsafe finishTail([group.b0, group.b1, group.b2, group.b3, group.b4, group.b5, group.b6, group.b7], source, target, left, &counter)
        }
    }

    /// Encrypts `pass`, counter blocks, and XORs the `left` bytes at `source` with them into `target`; what a partial last block
    /// leaves goes to `counter`.
    ///
    /// Safety: `left` bytes readable at `source` and writable at `target`, and at most `lanes` blocks of them.
    @unsafe @inline(__always)
    func finishTail<let lanes: Int>(
        _ counters: InlineArray<lanes, SIMD16<UInt8>>, _ source: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, _ left: Int,
        _ counter: inout Counter
    ) {
        var stream = counters
        encryptBlocks(&stream)
        let whole = left &>> 4, used = left & 15
        for index in 0..<lanes {
            if index < whole {
                // Unsafe: block `index` of the caller's bytes. Safe: `index` is under `whole`.
                let block = unsafe source.loadUnaligned(fromByteOffset: 16 &* index, as: SIMD16<UInt8>.self) ^ stream[index]
                unsafe target.storeBytes(of: block, toByteOffset: 16 &* index, as: SIMD16<UInt8>.self)
            } else if used > 0 {
                // A partial last block: use what's needed, keep the rest.
                // Unsafe: the last `used` of the caller's bytes.
                unsafe xorPartialBlock(source + 16 &* index, target + 16 &* index, count: used, stream[index])
                counter.pending = stream[index]
                counter.pendingCount = 16 &- used
                return
            } else {
                return
            }
        }
    }
    #endif

    #if HardwareCrypto && arch(arm64) && !Portable
    /// Counter mode 12 blocks at a time from `start`, while 192 bytes remain; returns where it stopped (the 8-block
    /// kernel and one pass of the rest finish).
    ///
    /// Twelve chains fill four vector units (a fused `aese`/`aesmc` round has 3 cycles of latency), and with AES-256's 15 keys, two counts,
    /// and the next block they leave two registers, so nothing is reloaded from the stack. (Sixteen blocks must reload keys. On an M1 Max they
    /// took 9% fewer cycles for 1 MB with AES-128, and as many with AES-256.)
    /// Each key size and end of the block the counter is at gets its own straight-line loop (the body inlined with constants): the
    /// last two keys are then the real registers.
    ///
    /// Safety: `count` bytes readable at `input` and writable at `output` (coinciding or apart), and `start` at most
    /// `count`. Each batch's 192 bytes are touched only while `count - offset >= 192`, so nothing past `count` is.
    @unsafe @inline(never)
    func counterModeBatches12(
        _ input: UnsafeRawPointer, _ output: UnsafeMutableRawPointer, count: Int, counter: inout Counter, from start: Int
    ) -> Int {
        guard count &- start >= 192 else { return start }
        // Unsafe (each call): the caller's buffers, as `batches12` says.
        switch (rounds, counter.layout) {
        case (10, .littleEndian128): return unsafe batches12(input, output, count, &counter, start, rounds: 10, countsFirst: true)
        case (10, _): return unsafe batches12(input, output, count, &counter, start, rounds: 10, countsFirst: false)
        case (12, .littleEndian128): return unsafe batches12(input, output, count, &counter, start, rounds: 12, countsFirst: true)
        case (12, _): return unsafe batches12(input, output, count, &counter, start, rounds: 12, countsFirst: false)
        case (_, .littleEndian128): return unsafe batches12(input, output, count, &counter, start, rounds: 14, countsFirst: true)
        default: return unsafe batches12(input, output, count, &counter, start, rounds: 14, countsFirst: false)
        }
    }

    /// ``counterModeBatches12(_:_:count:counter:from:)``'s loop for one key size, and a counter whose lowest byte is the block's first or its
    /// last (constants where it's inlined). While that byte doesn't wrap, a counter block is the one before it and one byte addition, in every
    /// layout; the one batch in 21 where it does is counted by `Counter.next`, as the layout says. (The counter is public: branching on it is
    /// fine.)
    ///
    /// Safety: as ``counterModeBatches12(_:_:count:counter:from:)``'s, which it inherits: `count` bytes at `input` and
    /// `output`, `start` at most `count`, and loads and stores only while 192 bytes remain past `offset`.
    @unsafe @inline(__always)
    func batches12(
        _ input: UnsafeRawPointer, _ output: UnsafeMutableRawPointer, _ count: Int, _ counter: inout Counter, _ start: Int,
        rounds: Int, countsFirst: Bool
    ) -> Int {
        var offset = start
        let keys = roundKeys
        let k0 = keys[0], k1 = keys[1], k2 = keys[2], k3 = keys[3], k4 = keys[4], k5 = keys[5], k6 = keys[6], k7 = keys[7]
        let k8 = keys[8], k9 = keys[9], k10 = keys[10], k11 = keys[11], k12 = keys[12], k13 = keys[13], k14 = keys[14]
        let (lastKey, finalKey) = rounds == 10 ? (k9, k10) : rounds == 12 ? (k11, k12) : (k13, k14)
        let one = BlockGroup.count(1, first: countsFirst), two = BlockGroup.count(2, first: countsFirst)
        let four = BlockGroup.count(4, first: countsFirst), eight = BlockGroup.count(8, first: countsFirst)
        // A sum kept in a register: LLVM otherwise makes a constant for each of the eleven counts, more than there are registers for.
        @inline(__always) func sum(_ a: SIMD16<UInt8>, _ b: SIMD16<UInt8>) -> SIMD16<UInt8> {
            bitCast(bytes_in_register(bitCast(a &+ b, to: SIMD2<UInt64>.self)), to: SIMD16<UInt8>.self)
        }
        var block = bitCast(counter.block, to: SIMD16<UInt8>.self)
        var lowest = countsFirst ? block[0] : block[15]
        while count &- offset >= 192 {
            var group: BlockGroup
            var b8, b9, b10, b11: SIMD16<UInt8>
            if lowest <= 243 {
                // Short chains, so that no block waits long for its count: AES-256's keys leave registers for two constants, the others' for four.
                let b1 = sum(block, one)
                let b2 = rounds == 14 ? sum(b1, one) : sum(block, two), b3 = rounds == 14 ? sum(b2, one) : sum(b1, two)
                let b4 = sum(block, four), b5 = sum(b1, four), b6 = sum(b2, four), b7 = sum(b3, four)
                group = BlockGroup(b0: block, b1: b1, b2: b2, b3: b3, b4: b4, b5: b5, b6: b6, b7: b7)
                b8 = rounds == 14 ? sum(b4, four) : sum(block, eight)
                b9 = rounds == 14 ? sum(b5, four) : sum(b1, eight)
                b10 = rounds == 14 ? sum(b6, four) : sum(b2, eight)
                b11 = rounds == 14 ? sum(b7, four) : sum(b3, eight)
                block = rounds == 14 ? sum(b8, four) : sum(b4, eight)
            } else {
                counter.block = bitCast(block, to: SIMD2<UInt64>.self)
                group = BlockGroup { counter.next() }
                b8 = counter.next()
                b9 = counter.next()
                b10 = counter.next()
                b11 = counter.next()
                block = bitCast(counter.block, to: SIMD16<UInt8>.self)
            }
            lowest &+= 12
            AES.round12(&group, &b8, &b9, &b10, &b11, k0)
            AES.round12(&group, &b8, &b9, &b10, &b11, k1)
            AES.round12(&group, &b8, &b9, &b10, &b11, k2)
            AES.round12(&group, &b8, &b9, &b10, &b11, k3)
            AES.round12(&group, &b8, &b9, &b10, &b11, k4)
            AES.round12(&group, &b8, &b9, &b10, &b11, k5)
            AES.round12(&group, &b8, &b9, &b10, &b11, k6)
            AES.round12(&group, &b8, &b9, &b10, &b11, k7)
            AES.round12(&group, &b8, &b9, &b10, &b11, k8)
            if rounds >= 12 {
                AES.round12(&group, &b8, &b9, &b10, &b11, k9)
                AES.round12(&group, &b8, &b9, &b10, &b11, k10)
            }
            if rounds == 14 {
                AES.round12(&group, &b8, &b9, &b10, &b11, k11)
                AES.round12(&group, &b8, &b9, &b10, &b11, k12)
            }
            // Unsafe: unchecked loads and stores. Safe: `offset + 192 <= count` (the loop's condition).
            let source = unsafe input + offset, target = unsafe output + offset
            unsafe group.finish(lastKey, finalKey, source, target)
            unsafe AES.finish(b8, lastKey, finalKey, source + 128, target + 128)
            unsafe AES.finish(b9, lastKey, finalKey, source + 144, target + 144)
            unsafe AES.finish(b10, lastKey, finalKey, source + 160, target + 160)
            unsafe AES.finish(b11, lastKey, finalKey, source + 176, target + 176)
            offset &+= 192
        }
        counter.block = bitCast(block, to: SIMD2<UInt64>.self)
        return offset
    }

    /// One middle round on twelve blocks, before any of the next (a block may run one round ahead of another): LLVM otherwise puts all
    /// of one block's rounds in a row, and the core sees too few blocks at once to fill its units.
    @inline(__always)
    static func round12(
        _ group: inout BlockGroup, _ b8: inout SIMD16<UInt8>, _ b9: inout SIMD16<UInt8>, _ b10: inout SIMD16<UInt8>,
        _ b11: inout SIMD16<UInt8>, _ key: SIMD16<UInt8>
    ) {
        AES.round8(&group.b0, &group.b1, &group.b2, &group.b3, &group.b4, &group.b5, &group.b6, &group.b7, key)
        b8 = aesRound(b8, key); b9 = aesRound(b9, key); b10 = aesRound(b10, key); b11 = aesRound(b11, key)
        // An assembly statement takes at most 15 values in and out: two, tied by the blocks both have.
        // Unsafe (both): pointers to the parameters. Safe: they only name an empty statement's operands, during the call.
        unsafe bytes_in_order8(&group.b0, &group.b1, &group.b2, &group.b3, &group.b4, &group.b5, &group.b6, &group.b7)
        unsafe bytes_in_order8(&group.b4, &group.b5, &group.b6, &group.b7, &b8, &b9, &b10, &b11)
    }

    /// Eight blocks on their way through the rounds.
    struct BlockGroup {
        /// `start` and the seven counts after it, and the eighth: sums of three constants, which a loop can keep in registers beside the
        /// round keys (seven, one a block, left AES-256's loop two reloads from the stack).
        @inline(__always)
        static func counts<Words>(_ start: Words, _ one: Words, _ two: Words, _ four: Words, _ sum: (Words, Words) -> Words) -> (InlineArray<8, Words>, Words) {
            let second = sum(start, two), fourth = sum(start, four)
            let sixth = sum(fourth, two)
            return ([start, sum(start, one), second, sum(second, one), fourth, sum(fourth, one), sixth, sum(sixth, one)], sum(fourth, four))
        }

        var b0: SIMD16<UInt8>, b1: SIMD16<UInt8>, b2: SIMD16<UInt8>, b3: SIMD16<UInt8>
        var b4: SIMD16<UInt8>, b5: SIMD16<UInt8>, b6: SIMD16<UInt8>, b7: SIMD16<UInt8>

        @inline(__always)
        init(
            b0: SIMD16<UInt8>, b1: SIMD16<UInt8>, b2: SIMD16<UInt8>, b3: SIMD16<UInt8>, b4: SIMD16<UInt8>, b5: SIMD16<UInt8>,
            b6: SIMD16<UInt8>, b7: SIMD16<UInt8>
        ) {
            (self.b0, self.b1, self.b2, self.b3) = (b0, b1, b2, b3)
            (self.b4, self.b5, self.b6, self.b7) = (b4, b5, b6, b7)
        }

        /// `block` with `start` to `start` + 7 added to its lowest byte, which mustn't wrap.
        @inline(__always)
        init(_ block: SIMD16<UInt8>, plus start: UInt8, countsFirst: Bool) {
            b0 = start == 0 ? block : block &+ Self.count(start, first: countsFirst)
            b1 = block &+ Self.count(start &+ 1, first: countsFirst)
            b2 = block &+ Self.count(start &+ 2, first: countsFirst)
            b3 = block &+ Self.count(start &+ 3, first: countsFirst)
            b4 = block &+ Self.count(start &+ 4, first: countsFirst)
            b5 = block &+ Self.count(start &+ 5, first: countsFirst)
            b6 = block &+ Self.count(start &+ 6, first: countsFirst)
            b7 = block &+ Self.count(start &+ 7, first: countsFirst)
        }

        /// Blocks counted by `next()`.
        @inline(__always)
        init(countedBy next: () -> SIMD16<UInt8>) {
            b0 = next(); b1 = next(); b2 = next(); b3 = next(); b4 = next(); b5 = next(); b6 = next(); b7 = next()
        }

        /// `value` in the first or the last byte.
        @inline(__always)
        static func count(_ value: UInt8, first: Bool) -> SIMD16<UInt8> {
            first ? SIMD16(value, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0) : SIMD16(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value)
        }

        /// The last round, and the 128 bytes at `input` XORed with it into `output`.
        ///
        /// Safety: 128 readable bytes at `input` and 128 writable at `output`: the same ones, or none in common.
        @unsafe @inline(__always)
        func finish(_ lastKey: SIMD16<UInt8>, _ finalKey: SIMD16<UInt8>, _ input: UnsafeRawPointer, _ output: UnsafeMutableRawPointer) {
            // Unsafe (each call): 16 of the caller's 128 bytes.
            unsafe AES.finish(b0, lastKey, finalKey, input, output)
            unsafe AES.finish(b1, lastKey, finalKey, input + 16, output + 16)
            unsafe AES.finish(b2, lastKey, finalKey, input + 32, output + 32)
            unsafe AES.finish(b3, lastKey, finalKey, input + 48, output + 48)
            unsafe AES.finish(b4, lastKey, finalKey, input + 64, output + 64)
            unsafe AES.finish(b5, lastKey, finalKey, input + 80, output + 80)
            unsafe AES.finish(b6, lastKey, finalKey, input + 96, output + 96)
            unsafe AES.finish(b7, lastKey, finalKey, input + 112, output + 112)
        }
    }

    /// Counter mode eight blocks at a time from `start`, while 128 bytes remain; returns where it stopped.
    ///
    /// Eight independent `aese`/`aesmc` chains keep the AES units' pipelines full. The round keys are copied
    /// into locals and the rounds written out, so keys and states stay in vector registers (8 states and 15 keys
    /// of 32), and each counter block is one vector add from the batch's first: in a loop over `rounds` with
    /// keys read from the schedule, the states went to the stack every round, 7.5x slower than CommonCrypto.
    ///
    /// Safety: `count` bytes readable at `input` and writable at `output` (coinciding or apart), and `start` at most
    /// `count`. Each batch's 128 bytes are touched only while `count - offset >= 128`, so nothing past `count` is.
    @unsafe @inline(never)
    func counterModeBatches(
        _ input: UnsafeRawPointer, _ output: UnsafeMutableRawPointer, count: Int, counter: inout Counter, from start: Int
    ) -> Int {
        var offset = start
        let keys = roundKeys
        let k0 = keys[0], k1 = keys[1], k2 = keys[2], k3 = keys[3], k4 = keys[4], k5 = keys[5], k6 = keys[6], k7 = keys[7]
        let k8 = keys[8], k9 = keys[9], k10 = keys[10], k11 = keys[11], k12 = keys[12], k13 = keys[13], k14 = keys[14]
        let rounds = rounds
        while count &- offset >= 128 {
            var b0, b1, b2, b3, b4, b5, b6, b7: SIMD16<UInt8>
            switch counter.layout {
            case .bigEndian64:
                // The second word counts, wrapping; each block is the first word and a byte-swapped sum (one `rev`).
                let low = UInt64(bigEndian: counter.block[1])
                let high = counter.block[0]
                b0 = bitCast(SIMD2(high, low.bigEndian), to: SIMD16<UInt8>.self)
                b1 = bitCast(SIMD2(high, (low &+ 1).bigEndian), to: SIMD16<UInt8>.self)
                b2 = bitCast(SIMD2(high, (low &+ 2).bigEndian), to: SIMD16<UInt8>.self)
                b3 = bitCast(SIMD2(high, (low &+ 3).bigEndian), to: SIMD16<UInt8>.self)
                b4 = bitCast(SIMD2(high, (low &+ 4).bigEndian), to: SIMD16<UInt8>.self)
                b5 = bitCast(SIMD2(high, (low &+ 5).bigEndian), to: SIMD16<UInt8>.self)
                b6 = bitCast(SIMD2(high, (low &+ 6).bigEndian), to: SIMD16<UInt8>.self)
                b7 = bitCast(SIMD2(high, (low &+ 7).bigEndian), to: SIMD16<UInt8>.self)
                counter.block[1] = (low &+ 8).bigEndian
            case .littleEndian128:
                let low = UInt64(littleEndian: counter.block[0])
                if low <= UInt64.max &- 8 {
                    // The 128-bit little-endian counter as two native words (arm64 is little-endian).
                    let base = SIMD2(low, UInt64(littleEndian: counter.block[1]))
                    b0 = bitCast(base, to: SIMD16<UInt8>.self)
                    b1 = bitCast(base &+ SIMD2(1, 0), to: SIMD16<UInt8>.self)
                    b2 = bitCast(base &+ SIMD2(2, 0), to: SIMD16<UInt8>.self)
                    b3 = bitCast(base &+ SIMD2(3, 0), to: SIMD16<UInt8>.self)
                    b4 = bitCast(base &+ SIMD2(4, 0), to: SIMD16<UInt8>.self)
                    b5 = bitCast(base &+ SIMD2(5, 0), to: SIMD16<UInt8>.self)
                    b6 = bitCast(base &+ SIMD2(6, 0), to: SIMD16<UInt8>.self)
                    b7 = bitCast(base &+ SIMD2(7, 0), to: SIMD16<UInt8>.self)
                    counter.block[0] = (low &+ 8).littleEndian
                } else {
                    // A carry into the high word within the batch: block by block.
                    b0 = counter.next(); b1 = counter.next(); b2 = counter.next(); b3 = counter.next()
                    b4 = counter.next(); b5 = counter.next(); b6 = counter.next(); b7 = counter.next()
                }
            case .bigEndian32:
                // GCM's: the block's words byte-swapped to native, so the last is the counter; add, swap back.
                let native = bytes_rev32(bitCast(counter.block, to: SIMD16<UInt8>.self))
                b0 = bytes_rev32_words(native)
                b1 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 1))
                b2 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 2))
                b3 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 3))
                b4 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 4))
                b5 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 5))
                b6 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 6))
                b7 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 7))
                counter.block = bitCast(bytes_rev32_words(native &+ SIMD4(0, 0, 0, 8)), to: SIMD2<UInt64>.self)
            }
            var group = BlockGroup(b0: b0, b1: b1, b2: b2, b3: b3, b4: b4, b5: b5, b6: b6, b7: b7)
            AES.round8(&group, k0)
            AES.round8(&group, k1)
            AES.round8(&group, k2)
            AES.round8(&group, k3)
            AES.round8(&group, k4)
            AES.round8(&group, k5)
            AES.round8(&group, k6)
            AES.round8(&group, k7)
            AES.round8(&group, k8)
            let lastKey: SIMD16<UInt8>, finalKey: SIMD16<UInt8>
            switch rounds {
            case 10:
                (lastKey, finalKey) = (k9, k10)
            case 12:
                AES.round8(&group, k9)
                AES.round8(&group, k10)
                (lastKey, finalKey) = (k11, k12)
            default:
                AES.round8(&group, k9)
                AES.round8(&group, k10)
                AES.round8(&group, k11)
                AES.round8(&group, k12)
                (lastKey, finalKey) = (k13, k14)
            }
            // Unsafe: unchecked loads and stores. Safe: `offset + 128 <= count` (the loop's condition).
            let source = unsafe input + offset, target = unsafe output + offset
            unsafe group.finish(lastKey, finalKey, source, target)
            offset &+= 128
        }
        return offset
    }

    /// One middle round on a group, before any of its next.
    @inline(__always)
    static func round8(_ group: inout BlockGroup, _ key: SIMD16<UInt8>) {
        AES.round8(&group.b0, &group.b1, &group.b2, &group.b3, &group.b4, &group.b5, &group.b6, &group.b7, key)
        // Unsafe: a one-instruction-free C wrapper on this function's own values. Safe: it only says that they're in registers here.
        unsafe bytes_in_order8(&group.b0, &group.b1, &group.b2, &group.b3, &group.b4, &group.b5, &group.b6, &group.b7)
    }

    /// One middle round on eight blocks.
    @inline(__always)
    static func round8(
        _ b0: inout SIMD16<UInt8>, _ b1: inout SIMD16<UInt8>, _ b2: inout SIMD16<UInt8>, _ b3: inout SIMD16<UInt8>,
        _ b4: inout SIMD16<UInt8>, _ b5: inout SIMD16<UInt8>, _ b6: inout SIMD16<UInt8>, _ b7: inout SIMD16<UInt8>,
        _ key: SIMD16<UInt8>
    ) {
        b0 = aesRound(b0, key); b1 = aesRound(b1, key); b2 = aesRound(b2, key); b3 = aesRound(b3, key)
        b4 = aesRound(b4, key); b5 = aesRound(b5, key); b6 = aesRound(b6, key); b7 = aesRound(b7, key)
    }

    /// The last round on one block, XORed with the 16 bytes at `input` into `output`.
    ///
    /// Safety: 16 bytes readable at `input` and 16 writable at `output`, no alignment needed; they may be the same
    /// 16 bytes (the load comes first), but not partly overlap.
    @unsafe @inline(__always)
    static func finish(
        _ state: SIMD16<UInt8>, _ lastKey: SIMD16<UInt8>, _ finalKey: SIMD16<UInt8>,
        _ input: UnsafeRawPointer, _ output: UnsafeMutableRawPointer
    ) {
        // Unsafe: an unchecked 16-byte load and store. Safe: callers pass a block within their buffers (`input` may
        // be `output`: the load comes first).
        let block = unsafe input.loadUnaligned(as: SIMD16<UInt8>.self) ^ bytes_aese(state, lastKey) ^ finalKey
        unsafe output.storeBytes(of: block, as: SIMD16<UInt8>.self)
    }
    #endif
}
