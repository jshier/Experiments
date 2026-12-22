internal import Bytes
#if HardwareCrypto && arch(arm64) && !Portable
internal import CBytesCrypto
#endif

// AES decryption (FIPS 197's inverse cipher) and CBC decryption (NIST SP 800-38A, 6.2), for archives: 7z's and RAR5's
// AES-256-CBC, RAR3's AES-128-CBC. Decryption only: nothing here writes those formats.
//
// With the AES instructions (the `HardwareCrypto` trait), the equivalent inverse cipher (FIPS 197, 5.3.5): `aesd`
// (AddRoundKey, InvShiftRows, InvSubBytes) then `aesimc` (InvMixColumns), which Apple's cores fuse, with the middle
// round keys passed through InvMixColumns once, when a `CBCDecryptor` is made. CBC decryption has no chain between
// blocks (each block's input is ciphertext), so eight blocks are decrypted at once to fill the AES units'
// pipelines. In the portable builds, the bitsliced inverse cipher (`AESBitsliced.decrypt`), four blocks at a time, on
// the same bitsliced round keys as encryption, taken in reverse: constant-time, as encryption is.

extension AES {
    /// Decrypts one 16-byte block.
    ///
    /// With the AES instructions, this derives the inverse cipher's round keys on every call (9 to 13 `aesimc`): for
    /// more than a few blocks, use ``CBCDecryptor``, which derives them once.
    ///
    /// - Parameter block: The ciphertext block, byte 0 in lane 0.
    /// - Returns: The plaintext block.
    public func decrypt(_ block: SIMD16<UInt8>) -> SIMD16<UInt8> {
        #if HardwareCrypto && arch(arm64) && !Portable
        var blocks = InlineArray<1, SIMD16<UInt8>>(repeating: block)
        AES.decryptBlocks(&blocks, AES.inverseKeys(roundKeys, rounds: rounds), rounds: rounds)
        return blocks[0]
        #else
        var blocks = InlineArray<4, SIMD16<UInt8>>(repeating: .zero)
        blocks[0] = block
        // Unsafe: the bitsliced keys' storage, read inside the closure only (words 0 to 8·rounds + 7 of the 120). (Not a
        // value read: `AESBitsliced` takes the keys as a pointer, as do this file's other two bitsliced calls.)
        bitslicedKeys.span.withUnsafeBufferPointer { keys in
            unsafe AESBitsliced.decrypt(&blocks, keys: keys.baseAddress!, rounds: rounds)
        }
        return blocks[0]
        #endif
    }

