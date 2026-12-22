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
public struct AES: Sendable {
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
    public func encrypt(_ block: SIMD16<UInt8>) -> SIMD16<UInt8> {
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
    /// (7 `ldp` and 7 `stp` a round, in the release object of 2026-11-28), as `batches12` had found.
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
    public struct Counter: Sendable {
        /// How the block counts.
        @usableFromInline enum Layout: Sendable {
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

        /// The current block as bytes, then advances by one.
        @inlinable @inline(__always)
        mutating func next() -> SIMD16<UInt8> {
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
        offset = unsafe counterModeBatches12(source, target, count: count, counter: &counter, from: offset)
        offset = unsafe counterModeBatches(source, target, count: count, counter: &counter, from: offset)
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
    /// runs while 128 remain, and handles a little-endian counter's carry itself): the rest in one pass of 1, 2, 4,
    /// or 8 blocks, the smallest that holds it, its blocks independent chains. The counter advances once per block
    /// used; a partial last block keeps its unused keystream as `pending`. (One block at a time, the 64 bytes a
    /// kilobyte leaves after the 12-block batches cost four passes, each a block's full latency.)
    ///
    /// Safety: `count` bytes at `source` and `target` as for ``counterMode(_:_:count:counter:)``, and `start` at most
    /// `count`. The pass touches only the `count - start` (under 128, checked) bytes from `start`; the partial block
    /// only the last `used` of them.
    @unsafe
    func counterModeTail(_ source: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, count: Int, counter: inout Counter, from start: Int) {
        let offset = start
        let left = count &- offset
        // A pass holds at most 128 bytes: more left would be dropped, not encrypted.
        precondition(left < 128, "Counter mode's batches left 128 bytes or more")
        // Unsafe (each): as above; `left` (under 128) bytes from `offset` fit.
        let stream: SIMD16<UInt8>
        if left == 0 {
            return
        } else if left <= 16 {
            var one = InlineArray<1, SIMD16<UInt8>>(repeating: .zero)
            stream = unsafe counterModePass(&one, source, target, offset: offset, length: left, counter: &counter)
        } else if left <= 32 {
            var two = InlineArray<2, SIMD16<UInt8>>(repeating: .zero)
            stream = unsafe counterModePass(&two, source, target, offset: offset, length: left, counter: &counter)
        } else if left <= 64 {
            var four = InlineArray<4, SIMD16<UInt8>>(repeating: .zero)
            stream = unsafe counterModePass(&four, source, target, offset: offset, length: left, counter: &counter)
        } else {
            var eight = InlineArray<8, SIMD16<UInt8>>(repeating: .zero)
            stream = unsafe counterModePass(&eight, source, target, offset: offset, length: left, counter: &counter)
        }
        // A partial last block, once for every pass size: use what's needed, keep the rest.
        let used = left & 15
        if used > 0 {
            // Unsafe: the last `used` bytes of the `left` from `offset`.
            unsafe xorPartialBlock(source + (count &- used), target + (count &- used), count: used, stream)
            counter.pending = stream
            counter.pendingCount = 16 &- used
        }
    }

    /// The whole blocks of `length` bytes (1…16·`blocks`) from `offset` through one pass of `blocks` blocks (`pass` is
    /// scratch, its size the pass's); returns the keystream block after them, for a partial last block (zero if
    /// there's none). Slots past what `length` needs encrypt zero and are dropped, without advancing the counter.
    ///
    /// Safety: `offset + length` bytes readable at `source` and writable at `target` (coinciding or apart), and
    /// `length` at most 16 · `blocks`. Only whole blocks inside `length` are loaded and stored (`index < length / 16`);
    /// the partial block's keystream is returned, not applied.
    @unsafe
    @inline(__always)
    func counterModePass<let blocks: Int>(
        _ pass: inout InlineArray<blocks, SIMD16<UInt8>>, _ source: UnsafeRawPointer, _ target: UnsafeMutableRawPointer,
        offset: Int, length: Int, counter: inout Counter
    ) -> SIMD16<UInt8> {
        let needed = (length &+ 15) &>> 4
        for index in 0..<blocks {
            pass[index] = index < needed ? counter.next() : .zero
        }
        encryptBlocks(&pass)
        let whole = length &>> 4
        var stream = SIMD16<UInt8>.zero
        for index in 0..<blocks {
            if index < whole {
                let at = offset &+ 16 &* index
                // Unsafe: within the `length` bytes from `offset` (the caller's).
                let block = unsafe source.loadUnaligned(fromByteOffset: at, as: SIMD16<UInt8>.self) ^ pass[index]
                unsafe target.storeBytes(of: block, toByteOffset: at, as: SIMD16<UInt8>.self)
            } else if index == whole {
                stream = pass[index]
            }
        }
        return stream
    }
    #endif

    #if HardwareCrypto && arch(arm64) && !Portable
    /// Counter mode 12 blocks at a time from `start`, while 192 bytes remain; returns where it stopped (the 8-block
    /// kernel and single blocks finish).
    ///
    /// Twelve chains, not eight: a fused `aese`/`aesmc` round has 3 cycles of latency and the M1 Max issues 4 a cycle,
    /// so eight chains left the units waiting (AES-128 at about 33 cycles per 128 bytes, its chains' bound). Each key
    /// size and counter layout gets its own straight-line loop (the body inlined with constants): the last two keys
    /// are then the real registers (selecting them cost two register copies, and 12 states and 15 keys leave few), and
    /// the counter stays in registers across batches.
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
        case (10, .littleEndian128): return unsafe batches12(input, output, count, &counter, start, rounds: 10, layout: .littleEndian128)
        case (10, .bigEndian64): return unsafe batches12(input, output, count, &counter, start, rounds: 10, layout: .bigEndian64)
        case (10, .bigEndian32): return unsafe batches12(input, output, count, &counter, start, rounds: 10, layout: .bigEndian32)
        case (12, .littleEndian128): return unsafe batches12(input, output, count, &counter, start, rounds: 12, layout: .littleEndian128)
        case (12, .bigEndian64): return unsafe batches12(input, output, count, &counter, start, rounds: 12, layout: .bigEndian64)
        case (12, .bigEndian32): return unsafe batches12(input, output, count, &counter, start, rounds: 12, layout: .bigEndian32)
        case (_, .littleEndian128): return unsafe batches12(input, output, count, &counter, start, rounds: 14, layout: .littleEndian128)
        case (_, .bigEndian64): return unsafe batches12(input, output, count, &counter, start, rounds: 14, layout: .bigEndian64)
        case (_, .bigEndian32): return unsafe batches12(input, output, count, &counter, start, rounds: 14, layout: .bigEndian32)
        }
    }

    /// ``counterModeBatches12(_:_:count:counter:from:)``'s loop for one key size and counter layout (both constants
    /// where it's inlined). A `littleEndian128` counter whose low word would carry within a batch stops the loop (the
    /// 8-block kernel and single blocks carry).
    ///
    /// Safety: as ``counterModeBatches12(_:_:count:counter:from:)``'s, which it inherits: `count` bytes at `input` and
    /// `output`, `start` at most `count`, and loads and stores only while 192 bytes remain past `offset`.
    @unsafe @inline(__always)
    func batches12(
        _ input: UnsafeRawPointer, _ output: UnsafeMutableRawPointer, _ count: Int, _ counter: inout Counter, _ start: Int,
        rounds: Int, layout: Counter.Layout
    ) -> Int {
        var offset = start
        let keys = roundKeys
        let k0 = keys[0], k1 = keys[1], k2 = keys[2], k3 = keys[3], k4 = keys[4], k5 = keys[5], k6 = keys[6], k7 = keys[7]
        let k8 = keys[8], k9 = keys[9], k10 = keys[10], k11 = keys[11], k12 = keys[12], k13 = keys[13], k14 = keys[14]
        let (lastKey, finalKey) = rounds == 10 ? (k9, k10) : rounds == 12 ? (k11, k12) : (k13, k14)
        // The counter in registers: the counting word (native order) and the other (memory order), or GCM's block
        // with its words byte-swapped to native, so the last is the counter.
        var low: UInt64 = 0, high: UInt64 = 0
        var native = SIMD4<UInt32>.zero
        switch layout {
        case .bigEndian64:
            low = UInt64(bigEndian: counter.block[1])
            high = counter.block[0]
        case .littleEndian128:
            low = UInt64(littleEndian: counter.block[0])
            high = counter.block[1]
        case .bigEndian32:
            native = bytes_rev32(bitCast(counter.block, to: SIMD16<UInt8>.self))
        }
        while count &- offset >= 192 {
            if layout == .littleEndian128, low > UInt64.max &- 12 { break }
            var b0, b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11: SIMD16<UInt8>
            switch layout {
            case .bigEndian64:
                // Each block is the first word and the byte-swapped count (one `rev`); wrapping, no carry.
                b0 = bitCast(SIMD2(high, low.bigEndian), to: SIMD16<UInt8>.self)
                b1 = bitCast(SIMD2(high, (low &+ 1).bigEndian), to: SIMD16<UInt8>.self)
                b2 = bitCast(SIMD2(high, (low &+ 2).bigEndian), to: SIMD16<UInt8>.self)
                b3 = bitCast(SIMD2(high, (low &+ 3).bigEndian), to: SIMD16<UInt8>.self)
                b4 = bitCast(SIMD2(high, (low &+ 4).bigEndian), to: SIMD16<UInt8>.self)
                b5 = bitCast(SIMD2(high, (low &+ 5).bigEndian), to: SIMD16<UInt8>.self)
                b6 = bitCast(SIMD2(high, (low &+ 6).bigEndian), to: SIMD16<UInt8>.self)
                b7 = bitCast(SIMD2(high, (low &+ 7).bigEndian), to: SIMD16<UInt8>.self)
                b8 = bitCast(SIMD2(high, (low &+ 8).bigEndian), to: SIMD16<UInt8>.self)
                b9 = bitCast(SIMD2(high, (low &+ 9).bigEndian), to: SIMD16<UInt8>.self)
                b10 = bitCast(SIMD2(high, (low &+ 10).bigEndian), to: SIMD16<UInt8>.self)
                b11 = bitCast(SIMD2(high, (low &+ 11).bigEndian), to: SIMD16<UInt8>.self)
            case .littleEndian128:
                // The 128-bit little-endian counter as two native words (arm64 is little-endian); no carry here.
                let base = SIMD2(low, high)
                b0 = bitCast(base, to: SIMD16<UInt8>.self)
                b1 = bitCast(base &+ SIMD2(1, 0), to: SIMD16<UInt8>.self)
                b2 = bitCast(base &+ SIMD2(2, 0), to: SIMD16<UInt8>.self)
                b3 = bitCast(base &+ SIMD2(3, 0), to: SIMD16<UInt8>.self)
                b4 = bitCast(base &+ SIMD2(4, 0), to: SIMD16<UInt8>.self)
                b5 = bitCast(base &+ SIMD2(5, 0), to: SIMD16<UInt8>.self)
                b6 = bitCast(base &+ SIMD2(6, 0), to: SIMD16<UInt8>.self)
                b7 = bitCast(base &+ SIMD2(7, 0), to: SIMD16<UInt8>.self)
                b8 = bitCast(base &+ SIMD2(8, 0), to: SIMD16<UInt8>.self)
                b9 = bitCast(base &+ SIMD2(9, 0), to: SIMD16<UInt8>.self)
                b10 = bitCast(base &+ SIMD2(10, 0), to: SIMD16<UInt8>.self)
                b11 = bitCast(base &+ SIMD2(11, 0), to: SIMD16<UInt8>.self)
            case .bigEndian32:
                // A 32-bit lane add, then the words swapped back to memory order; wrapping.
                b0 = bytes_rev32_words(native)
                b1 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 1))
                b2 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 2))
                b3 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 3))
                b4 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 4))
                b5 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 5))
                b6 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 6))
                b7 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 7))
                b8 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 8))
                b9 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 9))
                b10 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 10))
                b11 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 11))
            }
            low &+= 12
            native &+= SIMD4(0, 0, 0, 12)
            AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k0)
            AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k1)
            AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k2)
            AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k3)
            AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k4)
            AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k5)
            AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k6)
            AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k7)
            AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k8)
            if rounds >= 12 {
                AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k9)
                AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k10)
            }
            if rounds == 14 {
                AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k11)
                AES.round12(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, &b8, &b9, &b10, &b11, k12)
            }
            // Unsafe: unchecked loads and stores. Safe: `offset + 192 <= count` (the loop's condition).
            let source = unsafe input + offset, target = unsafe output + offset
            unsafe AES.finish(b0, lastKey, finalKey, source, target)
            unsafe AES.finish(b1, lastKey, finalKey, source + 16, target + 16)
            unsafe AES.finish(b2, lastKey, finalKey, source + 32, target + 32)
            unsafe AES.finish(b3, lastKey, finalKey, source + 48, target + 48)
            unsafe AES.finish(b4, lastKey, finalKey, source + 64, target + 64)
            unsafe AES.finish(b5, lastKey, finalKey, source + 80, target + 80)
            unsafe AES.finish(b6, lastKey, finalKey, source + 96, target + 96)
            unsafe AES.finish(b7, lastKey, finalKey, source + 112, target + 112)
            unsafe AES.finish(b8, lastKey, finalKey, source + 128, target + 128)
            unsafe AES.finish(b9, lastKey, finalKey, source + 144, target + 144)
            unsafe AES.finish(b10, lastKey, finalKey, source + 160, target + 160)
            unsafe AES.finish(b11, lastKey, finalKey, source + 176, target + 176)
            offset &+= 192
        }
        switch layout {
        case .bigEndian64: counter.block[1] = low.bigEndian
        case .littleEndian128: counter.block[0] = low.littleEndian
        case .bigEndian32: counter.block = bitCast(bytes_rev32_words(native), to: SIMD2<UInt64>.self)
        }
        return offset
    }

    /// One middle round on twelve blocks.
    @inline(__always)
    static func round12(
        _ b0: inout SIMD16<UInt8>, _ b1: inout SIMD16<UInt8>, _ b2: inout SIMD16<UInt8>, _ b3: inout SIMD16<UInt8>,
        _ b4: inout SIMD16<UInt8>, _ b5: inout SIMD16<UInt8>, _ b6: inout SIMD16<UInt8>, _ b7: inout SIMD16<UInt8>,
        _ b8: inout SIMD16<UInt8>, _ b9: inout SIMD16<UInt8>, _ b10: inout SIMD16<UInt8>, _ b11: inout SIMD16<UInt8>,
        _ key: SIMD16<UInt8>
    ) {
        b0 = aesRound(b0, key); b1 = aesRound(b1, key); b2 = aesRound(b2, key); b3 = aesRound(b3, key)
        b4 = aesRound(b4, key); b5 = aesRound(b5, key); b6 = aesRound(b6, key); b7 = aesRound(b7, key)
        b8 = aesRound(b8, key); b9 = aesRound(b9, key); b10 = aesRound(b10, key); b11 = aesRound(b11, key)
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
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k0)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k1)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k2)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k3)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k4)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k5)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k6)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k7)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k8)
            let lastKey: SIMD16<UInt8>, finalKey: SIMD16<UInt8>
            switch rounds {
            case 10:
                (lastKey, finalKey) = (k9, k10)
            case 12:
                AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k9)
                AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k10)
                (lastKey, finalKey) = (k11, k12)
            default:
                AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k9)
                AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k10)
                AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k11)
                AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k12)
                (lastKey, finalKey) = (k13, k14)
            }
            // Unsafe: unchecked loads and stores. Safe: `offset + 128 <= count` (the loop's condition).
            let source = unsafe input + offset, target = unsafe output + offset
            unsafe AES.finish(b0, lastKey, finalKey, source, target)
            unsafe AES.finish(b1, lastKey, finalKey, source + 16, target + 16)
            unsafe AES.finish(b2, lastKey, finalKey, source + 32, target + 32)
            unsafe AES.finish(b3, lastKey, finalKey, source + 48, target + 48)
            unsafe AES.finish(b4, lastKey, finalKey, source + 64, target + 64)
            unsafe AES.finish(b5, lastKey, finalKey, source + 80, target + 80)
            unsafe AES.finish(b6, lastKey, finalKey, source + 96, target + 96)
            unsafe AES.finish(b7, lastKey, finalKey, source + 112, target + 112)
            offset &+= 128
        }
        return offset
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