    /// Four blocks through the bitsliced inverse cipher, its round keys made for the call: for tests in every build
    /// (the portable builds keep the bitsliced keys in the cipher).
    package func decryptBitsliced(_ blocks: inout InlineArray<4, SIMD16<UInt8>>) {
        let keys = AESBitsliced.roundKeys(roundKeys, rounds: rounds)
        // Unsafe: the keys' storage, read inside the closure only: words 0 to 8·rounds + 7, at most 119 of the 120.
        keys.span.withUnsafeBufferPointer { pointer in
            unsafe AESBitsliced.decrypt(&blocks, keys: pointer.baseAddress!, rounds: rounds)
        }
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// The equivalent inverse cipher's round keys (FIPS 197, 5.3.5): the encryption keys in reverse order, the middle
    /// ones through InvMixColumns.
    static func inverseKeys(_ keys: InlineArray<15, SIMD16<UInt8>>, rounds: Int) -> InlineArray<15, SIMD16<UInt8>> {
        var inverse = InlineArray<15, SIMD16<UInt8>>(repeating: .zero)
        inverse[0] = keys[rounds]
        for round in 1..<rounds {
            inverse[round] = bytes_aesimc(keys[rounds &- round])
        }
        inverse[rounds] = keys[0]
        return inverse
    }

    /// Decrypts `count` blocks at once with the inverse keys, each round applied to all of them before the next. The
    /// keys are read at constant indices, all fifteen once, then a `switch` on the round count (as `encryptBlocks`).
    @inline(__always)
    static func decryptBlocks<let count: Int>(
        _ blocks: inout InlineArray<count, SIMD16<UInt8>>, _ keys: InlineArray<15, SIMD16<UInt8>>, rounds: Int
    ) {
        let k0 = keys[0], k1 = keys[1], k2 = keys[2], k3 = keys[3], k4 = keys[4], k5 = keys[5], k6 = keys[6], k7 = keys[7]
        let k8 = keys[8], k9 = keys[9], k10 = keys[10], k11 = keys[11], k12 = keys[12], k13 = keys[13], k14 = keys[14]
        AES.inverseRound(&blocks, k0)
        AES.inverseRound(&blocks, k1)
        AES.inverseRound(&blocks, k2)
        AES.inverseRound(&blocks, k3)
        AES.inverseRound(&blocks, k4)
        AES.inverseRound(&blocks, k5)
        AES.inverseRound(&blocks, k6)
        AES.inverseRound(&blocks, k7)
        AES.inverseRound(&blocks, k8)
        switch rounds {
        case 10:
            AES.lastInverseRound(&blocks, k9, k10)
        case 12:
            AES.inverseRound(&blocks, k9)
            AES.inverseRound(&blocks, k10)
            AES.lastInverseRound(&blocks, k11, k12)
        default:
            AES.inverseRound(&blocks, k9)
            AES.inverseRound(&blocks, k10)
            AES.inverseRound(&blocks, k11)
            AES.inverseRound(&blocks, k12)
            AES.lastInverseRound(&blocks, k13, k14)
        }
    }

    /// One middle round of the inverse cipher (`aesd` + `aesimc`) on every block.
    @inline(__always)
    static func inverseRound<let count: Int>(_ blocks: inout InlineArray<count, SIMD16<UInt8>>, _ key: SIMD16<UInt8>) {
        for index in 0..<count {
            blocks[index] = aesdRound(blocks[index], key)
        }
    }

    /// The last round (`aesd` without InvMixColumns) and the final key, on every block.
    @inline(__always)
    static func lastInverseRound<let count: Int>(
        _ blocks: inout InlineArray<count, SIMD16<UInt8>>, _ key: SIMD16<UInt8>, _ last: SIMD16<UInt8>
    ) {
        for index in 0..<count {
            blocks[index] = bytes_aesd(blocks[index], key) ^ last
        }
    }
    #endif

    // MARK: - CBC

    /// CBC decryption (NIST SP 800-38A, 6.2) of whole blocks, the chaining value carried from call to call: one
    /// decryptor per stream, fed in pieces of any whole number of blocks. 7z's and RAR5's AES-256-CBC, RAR3's
    /// AES-128-CBC.
    ///
    /// ```swift
    /// var decryptor = AES.CBCDecryptor(key: key, iv: iv)   // 16, 24, or 32 bytes; 16
    /// decryptor.decrypt(ciphertext, into: &plaintext)       // whole blocks
    /// decryptor.decrypt(&moreBytes)                         // in place, the chain continued
    /// ```
    ///
    /// Whole blocks only: a stream whose pieces end mid-block keeps the partial block until the rest arrives, and
    /// padding (7z's and RAR's zeros) is the format's to remove.
    public struct CBCDecryptor: Sendable {
        #if HardwareCrypto && arch(arm64) && !Portable
        /// The equivalent inverse cipher's round keys.
        let keys: InlineArray<15, SIMD16<UInt8>>
        let rounds: Int
        #else
        /// The cipher, whose bitsliced keys decryption takes in reverse.
        let cipher: AES
        #endif
        /// The chaining value: the IV, then the last ciphertext block decrypted.
        public private(set) var iv: SIMD16<UInt8>

        /// A decryptor for `key`, chaining from `iv`.
        ///
        /// - Parameters:
        ///   - key: 16, 24, or 32 bytes.
        ///   - iv: The initialization vector, 16 bytes.
        /// - Precondition: `key` is 16, 24, or 32 bytes and `iv` 16.
        public init(key: RawSpan, iv: RawSpan) {
            self.init(AES(key: key), iv: CBCDecryptor.block(iv))
        }

        /// A decryptor for `key`, chaining from `iv`.
        ///
        /// - Parameters:
        ///   - key: 16, 24, or 32 bytes.
        ///   - iv: The initialization vector, byte 0 in lane 0.
        /// - Precondition: `key` is 16, 24, or 32 bytes.
        public init(key: RawSpan, iv: SIMD16<UInt8>) {
            self.init(AES(key: key), iv: iv)
        }

        /// A decryptor for a key schedule already made (one archive key, many files' IVs), chaining from `iv`.
        ///
        /// - Parameters:
        ///   - cipher: The key schedule.
        ///   - iv: The initialization vector, 16 bytes.
        /// - Precondition: `iv` is 16 bytes.
        public init(_ cipher: AES, iv: RawSpan) {
            self.init(cipher, iv: CBCDecryptor.block(iv))
        }

        /// A decryptor for a key schedule already made, chaining from `iv`.
        ///
        /// - Parameters:
        ///   - cipher: The key schedule.
        ///   - iv: The initialization vector, byte 0 in lane 0.
        public init(_ cipher: AES, iv: SIMD16<UInt8>) {
            #if HardwareCrypto && arch(arm64) && !Portable
            keys = AES.inverseKeys(cipher.roundKeys, rounds: cipher.rounds)
            rounds = cipher.rounds
            #else
            self.cipher = cipher
            #endif
            self.iv = iv
        }

        /// Restarts the chain from `iv`, keeping the keys.
        ///
        /// - Parameter iv: The initialization vector, 16 bytes.
        /// - Precondition: `iv` is 16 bytes.
        public mutating func reset(iv: RawSpan) {
            self.iv = CBCDecryptor.block(iv)
        }

        /// Restarts the chain from `iv`, keeping the keys.
        ///
        /// - Parameter iv: The initialization vector, byte 0 in lane 0.
        public mutating func reset(iv: SIMD16<UInt8>) {
            self.iv = iv
        }

        /// A 16-byte block from `bytes`.
        static func block(_ bytes: RawSpan) -> SIMD16<UInt8> {
            precondition(bytes.byteCount == 16, "An AES-CBC IV is 16 bytes")
            return bitCast(SIMD2(bytes.load(fromByteOffset: 0, as: UInt64.self), bytes.load(fromByteOffset: 8, as: UInt64.self)),
                           to: SIMD16<UInt8>.self)
        }

        /// Decrypts `ciphertext`, whole blocks, into the start of `plaintext`, continuing the chain.
        ///
        /// - Parameters:
        ///   - ciphertext: Whole 16-byte blocks.
        ///   - plaintext: Room for at least `ciphertext.byteCount` bytes.
        /// - Precondition: `ciphertext.byteCount` is a multiple of 16, and `plaintext` holds at least that many bytes.
        public mutating func decrypt(_ ciphertext: RawSpan, into plaintext: inout MutableRawSpan) {
            precondition(ciphertext.byteCount & 15 == 0, "CBC decrypts whole 16-byte blocks")
            precondition(plaintext.byteCount >= ciphertext.byteCount, "The output is shorter than the input")
            // Unsafe: raw pointers for the loads and stores. Safe: every access is a whole block within
            // `ciphertext.byteCount` bytes of both (checked above), and the pointers don't outlive the closures. (Kept
            // raw, not SE-0525's span loads: one path serves in-place and separate buffers, whose batches load every
            // block before the first store.)
            ciphertext.withUnsafeBytes { source in
                plaintext.withUnsafeMutableBytes { target in
                    unsafe decrypt(source.baseAddress, target.baseAddress, count: source.count)
                }
            }
        }

        /// Decrypts `bytes`, whole blocks, in place, continuing the chain.
        ///
        /// - Parameter bytes: Whole 16-byte blocks of ciphertext, replaced by the plaintext.
        /// - Precondition: `bytes.byteCount` is a multiple of 16.
        public mutating func decrypt(_ bytes: inout MutableRawSpan) {
            precondition(bytes.byteCount & 15 == 0, "CBC decrypts whole 16-byte blocks")
            // Unsafe: one raw buffer read and written in place. Safe: each batch loads all its ciphertext blocks before
            // its first store (`batch`, `portable`), and the pointer doesn't outlive the closure.
            bytes.withUnsafeMutableBytes { buffer in
                unsafe decrypt(UnsafeRawPointer(buffer.baseAddress), buffer.baseAddress, count: buffer.count)
            }
        }

        /// CBC decryption of `count` bytes (whole blocks) of raw memory; `source` and `target` may be the same.
        @unsafe @inline(never)
        mutating func decrypt(_ source: UnsafeRawPointer?, _ target: UnsafeMutableRawPointer?, count: Int) {
            guard count > 0, let source = unsafe source, let target = unsafe target else { return }
            // Unsafe (each call): the caller's `count` bytes at `source` and `target`, whole blocks.
            #if HardwareCrypto && arch(arm64) && !Portable
            switch rounds {
            case 10: unsafe hardware(source, target, count: count, rounds: 10)
            case 12: unsafe hardware(source, target, count: count, rounds: 12)
            default: unsafe hardware(source, target, count: count, rounds: 14)
            }
            #else
            unsafe portable(source, target, count: count)
            #endif
        }

        #if HardwareCrypto && arch(arm64) && !Portable
        /// CBC decryption with the instructions, for one key size (`rounds` a constant where it's inlined): eight blocks
        /// at a time while that many remain, then four, then one at a time.
        ///
        /// Eight blocks keep the AES units busy: twelve took the same cycles, and eight with each block's predecessor
        /// re-loaded from memory (stored last to first, for in place) 13% more, stalled on the loads after stores
        /// (2026-12-10, AES-256, 1 MB: 397 M cycles against 448 M).
        @unsafe @inline(__always)
        mutating func hardware(_ source: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, count: Int, rounds: Int) {
            let keys = keys
            var previous = iv
            var offset = 0
            // Unsafe (each call): whole blocks from `offset`, within `count` by each loop's condition.
            while count &- offset >= 128 {
                unsafe CBCDecryptor.batch(InlineArray<8, SIMD16<UInt8>>.self, source + offset, target + offset, keys, rounds, &previous)
                offset &+= 128
            }
            if count &- offset >= 64 {
                unsafe CBCDecryptor.batch(InlineArray<4, SIMD16<UInt8>>.self, source + offset, target + offset, keys, rounds, &previous)
                offset &+= 64
            }
            while offset < count {
                unsafe CBCDecryptor.batch(InlineArray<1, SIMD16<UInt8>>.self, source + offset, target + offset, keys, rounds, &previous)
                offset &+= 16
            }
            iv = previous
        }

        /// Decrypts `lanes` blocks at `source` into `target`: each block's decryption XORed with the ciphertext before
        /// it (`previous` for the first, then updated to the last). Every ciphertext block is in a register before the
        /// first store, so `target` may be `source`.
        @unsafe @inline(__always)
        static func batch<let lanes: Int>(
            _: InlineArray<lanes, SIMD16<UInt8>>.Type, _ source: UnsafeRawPointer, _ target: UnsafeMutableRawPointer,
            _ keys: InlineArray<15, SIMD16<UInt8>>, _ rounds: Int, _ previous: inout SIMD16<UInt8>
        ) {
            // Unsafe (each access): the caller's `lanes` whole blocks at each pointer.
            var blocks = InlineArray<lanes, SIMD16<UInt8>> { index in
                unsafe source.loadUnaligned(fromByteOffset: 16 &* index, as: SIMD16<UInt8>.self)
            }
            let ciphertext = blocks
            AES.decryptBlocks(&blocks, keys, rounds: rounds)
            unsafe target.storeBytes(of: blocks[0] ^ previous, as: SIMD16<UInt8>.self)
            for index in 1..<lanes {
                unsafe target.storeBytes(of: blocks[index] ^ ciphertext[index &- 1], toByteOffset: 16 &* index, as: SIMD16<UInt8>.self)
            }
            previous = ciphertext[lanes &- 1]
        }
        #else
        /// The bitsliced inverse cipher four blocks at a time (a last one to three blocks padded to four), each block's
        /// plaintext its decryption XORed with the ciphertext before it. All four ciphertext blocks are in registers
        /// before any store, so in place is safe.
        @unsafe
        mutating func portable(_ source: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, count: Int) {
            var previous = iv
            let rounds = cipher.rounds
            // Unsafe: the bitsliced keys' storage, read inside the closure only (words 0 to 8·rounds + 7 of the 120),
            // and the caller's whole blocks under `count`.
            cipher.bitslicedKeys.span.withUnsafeBufferPointer { keys in
                var offset = 0
                while offset < count {
                    let present = min(4, (count &- offset) / 16)
                    var blocks = InlineArray<4, SIMD16<UInt8>>(repeating: .zero)
                    for index in 0..<present {
                        blocks[index] = unsafe source.loadUnaligned(fromByteOffset: offset &+ 16 &* index, as: SIMD16<UInt8>.self)
                    }
                    let ciphertext = blocks
                    unsafe AESBitsliced.decrypt(&blocks, keys: keys.baseAddress!, rounds: rounds)
                    for index in 0..<present {
                        unsafe target.storeBytes(of: blocks[index] ^ previous, toByteOffset: offset &+ 16 &* index, as: SIMD16<UInt8>.self)
                        previous = ciphertext[index]
                    }
                    offset &+= 16 &* present
                }
            }
            iv = previous
        }
        #endif
    }
}
