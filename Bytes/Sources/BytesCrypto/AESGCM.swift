public import Bytes
#if HardwareCrypto && arch(arm64) && !Portable
internal import CBytesCrypto
#endif

// AES-GCM (NIST SP 800-38D) with 96-bit nonces and 128-bit tags: TLS 1.3's `TLS_AES_128_GCM_SHA256` (the suite
// every implementation must support) and `TLS_AES_256_GCM_SHA384`.
//
// GHASH multiplies in GF(2¹²⁸). With `HardwareCrypto` (the default on Apple silicon) each product is four `pmull`s, and
// eight blocks are summed against H⁸…H¹ before one reduction (Gueron and Kounavis's reflected method, its folds two more
// `pmull`s by 0xC2…): `HashSums`. Elsewhere, BearSSL's `ghash_ctmul64` (`FieldElement.multiplyByIntegerProducts`:
// carry-less products from integer multiplies with holes between the bits), constant-time; SP 800-38D's bit-serial
// multiply remains as a reference for tests.
// All are tested against each other and against published vectors and CryptoKit.

/// The `count` (1…15) bytes at `offset`, zero-padded to 16, as two little-endian words, without reading past them:
/// two overlapping 8-byte loads for 8 or more, two 4-byte ones for 4 to 7, bytes below that, each shifted into place.
/// (Inserting the bytes into a vector one at a time was a chain of dependent lane inserts: a 13-byte TLS header cost
/// more than a block's GHASH.) GCM's and Poly1305's last partial blocks. One bounds check for all the loads (each
/// checked load cost four instructions).
@inline(__always)
func loadPaddedWords(_ bytes: RawSpan, at offset: Int, count: Int) -> (low: UInt64, high: UInt64) {
    precondition(offset >= 0 && count >= 1 && count <= bytes.byteCount &- offset, "A partial block past the bytes")
    var low: UInt64 = 0, high: UInt64 = 0
    // Unsafe (each load): unchecked. Safe: every load is within the `count` bytes from `offset`, checked above.
    if count >= 8 {
        low = UInt64(littleEndian: unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt64.self))
        // Bytes count − 8 … count − 1; the first 16 − count of them are low's again, shifted out.
        let last = UInt64(littleEndian: unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ count &- 8, as: UInt64.self))
        high = count == 8 ? 0 : last &>> UInt64(truncatingIfNeeded: 8 &* (16 &- count))
    } else if count >= 4 {
        let first = UInt64(UInt32(littleEndian: unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt32.self)))
        let last = UInt64(UInt32(littleEndian: unsafe bytes.unsafeLoadUnaligned(
            fromUncheckedByteOffset: offset &+ count &- 4, as: UInt32.self
        )))
        low = first | last &<< UInt64(truncatingIfNeeded: 8 &* (count &- 4))
    } else {
        // 1 to 3 bytes without a loop: the first, middle, and last, ORed into place (they coincide for 1 and 2).
        let half = count &>> 1
        let first = unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt8.self)
        let middle = unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ half, as: UInt8.self)
        let last = unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ count &- 1, as: UInt8.self)
        low = UInt64(first) | UInt64(middle) &<< UInt64(truncatingIfNeeded: 8 &* half)
            | UInt64(last) &<< UInt64(truncatingIfNeeded: 8 &* (count &- 1))
    }
    return (low, high)
}

/// The low `count` (0…15) bytes of `low` then `high` (little-endian words) stored at `offset`, in at most four stores
/// (8, 4, 2, 1 bytes by `count`'s bits), writing nothing past them: a partial block's ciphertext from a padded
/// load's XOR. (Byte by byte, a 15-byte tail took 15 loads, XORs, and stores.)
@inline(__always)
func storePartialWords(_ bytes: inout MutableRawSpan, at offset: Int, count: Int, _ low: UInt64, _ high: UInt64) {
    precondition(offset >= 0 && count >= 0 && count < 16 && count <= bytes.byteCount &- offset, "A partial block past the bytes")
    var at = offset, word = low
    // Unsafe (each store): unchecked. Safe: the stores' sizes add up to `count` (under 16), from `offset`: within the
    // bytes, checked above.
    if count & 8 != 0 {
        unsafe bytes.storeBytes(of: low.littleEndian, toUncheckedByteOffset: at, as: UInt64.self)
        at &+= 8
        word = high
    }
    if count & 4 != 0 {
        unsafe bytes.storeBytes(of: UInt32(truncatingIfNeeded: word).littleEndian, toUncheckedByteOffset: at, as: UInt32.self)
        at &+= 4
        word &>>= 32
    }
    if count & 2 != 0 {
        unsafe bytes.storeBytes(of: UInt16(truncatingIfNeeded: word).littleEndian, toUncheckedByteOffset: at, as: UInt16.self)
        at &+= 2
        word &>>= 16
    }
    if count & 1 != 0 {
        unsafe bytes.storeBytes(of: UInt8(truncatingIfNeeded: word), toUncheckedByteOffset: at, as: UInt8.self)
    }
}

/// `count` (1…15) bytes of `bytes` from `offset` XORed with a keystream block's first `count` bytes, in place: one
/// padded load, two XORs, at most four stores. Counter mode's and ChaCha20's partial blocks.
@inline(__always)
func xorPartialBlock(_ bytes: inout MutableRawSpan, at offset: Int, count: Int, _ keystream: SIMD16<UInt8>) {
    let key = bitCast(keystream, to: SIMD2<UInt64>.self)
    let (low, high) = loadPaddedWords(bytes.bytes, at: offset, count: count)
    storePartialWords(&bytes, at: offset, count: count, low ^ UInt64(littleEndian: key[0]), high ^ UInt64(littleEndian: key[1]))
}

/// ``xorPartialBlock(_:at:count:_:)`` between raw buffers (`source` may be `target`): `count` (1…15) bytes from
/// `source` XORed with `keystream`'s first `count` bytes into `target`.
@unsafe @inline(__always)
func xorPartialBlock(_ source: UnsafeRawPointer, _ target: UnsafeMutableRawPointer, count: Int, _ keystream: SIMD16<UInt8>) {
    // Unsafe (each load and store): the caller's `count` bytes at `source` and at `target`. Every access below is
    // within them: loads as `loadPaddedWords` makes them, stores as `storePartialWords` does; all loads come first,
    // so `source` may be `target`. (A `count` of 0 would read `source[-1]`: every caller has at least one byte.)
    assert(count > 0 && count < 16, "A partial block is 1–15 bytes")
    var low: UInt64 = 0, high: UInt64 = 0
    if count >= 8 {
        low = UInt64(littleEndian: unsafe source.loadUnaligned(as: UInt64.self))
        let last = UInt64(littleEndian: unsafe source.loadUnaligned(fromByteOffset: count &- 8, as: UInt64.self))
        high = count == 8 ? 0 : last &>> UInt64(truncatingIfNeeded: 8 &* (16 &- count))
    } else if count >= 4 {
        let first = UInt64(UInt32(littleEndian: unsafe source.loadUnaligned(as: UInt32.self)))
        let last = UInt64(UInt32(littleEndian: unsafe source.loadUnaligned(fromByteOffset: count &- 4, as: UInt32.self)))
        low = first | last &<< UInt64(truncatingIfNeeded: 8 &* (count &- 4))
    } else {
        let half = count &>> 1
        low = UInt64(unsafe source.load(as: UInt8.self))
            | UInt64(unsafe source.load(fromByteOffset: half, as: UInt8.self)) &<< UInt64(truncatingIfNeeded: 8 &* half)
            | UInt64(unsafe source.load(fromByteOffset: count &- 1, as: UInt8.self)) &<< UInt64(truncatingIfNeeded: 8 &* (count &- 1))
    }
    let key = bitCast(keystream, to: SIMD2<UInt64>.self)
    low ^= UInt64(littleEndian: key[0])
    high ^= UInt64(littleEndian: key[1])
    var at = 0, word = low
    if count & 8 != 0 {
        unsafe target.storeBytes(of: low.littleEndian, toByteOffset: at, as: UInt64.self)
        at &+= 8
        word = high
    }
    if count & 4 != 0 {
        unsafe target.storeBytes(of: UInt32(truncatingIfNeeded: word).littleEndian, toByteOffset: at, as: UInt32.self)
        at &+= 4
        word &>>= 32
    }
    if count & 2 != 0 {
        unsafe target.storeBytes(of: UInt16(truncatingIfNeeded: word).littleEndian, toByteOffset: at, as: UInt16.self)
        at &+= 2
        word &>>= 16
    }
    if count & 1 != 0 {
        unsafe target.storeBytes(of: UInt8(truncatingIfNeeded: word), toByteOffset: at, as: UInt8.self)
    }
}

/// An element of GCM's field as a 128-bit integer: a block's bytes read big-endian (byte 0 most significant), so
/// the coefficient of xⁱ is bit 127 − i.
@usableFromInline
package struct FieldElement: Sendable, BitwiseCopyable, Equatable {
    @usableFromInline package var low: UInt64
    @usableFromInline package var high: UInt64

    @inlinable package init(low: UInt64, high: UInt64) {
        self.low = low
        self.high = high
    }

    /// A block's 16 bytes, at `offset` in `bytes`.
    @inlinable
    package init(_ bytes: RawSpan, at offset: Int) {
        high = UInt64(bigEndian: bytes.load(fromByteOffset: offset, as: UInt64.self))
        low = UInt64(bigEndian: bytes.load(fromByteOffset: offset &+ 8, as: UInt64.self))
    }

    static var zero: FieldElement { FieldElement(low: 0, high: 0) }

    /// The product by integer multiplications (BearSSL's `ghash_ctmul64`): each 64 × 64 carry-less product from four
    /// masked integer products of the operands' bits spaced four apart (a carry can't reach the next counted bit),
    /// Karatsuba over the halves, the high halves of each from the bit-reversed operands; then the shift by one and
    /// the reduction. Constant time (integer multiplication is, on the CPUs this runs on); the portable builds' GHASH.
    /// The bit-serial form took 128 iterations a block.
    package static func multiplyByIntegerProducts(_ x: FieldElement, _ y: FieldElement) -> FieldElement {
        @inline(__always) func carrylessLow(_ x: UInt64, _ y: UInt64) -> UInt64 {
            let m0: UInt64 = 0x1111_1111_1111_1111, m1: UInt64 = 0x2222_2222_2222_2222
            let m2: UInt64 = 0x4444_4444_4444_4444, m3: UInt64 = 0x8888_8888_8888_8888
            let x0 = x & m0, x1 = x & m1, x2 = x & m2, x3 = x & m3
            let y0 = y & m0, y1 = y & m1, y2 = y & m2, y3 = y & m3
            let z0 = (x0 &* y0) ^ (x1 &* y3) ^ (x2 &* y2) ^ (x3 &* y1)
            let z1 = (x0 &* y1) ^ (x1 &* y0) ^ (x2 &* y3) ^ (x3 &* y2)
            let z2 = (x0 &* y2) ^ (x1 &* y1) ^ (x2 &* y0) ^ (x3 &* y3)
            let z3 = (x0 &* y3) ^ (x1 &* y2) ^ (x2 &* y1) ^ (x3 &* y0)
            return z0 & m0 | z1 & m1 | z2 & m2 | z3 & m3
        }
        @inline(__always) func reversed(_ x: UInt64) -> UInt64 { x.bitReversed }
        let y0 = x.low, y1 = x.high, h0 = y.low, h1 = y.high
        let y2 = y0 ^ y1, h2 = h0 ^ h1
        let y0r = reversed(y0), y1r = reversed(y1), y2r = y0r ^ y1r
        let h0r = reversed(h0), h1r = reversed(h1), h2r = h0r ^ h1r
        let z0 = carrylessLow(y0, h0), z1 = carrylessLow(y1, h1)
        var z2 = carrylessLow(y2, h2)
        var z0h = carrylessLow(y0r, h0r), z1h = carrylessLow(y1r, h1r)
        var z2h = carrylessLow(y2r, h2r)
        z2 ^= z0 ^ z1
        z2h ^= z0h ^ z1h
        z0h = reversed(z0h) &>> 1
        z1h = reversed(z1h) &>> 1
        z2h = reversed(z2h) &>> 1
        var v0 = z0, v1 = z0h ^ z2, v2 = z1 ^ z2h, v3 = z1h
        v3 = v3 &<< 1 | v2 &>> 63
        v2 = v2 &<< 1 | v1 &>> 63
        v1 = v1 &<< 1 | v0 &>> 63
        v0 = v0 &<< 1
        v2 ^= v0 ^ v0 &>> 1 ^ v0 &>> 2 ^ v0 &>> 7
        v1 ^= v0 &<< 63 ^ v0 &<< 62 ^ v0 &<< 57
        v3 ^= v1 ^ v1 &>> 1 ^ v1 &>> 2 ^ v1 &>> 7
        v2 ^= v1 &<< 63 ^ v1 &<< 62 ^ v1 &<< 57
        return FieldElement(low: v2, high: v3)
    }

    /// The bit-serial product (SP 800-38D, algorithm 1): constant-time, by masks.
    package static func multiplyPortably(_ x: FieldElement, _ y: FieldElement) -> FieldElement {
        var z = FieldElement.zero
        var v = y
        for index in 0..<128 {
            // Bit `index` of X, most significant first.
            let bit = index < 64 ? (x.high &>> UInt64(63 &- index)) & 1 : (x.low &>> UInt64(127 &- index)) & 1
            let take = 0 &- bit
            z.high ^= v.high & take
            z.low ^= v.low & take
            // V × x: a shift toward the high coefficients (right, in this order), reduced by R = 0xE1 ‖ 0¹²⁰.
            let carry = v.low & 1
            v.low = v.low &>> 1 | v.high &<< 63
            v.high = v.high &>> 1 ^ (0xE100_0000_0000_0000 & (0 &- carry))
        }
        return z
    }
}

/// AES-GCM with a 128-, 192-, or 256-bit key, 96-bit nonces, and 128-bit tags: encrypts and authenticates in
/// place, allocating nothing.
///
/// ```swift
/// let aead = AESGCM(key: key)                                         // 16 or 32 bytes for TLS
/// let tag = aead.seal(&message, nonce: nonce, authenticating: header)  // encrypts `message` in place
/// try aead.open(&message, nonce: nonce, authenticating: header, tag: tag.span.bytes)  // throws `.mismatch` if forged
/// ```
///
/// Opening releases no plaintext from a forged message: when the tag doesn't match, `open` throws with the buffer
/// holding the ciphertext it was given. Messages of 128 bytes or more are hashed and decrypted in one pass, so
/// during the call the buffer may hold a forged message's decryption, which is encrypted back before `open` throws;
/// don't read the buffer from elsewhere while `open` runs (shorter messages are checked before anything is
/// decrypted). Nonces must never repeat under one key (TLS's record nonces don't: they're the sequence number XOR a
/// per-direction IV). A message is at most 2³⁶ − 32 bytes, SP 800-38D's limit.
public struct AESGCM: Sendable, BitwiseCopyable {
    @export(implementation) let aes: AES
    /// The hash key H = E(K, 0¹²⁸).
    @export(implementation) let hashKey: FieldElement
    #if HardwareCrypto && arch(arm64) && !Portable
    /// H¹…H⁹ as `HashSums` multiplies by them (`shiftedPower`), Hᵏ⁺¹ in element k, for summing up to nine blocks'
    /// products before reducing once (eight in the long loops; a short message's last eight and the lengths block):
    /// with the low half in lane 0, and with the halves swapped.
    let crossPowers: InlineArray<9, SIMD2<UInt64>>
    let directPowers: InlineArray<9, SIMD2<UInt64>>
    #endif

    /// The longest message: 2³⁹ − 256 bits.
    /// (`Int.max` where that's less: on 32-bit platforms 2³⁶ − 32 doesn't fit.)
    package static var maximumMessageByteCount: Int { Int(clamping: (UInt64(1) &<< 36) &- 32) }

    // `init`, `seal`, and `open` are not inlinable: per-key or per-message work. (Not measured here; inlining
    // ChaCha20-Poly1305's and AES-CTR's entry points measured no gain: CryptoComparison/RESULTS.md, 2026-12-21.)

    /// Creates an AEAD with a key of 16, 24, or 32 bytes.
    ///
    /// - Parameter key: The AES key.
    /// - Precondition: `key` is 16, 24, or 32 bytes.
    public init(key: RawSpan) {
        aes = AES(key: key)
        let h = aes.encrypt(.zero)
        var bytes = InlineArray<16, UInt8>(repeating: 0)
        for index in 0..<16 {
            bytes[index] = h[index]
        }
        let element = FieldElement(bytes.span.bytes, at: 0)
        secureZero(&bytes)
        hashKey = element
        #if HardwareCrypto && arch(arm64) && !Portable
        // Powers with the high half in lane 0, as `HashSums` takes a block and gives a hash.
        var powers = InlineArray<9, SIMD2<UInt64>>(repeating: .zero)
        var cross = InlineArray<9, SIMD2<UInt64>>(repeating: .zero)
        var direct = InlineArray<9, SIMD2<UInt64>>(repeating: .zero)
        powers[0] = SIMD2(element.high, element.low)
        for index in 0..<9 {
            if index > 0 {
                // Hᵃ⁺ᵇ = Hᵃ·Hᵇ from the middle: four products deep to H⁹, not eight.
                let half = (index &- 1) &>> 1
                var product = HashSums(powers[index &- 1 &- half], direct: direct[half], cross: cross[half])
                product.fold()
                powers[index] = product.folded()
            }
            cross[index] = AESGCM.shiftedPower(AESGCM.ext8(powers[index], powers[index]))
            direct[index] = AESGCM.ext8(cross[index], cross[index])
        }
        crossPowers = cross
        directPowers = direct
        secureZero(&powers)
        secureZero(&cross)
        secureZero(&direct)
        #endif
    }

    /// Clears the key's schedule and the hash's powers, with a store the optimizer keeps, and what the cipher's calls left of them on the stack
    /// (``eraseDeadStack(depth:)``): once the key is of no use any more. The cipher can't be used afterwards; copies of it aren't reached.
    public mutating func wipe() {
        secureZero(&self)
        eraseDeadStack()
    }

    // MARK: Sealing and opening

    /// Encrypts `message` in place and returns the tag authenticating it and `aad`.
    ///
    /// - Parameters:
    ///   - message: The plaintext, replaced by the ciphertext.
    ///   - nonce: 12 bytes, never reused with this key.
    ///   - aad: Additional data authenticated but not encrypted (a record header).
    /// - Returns: The 16-byte tag.
    /// - Precondition: `nonce` is 12 bytes, and `message` is at most 2³⁶ − 32 bytes.
    public func seal(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan) -> InlineArray<16, UInt8> {
        precondition(message.byteCount <= Self.maximumMessageByteCount, "AES-GCM messages are at most 2^36 - 32 bytes")
        #if HardwareCrypto && arch(arm64) && !Portable
        let j0 = Self.j0(nonce)
        if message.byteCount == 0, aad.byteCount <= 128 { return tagOfEmptyMessage(aad, j0: j0) }
        if Self.isShort(message.byteCount, aad: aad.byteCount) { return sealShort(&message, authenticating: aad, j0: j0) }
        var counter = AES.Counter(gcmJ0: j0)
        var hash = FieldElement.zero
        absorb(aad, into: &hash)
        // Unsafe: the message's memory for the stitched loop. Safe: the loop stays within `byteCount`, and the
        // pointer doesn't outlive the closure.
        if message.byteCount > 128, message.byteCount < 256 {
            sealGroup(&message, counter: &counter, hash: &hash)
            return sealTail(&message, from: 128, counter: counter, hash: hash, aadByteCount: aad.byteCount, j0: j0)
        }
        // One group alone goes with the tag's block instead: one pass fewer.
        let done = message.byteCount <= 128 ? 0 : message.withUnsafeMutableBytes { buffer in
            unsafe sealBatches(buffer.baseAddress, to: buffer.baseAddress, count: buffer.count, counter: &counter, hash: &hash)
        }
        return sealTail(&message, from: done, counter: counter, hash: hash, aadByteCount: aad.byteCount, j0: j0)
        #else
        let (j0, counter) = Self.counterBlocks(nonce)
        var counterState = counter
        var hash = FieldElement.zero
        absorb(aad, into: &hash)
        aes.counterMode(&message, counter: &counterState)
        absorb(message.bytes, into: &hash)
        return finishTag(hash, aadByteCount: aad.byteCount, ciphertextByteCount: message.byteCount, j0: j0)
        #endif
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// The blocks GHASH takes of `count` bytes.
    @inline(__always)
    static func blockCount(_ count: Int) -> Int { (count &+ 15) &>> 4 }

    /// Whether a message's and its additional data's blocks and the lengths block are few enough to sum before one reduction.
    @inline(__always)
    static func isShort(_ messageByteCount: Int, aad: Int) -> Bool {
        messageByteCount < 128 && aad <= 128 && blockCount(messageByteCount) &+ blockCount(aad) <= 8
    }

    /// The tag of `aad` alone (at most 128 bytes): one block encrypted beside one reduction, and nothing kept in memory but the blocks.
    @inline(__always)
    func tagOfEmptyMessage(_ aad: RawSpan, j0: SIMD2<UInt64>) -> InlineArray<16, UInt8> {
        let lengths = SIMD2(UInt64(aad.byteCount) &<< 3, 0)
        let y: SIMD2<UInt64>
        if aad.byteCount == 0 {
            y = .zero
        } else if aad.byteCount <= 16 {
            // A record's or a packet's header: no array.
            var sums = HashSums(bytes_rev64_words(Self.loadPadded(aad, at: 0, count: aad.byteCount)), direct: directPowers[1], cross: crossPowers[1])
            sums.add(lengths, direct: directPowers[0], cross: crossPowers[0])
            sums.fold()
            y = sums.folded()
        } else {
            var blocks = InlineArray<9, SIMD2<UInt64>>(repeating: .zero)
            let count = Self.gatherBlocks(aad, into: &blocks, from: 0)
            blocks[count] = lengths
            y = absorbAggregated(blocks, count: count &+ 1, hash: .zero)
        }
        let mask = aes.encryptOne(bitCast(j0, to: SIMD16<UInt8>.self))
        return bitCast(bytes_rev64(bitCast(y, to: SIMD16<UInt8>.self)) ^ mask, to: InlineArray<16, UInt8>.self)
    }

    /// ``seal(_:nonce:authenticating:)`` for what ``isShort(_:aad:)`` says: everything GHASH takes in one sum.
    @inline(__always)
    func sealShort(_ message: inout MutableRawSpan, authenticating aad: RawSpan, j0: SIMD2<UInt64>) -> InlineArray<16, UInt8> {
        let messageByteCount = message.byteCount
        if messageByteCount <= 64, aad.byteCount <= 16 {
            // The additional data's own reduction is done while the AES rounds are.
            var hash = SIMD2<UInt64>.zero
            if aad.byteCount > 0 {
                var sums = HashSums(bytes_rev64_words(Self.loadPadded(aad, at: 0, count: aad.byteCount)), direct: directPowers[0], cross: crossPowers[0])
                sums.fold()
                hash = sums.folded()
            }
            return sealUpTo64(
                &message, counter: AES.Counter(gcmJ0: j0), j0: j0, hash: hash, lengths: SIMD2(UInt64(aad.byteCount) &<< 3, UInt64(messageByteCount) &<< 3)
            )
        }
        let stream = tailKeystream(blocks: Self.blockCount(messageByteCount), counter: AES.Counter(gcmJ0: j0), j0: j0)
        var blocks = InlineArray<9, SIMD2<UInt64>>(repeating: .zero)
        var count = Self.gatherBlocks(aad, into: &blocks, from: 0)
        count = Self.sealTail(&message, stream, into: &blocks, from: count)
        blocks[count] = SIMD2(UInt64(aad.byteCount) &<< 3, UInt64(messageByteCount) &<< 3)
        let y = absorbAggregated(blocks, count: count &+ 1, hash: .zero)
        return bitCast(bytes_rev64(bitCast(y, to: SIMD16<UInt8>.self)) ^ stream[0], to: InlineArray<16, UInt8>.self)
    }

    /// Sealing's end where 1 to 64 bytes are left: every block stays in a register from its counter to its product. (Through arrays on the
    /// stack, 64 bytes took 151 cycles, not 116.)
    @inline(__always)
    func sealUpTo64(
        _ rest: inout MutableRawSpan, counter: AES.Counter, j0: SIMD2<UInt64>, hash: SIMD2<UInt64>, lengths: SIMD2<UInt64>
    ) -> InlineArray<16, UInt8> {
        switch (rest.byteCount &- 1) &>> 4 {
        case 0: sealBlocks(InlineArray<2, SIMD16<UInt8>>.self, &rest, counter: counter, j0: j0, hash: hash, lengths: lengths)
        case 1: sealBlocks(InlineArray<3, SIMD16<UInt8>>.self, &rest, counter: counter, j0: j0, hash: hash, lengths: lengths)
        case 2: sealBlocks(InlineArray<4, SIMD16<UInt8>>.self, &rest, counter: counter, j0: j0, hash: hash, lengths: lengths)
        default: sealBlocks(InlineArray<5, SIMD16<UInt8>>.self, &rest, counter: counter, j0: j0, hash: hash, lengths: lengths)
        }
    }

    /// ``sealUpTo64(_:counter:j0:hash:lengths:)`` for `lanes` - 1 blocks, the last of which may be partial, and the tag's.
    @inline(__always)
    func sealBlocks<let lanes: Int>(
        _: InlineArray<lanes, SIMD16<UInt8>>.Type, _ rest: inout MutableRawSpan, counter: AES.Counter, j0: SIMD2<UInt64>, hash: SIMD2<UInt64>,
        lengths: SIMD2<UInt64>
    ) -> InlineArray<16, UInt8> {
        var pass = InlineArray<lanes, SIMD16<UInt8>>(repeating: .zero)
        Self.fillCounters(&pass, bitCast(j0, to: SIMD16<UInt8>.self), bytes_rev32(bitCast(counter.block, to: SIMD16<UInt8>.self)))
        aes.encryptBlocks(&pass)
        // Written out, not a loop: a loop's variable index copies the powers to the stack (as in `aggregate`).
        let last = lanes &- 1
        var sums = HashSums(Self.sealBlock(&rest, 0, pass[1]) ^ hash, direct: directPowers[last], cross: crossPowers[last])
        if last > 1 { sums.add(Self.sealBlock(&rest, 1, pass[min(2, last)]), direct: directPowers[max(last &- 1, 0)], cross: crossPowers[max(last &- 1, 0)]) }
        if last > 2 { sums.add(Self.sealBlock(&rest, 2, pass[min(3, last)]), direct: directPowers[max(last &- 2, 0)], cross: crossPowers[max(last &- 2, 0)]) }
        if last > 3 { sums.add(Self.sealBlock(&rest, 3, pass[min(4, last)]), direct: directPowers[max(last &- 3, 0)], cross: crossPowers[max(last &- 3, 0)]) }
        sums.add(lengths, direct: directPowers[0], cross: crossPowers[0])
        sums.fold()
        return bitCast(bytes_rev64(bitCast(sums.folded(), to: SIMD16<UInt8>.self)) ^ pass[0], to: InlineArray<16, UInt8>.self)
    }

    /// Encrypts the first 128 bytes of `message` and hashes them from the registers that hold them. (The stitched loop reads the group back
    /// from memory. With only one, that was right after it was stored, and the core sometimes loaded first and had to start over: 222 cycles
    /// or 269 for 192 bytes, by where the stack and the message were.)
    @inline(__always)
    func sealGroup(_ message: inout MutableRawSpan, counter: inout AES.Counter, hash: inout FieldElement) {
        let group = counter.nextGroup()
        var pass: InlineArray = [group.b0, group.b1, group.b2, group.b3, group.b4, group.b5, group.b6, group.b7]
        aes.encryptBlocks(&pass)
        var sums = HashSums(Self.sealBlock(&message, 0, pass[0]) ^ SIMD2(hash.high, hash.low), direct: directPowers[7], cross: crossPowers[7])
        sums.add(Self.sealBlock(&message, 1, pass[1]), direct: directPowers[6], cross: crossPowers[6])
        sums.add(Self.sealBlock(&message, 2, pass[2]), direct: directPowers[5], cross: crossPowers[5])
        sums.add(Self.sealBlock(&message, 3, pass[3]), direct: directPowers[4], cross: crossPowers[4])
        sums.add(Self.sealBlock(&message, 4, pass[4]), direct: directPowers[3], cross: crossPowers[3])
        sums.add(Self.sealBlock(&message, 5, pass[5]), direct: directPowers[2], cross: crossPowers[2])
        sums.add(Self.sealBlock(&message, 6, pass[6]), direct: directPowers[1], cross: crossPowers[1])
        sums.add(Self.sealBlock(&message, 7, pass[7]), direct: directPowers[0], cross: crossPowers[0])
        sums.fold()
        let y = sums.folded()
        hash = FieldElement(low: y[1], high: y[0])
    }

    /// Encrypts block `index` of `rest`, whole or what there is of it, with `stream`, and returns the ciphertext as a field element, zero-padded.
    @inline(__always)
    static func sealBlock(_ rest: inout MutableRawSpan, _ index: Int, _ stream: SIMD16<UInt8>) -> SIMD2<UInt64> {
        let offset = 16 &* index, left = rest.byteCount &- offset
        if left >= 16 {
            let block = rest.bytes.load(fromByteOffset: offset, as: SIMD16<UInt8>.self) ^ stream
            rest.storeBytes(of: block, toByteOffset: offset, as: SIMD16<UInt8>.self)
            return bytes_rev64_words(block)
        }
        let key = bitCast(stream, to: SIMD2<UInt64>.self)
        let (low, high) = loadPaddedWords(rest.bytes, at: offset, count: left)
        let c0 = low ^ UInt64(littleEndian: key[0]), c1 = high ^ UInt64(littleEndian: key[1])
        storePartialWords(&rest, at: offset, count: left, c0, c1)
        // The padding's keystream masked off, as in `sealTail`.
        let lowMask = UInt64.max &>> UInt64(truncatingIfNeeded: 64 &- 8 &* min(left, 8))
        let highMask = left > 8 ? UInt64.max &>> UInt64(truncatingIfNeeded: 128 &- 8 &* left) : 0
        return SIMD2((c0 & lowMask).byteSwapped, (c1 & highMask).byteSwapped)
    }

    /// ``open(_:nonce:authenticating:tag:)`` for what ``isShort(_:aad:)`` says.
    @inline(__always)
    func openShort(
        _ message: inout MutableRawSpan, authenticating aad: RawSpan, tag: RawSpan, j0: SIMD2<UInt64>
    ) throws(BytesError) {
        let messageByteCount = message.byteCount
        let stream = tailKeystream(blocks: Self.blockCount(messageByteCount), counter: AES.Counter(gcmJ0: j0), j0: j0)
        var blocks = InlineArray<9, SIMD2<UInt64>>(repeating: .zero)
        var count = Self.gatherBlocks(aad, into: &blocks, from: 0)
        count = Self.gatherBlocks(message.bytes, into: &blocks, from: count)
        blocks[count] = SIMD2(UInt64(aad.byteCount) &<< 3, UInt64(messageByteCount) &<< 3)
        let y = absorbAggregated(blocks, count: count &+ 1, hash: .zero)
        let expected = bitCast(bytes_rev64(bitCast(y, to: SIMD16<UInt8>.self)) ^ stream[0], to: InlineArray<16, UInt8>.self)
        guard constantTimeEquals(expected.span.bytes, tag) else { throw .mismatch }
        Self.xorTail(&message, stream)
    }
    #endif

    #if HardwareCrypto && arch(arm64) && !Portable
    /// Sealing's end: the last bytes of `message`, those from `done` (at most 128), and the tag.
    @inline(__always)
    func sealTail(
        _ message: inout MutableRawSpan, from done: Int, counter: AES.Counter, hash: FieldElement, aadByteCount: Int, j0: SIMD2<UInt64>
    ) -> InlineArray<16, UInt8> {
        let messageByteCount = message.byteCount
        var rest = message._mutatingExtracting(done...)
        // (After a lone group, the arrays: 192 bytes took 196 cycles with them and 227 without.)
        if done != 128, rest.byteCount > 0, rest.byteCount <= 64 {
            return sealUpTo64(
                &rest, counter: counter, j0: j0, hash: SIMD2(hash.high, hash.low), lengths: SIMD2(UInt64(aadByteCount) &<< 3, UInt64(messageByteCount) &<< 3)
            )
        }
        let stream = tailKeystream(blocks: (rest.byteCount &+ 15) &>> 4, counter: counter, j0: j0)
        // The ciphertext's blocks go to GHASH from registers, not reloaded from where they were just stored.
        var blocks = InlineArray<9, SIMD2<UInt64>>(repeating: .zero)
        let count = Self.sealTail(&rest, stream, into: &blocks, from: 0)
        blocks[count] = SIMD2(UInt64(aadByteCount) &<< 3, UInt64(messageByteCount) &<< 3)
        let y = absorbAggregated(blocks, count: count &+ 1, hash: SIMD2(hash.high, hash.low))
        return bitCast(bytes_rev64(bitCast(y, to: SIMD16<UInt8>.self)) ^ stream[0], to: InlineArray<16, UInt8>.self)
    }
    #endif

    #if HardwareCrypto && arch(arm64) && !Portable
    /// Encrypts `message` as ``seal(_:nonce:authenticating:)`` does, its first bytes taken from `content`: what's there in
    /// `message` is only written, so the caller needn't copy them first. The rest of `message` is encrypted in place (a TLS
    /// record's type and padding).
    ///
    /// - Precondition: `message` is at least as long as `content`, and what ``seal(_:nonce:authenticating:)`` asks.
    package func seal(copying content: RawSpan, to message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan) -> InlineArray<16, UInt8> {
        precondition(message.byteCount <= Self.maximumMessageByteCount, "AES-GCM messages are at most 2^36 - 32 bytes")
        precondition(content.byteCount <= message.byteCount, "No room for the content")
        // A short one is copied first: `seal` in place has a path for it that keeps everything in registers. (Records of 16 and 40 bytes took a fifth less time;
        // of 100 and 200, 3 to 5% more.)
        if message.byteCount <= 64 {
            message.copyBytes(from: content, toByteOffset: 0)
            return seal(&message, nonce: nonce, authenticating: aad)
        }
        let j0 = Self.j0(nonce)
        var counter = AES.Counter(gcmJ0: j0)
        var hash = FieldElement.zero
        absorb(aad, into: &hash)
        // Unsafe: the content's and the message's memory for the stitched loop. Safe: it reads and writes at most
        // `content.byteCount` bytes, which both have; they don't overlap, since `message` is held exclusively; and no
        // pointer outlives its closure.
        var done = content.byteCount < 128 ? 0 : content.withUnsafeBytes { source in
            message.withUnsafeMutableBytes { target in
                unsafe sealBatches(source.baseAddress, to: target.baseAddress, count: source.count, counter: &counter, hash: &hash)
            }
        }
        message.copyBytes(from: content.extracting(done...), toByteOffset: done)
        // What follows the content may make another group.
        if message.byteCount &- done >= 128 {
            var rest = message._mutatingExtracting(done...)
            // Unsafe: as in `seal(_:nonce:authenticating:)`.
            done &+= rest.withUnsafeMutableBytes { buffer in
                unsafe sealBatches(buffer.baseAddress, to: buffer.baseAddress, count: buffer.count, counter: &counter, hash: &hash)
            }
        }
        return sealTail(&message, from: done, counter: counter, hash: hash, aadByteCount: aad.byteCount, j0: j0)
    }

    /// Checks `tag` against `ciphertext` and `aad` as ``open(_:nonce:authenticating:tag:)`` does, and decrypts into `message`.
    ///
    /// - Throws: As ``open(_:nonce:authenticating:tag:)``; `message` then holds nothing of the plaintext (what was decrypted
    ///   before the tag was checked is overwritten with zeros; one under 128 bytes, checked first, is there as it was sealed).
    /// - Precondition: `message` is as long as `ciphertext`, and `nonce` is 12 bytes.
    package func open(
        copying ciphertext: RawSpan, to message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan, tag: RawSpan
    ) throws(BytesError) {
        precondition(message.byteCount == ciphertext.byteCount, "The plaintext is as long as the ciphertext")
        guard tag.byteCount == 16, message.byteCount <= Self.maximumMessageByteCount else { throw .invalidValue }
        // As in sealing. (Nothing's decrypted before the tag is checked.)
        if message.byteCount < 128 {
            message.copyBytes(from: ciphertext, toByteOffset: 0)
            return try open(&message, nonce: nonce, authenticating: aad, tag: tag)
        }
        let j0 = Self.j0(nonce)
        var counter = AES.Counter(gcmJ0: j0)
        var hash = FieldElement.zero
        absorb(aad, into: &hash)
        // Unsafe: the two memories for the stitched loop. Safe: as in `seal(copying:to:nonce:authenticating:)`.
        let done = ciphertext.byteCount < 128 ? 0 : ciphertext.withUnsafeBytes { source in
            message.withUnsafeMutableBytes { target in
                unsafe openBatches(source.baseAddress, to: target.baseAddress, count: source.count, counter: &counter, hash: &hash)
            }
        }
        let tail = ciphertext.extracting(done...)
        let stream = tailKeystream(blocks: (tail.byteCount &+ 15) &>> 4, counter: counter, j0: j0)
        let y = absorbTail(tail, hash: hash, aadByteCount: aad.byteCount, messageByteCount: ciphertext.byteCount)
        let expected = bitCast(bytes_rev64(bitCast(y, to: SIMD16<UInt8>.self)) ^ stream[0], to: InlineArray<16, UInt8>.self)
        guard constantTimeEquals(expected.span.bytes, tag) else {
            _ = message.withUnsafeMutableBytes { buffer in
                // Unsafe: writes the message's first `done` bytes. Safe: `done` is at most its length.
                unsafe UnsafeMutableRawBufferPointer(rebasing: buffer[..<done]).initializeMemory(as: UInt8.self, repeating: 0)
            }
            throw .mismatch
        }
        message.copyBytes(from: tail, toByteOffset: done)
        var rest = message._mutatingExtracting(done...)
        Self.xorTail(&rest, stream)
    }
    #endif

    /// Checks `tag` against `message` and `aad`, and decrypts `message` in place.
    ///
    /// - Parameters:
    ///   - message: The ciphertext, replaced by the plaintext if the tag matches; as it was otherwise.
    ///   - nonce: The 12-byte nonce it was sealed with.
    ///   - aad: The additional data it was sealed with.
    ///   - tag: The 16-byte tag.
    /// - Throws: ``BytesError/mismatch`` if the tag doesn't match (the message or data was altered, or the key or
    ///   nonce is wrong); ``BytesError/invalidValue`` if `tag` isn't 16 bytes or the message is too long. `message`
    ///   then holds the ciphertext it was called with.
    /// - Precondition: `nonce` is 12 bytes.
    public func open(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan, tag: RawSpan) throws(BytesError) {
        guard tag.byteCount == 16, message.byteCount <= Self.maximumMessageByteCount else { throw .invalidValue }
        #if HardwareCrypto && arch(arm64) && !Portable
        let j0 = Self.j0(nonce)
        if message.byteCount == 0, aad.byteCount <= 128 {
            let expected = tagOfEmptyMessage(aad, j0: j0)
            guard constantTimeEquals(expected.span.bytes, tag) else { throw .mismatch }
            return
        }
        if Self.isShort(message.byteCount, aad: aad.byteCount) {
            return try openShort(&message, authenticating: aad, tag: tag, j0: j0)
        }
        let counter = AES.Counter(gcmJ0: j0)
        var counterState = counter
        var hash = FieldElement.zero
        absorb(aad, into: &hash)
        // Whole groups of eight blocks hashed and decrypted in one pass (stitched), and encrypted again below if the
        // tag doesn't match; the rest (under 128 bytes) hashed first and decrypted only once it does.
        // Unsafe: the message's memory for the stitched loop. Safe: the loop stays within `byteCount`, and the
        // pointer doesn't outlive the closure.
        let done = message.byteCount < 128 ? 0 : message.withUnsafeMutableBytes { buffer in
            unsafe openBatches(buffer.baseAddress, to: buffer.baseAddress, count: buffer.count, counter: &counterState, hash: &hash)
        }
        let messageByteCount = message.byteCount
        let stream = tailKeystream(blocks: (messageByteCount &- done &+ 15) &>> 4, counter: counterState, j0: j0)
        let y = absorbTail(message.bytes.extracting(done...), hash: hash, aadByteCount: aad.byteCount, messageByteCount: messageByteCount)
        let expected = bitCast(bytes_rev64(bitCast(y, to: SIMD16<UInt8>.self)) ^ stream[0], to: InlineArray<16, UInt8>.self)
        guard constantTimeEquals(expected.span.bytes, tag) else {
            if done > 0 {
                // The same keystream again: the ciphertext, as it was.
                var restoring = counter
                var stitched = message._mutatingExtracting(0..<done)
                aes.counterMode(&stitched, counter: &restoring)
            }
            throw .mismatch
        }
        var rest = message._mutatingExtracting(done...)
        Self.xorTail(&rest, stream)
        #else
        let (j0, counter) = Self.counterBlocks(nonce)
        var counterState = counter
        var hash = FieldElement.zero
        absorb(aad, into: &hash)
        absorb(message.bytes, into: &hash)
        let expected = finishTag(hash, aadByteCount: aad.byteCount, ciphertextByteCount: message.byteCount, j0: j0)
        guard constantTimeEquals(expected.span.bytes, tag) else { throw .mismatch }
        aes.counterMode(&message, counter: &counterState)
        #endif
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// J₀ = nonce ‖ 0³¹ ‖ 1 in memory order, from two loads.
    @inline(__always)
    static func j0(_ nonce: RawSpan) -> SIMD2<UInt64> {
        precondition(nonce.byteCount == 12, "AES-GCM nonces are 12 bytes here")
        let first = nonce.load(fromByteOffset: 0, as: UInt64.self)
        let last = UInt64(nonce.load(fromByteOffset: 8, as: UInt32.self))
        return SIMD2(first, last | UInt64(UInt32(1).bigEndian) &<< 32)
    }

    /// A message's last bytes, at most 128 of them, take `blocks` (0…8) keystream blocks: those and E(K, J₀) (element 0)
    /// in one interleaved pass, eight blocks' work taking about the time of one block's latency. The pass's size is
    /// the smallest of 2, 4, 6, and 9 blocks that fits. `counter` is GCM's (big-endian 32-bit, always): each block is
    /// a lane add on its words byte-swapped to native, as in the batches, not `AES.Counter.next()`'s layout switch
    /// and memory round trip (31 instructions a block). Slots past `blocks` encrypt counters that are never used.
    @inline(__always)
    func tailKeystream(blocks: Int, counter: AES.Counter, j0: SIMD2<UInt64>) -> InlineArray<9, SIMD16<UInt8>> {
        var stream = InlineArray<9, SIMD16<UInt8>>(repeating: .zero)
        let first = bitCast(j0, to: SIMD16<UInt8>.self)
        let native = bytes_rev32(bitCast(counter.block, to: SIMD16<UInt8>.self))
        if blocks < 2 {
            var pass = InlineArray<2, SIMD16<UInt8>>(repeating: .zero)
            Self.fillCounters(&pass, first, native)
            aes.encryptBlocks(&pass)
            stream[0] = pass[0]
            stream[1] = pass[1]
        } else if blocks < 4 {
            var pass = InlineArray<4, SIMD16<UInt8>>(repeating: .zero)
            Self.fillCounters(&pass, first, native)
            aes.encryptBlocks(&pass)
            for index in 0..<4 {
                stream[index] = pass[index]
            }
        } else if blocks < 6 {
            var pass = InlineArray<6, SIMD16<UInt8>>(repeating: .zero)
            Self.fillCounters(&pass, first, native)
            aes.encryptBlocks(&pass)
            for index in 0..<6 {
                stream[index] = pass[index]
            }
        } else {
            Self.fillCounters(&stream, first, native)
            aes.encryptBlocks(&stream)
        }
        return stream
    }

    /// `pass[0]` = `first` (J₀), and `pass[i]` the counter block `native` + i − 1 in memory order.
    @inline(__always)
    static func fillCounters<let count: Int>(_ pass: inout InlineArray<count, SIMD16<UInt8>>, _ first: SIMD16<UInt8>, _ native: SIMD4<UInt32>) {
        pass[0] = first
        for index in 1..<count {
            pass[index] = bytes_rev32_words(native &+ SIMD4(0, 0, 0, UInt32(truncatingIfNeeded: index &- 1)))
        }
    }

    /// XORs the keystream's blocks 1… into `rest` (at most 128 bytes): whole blocks as vectors, a last partial one as a
    /// padded load, XOR, and at most four stores.
    @inline(__always)
    static func xorTail(_ rest: inout MutableRawSpan, _ stream: borrowing InlineArray<9, SIMD16<UInt8>>) {
        let count = rest.byteCount
        var offset = 0
        while count &- offset >= 16 {
            let block = rest.bytes.load(fromByteOffset: offset, as: SIMD16<UInt8>.self) ^ stream[1 &+ offset &>> 4]
            rest.storeBytes(of: block, toByteOffset: offset, as: SIMD16<UInt8>.self)
            offset &+= 16
        }
        if offset < count {
            xorPartialBlock(&rest, at: offset, count: count &- offset, stream[1 &+ offset &>> 4])
        }
    }

    /// Sealing's ``xorTail(_:_:)``, which also writes the ciphertext's blocks (the last zero-padded) into `blocks` as
    /// field elements from `start` on, for GHASH, from the registers that computed them; returns where they end.
    @inline(__always)
    static func sealTail(
        _ rest: inout MutableRawSpan, _ stream: borrowing InlineArray<9, SIMD16<UInt8>>, into blocks: inout InlineArray<9, SIMD2<UInt64>>,
        from start: Int
    ) -> Int {
        let count = rest.byteCount
        var offset = 0, index = start
        while count &- offset >= 16 {
            let block = rest.bytes.load(fromByteOffset: offset, as: SIMD16<UInt8>.self) ^ stream[1 &+ offset &>> 4]
            rest.storeBytes(of: block, toByteOffset: offset, as: SIMD16<UInt8>.self)
            blocks[index] = bytes_rev64_words(block)
            offset &+= 16
            index &+= 1
        }
        if offset < count {
            let used = count &- offset
            let key = bitCast(stream[1 &+ offset &>> 4], to: SIMD2<UInt64>.self)
            let (low, high) = loadPaddedWords(rest.bytes, at: offset, count: used)
            let c0 = low ^ UInt64(littleEndian: key[0]), c1 = high ^ UInt64(littleEndian: key[1])
            storePartialWords(&rest, at: offset, count: used, c0, c1)
            // The padding's keystream masked off (GHASH pads with zeros): the low `used` bytes of (c0, c1) kept.
            let lowMask = UInt64.max &>> UInt64(truncatingIfNeeded: 64 &- 8 &* min(used, 8))
            let highMask = used > 8 ? UInt64.max &>> UInt64(truncatingIfNeeded: 128 &- 8 &* used) : 0
            // As `rev64` of the padded block: bytes 0…7 read big-endian in lane 0, bytes 8…15 in lane 1.
            blocks[index] = SIMD2((c0 & lowMask).byteSwapped, (c1 & highMask).byteSwapped)
            index &+= 1
        }
        return index
    }

    /// GHASH's end: `ciphertext` (under 128 bytes, its last block padded with zeros) and the lengths block, with
    /// `hash` folded in, against Hᵏ…H¹ and reduced once.
    @inline(__always)
    func absorbTail(_ ciphertext: RawSpan, hash: FieldElement, aadByteCount: Int, messageByteCount: Int) -> SIMD2<UInt64> {
        var blocks = InlineArray<9, SIMD2<UInt64>>(repeating: .zero)
        let count = Self.gatherBlocks(ciphertext, into: &blocks, from: 0)
        blocks[count] = SIMD2(UInt64(aadByteCount) &<< 3, UInt64(messageByteCount) &<< 3)
        return absorbAggregated(blocks, count: count &+ 1, hash: SIMD2(hash.high, hash.low))
    }

    /// The blocks of `bytes` as field elements into `blocks` from `start` on, the last padded with zeros; returns where they end.
    @inline(__always)
    static func gatherBlocks(_ bytes: RawSpan, into blocks: inout InlineArray<9, SIMD2<UInt64>>, from start: Int) -> Int {
        var offset = 0, count = start
        while bytes.byteCount &- offset >= 16 {
            blocks[count] = bytes_rev64_words(bytes.load(fromByteOffset: offset, as: SIMD16<UInt8>.self))
            offset &+= 16
            count &+= 1
        }
        if offset < bytes.byteCount {
            blocks[count] = bytes_rev64_words(loadPadded(bytes, at: offset, count: bytes.byteCount &- offset))
            count &+= 1
        }
        return count
    }

    @inline(__always)
    static func loadPadded(_ bytes: RawSpan, at offset: Int, count: Int) -> SIMD16<UInt8> {
        let (low, high) = loadPaddedWords(bytes, at: offset, count: count)
        return bitCast(SIMD2(low.littleEndian, high.littleEndian), to: SIMD16<UInt8>.self)
    }

    /// GHASH over `count` (1…9) blocks with `hash` folded into the first: (hash ⊕ X₁)·Hᶜᵒᵘⁿᵗ ⊕ … ⊕ X_count·H,
    /// four products each, summed, and one reduction.
    ///
    /// One specialization per count, so every power is read at a constant index: indexing the stored tables with a
    /// variable copied both to the stack for every block hashed (17 `ldp`, 16 `stp` a block in the release object of
    /// 2026-11-28).
    @inline(__always)
    func absorbAggregated(_ blocks: borrowing InlineArray<9, SIMD2<UInt64>>, count: Int, hash: SIMD2<UInt64>) -> SIMD2<UInt64> {
        switch count {
        case 1: aggregate(blocks, hash: hash, of: 1)
        case 2: aggregate(blocks, hash: hash, of: 2)
        case 3: aggregate(blocks, hash: hash, of: 3)
        case 4: aggregate(blocks, hash: hash, of: 4)
        case 5: aggregate(blocks, hash: hash, of: 5)
        case 6: aggregate(blocks, hash: hash, of: 6)
        case 7: aggregate(blocks, hash: hash, of: 7)
        case 8: aggregate(blocks, hash: hash, of: 8)
        default: aggregate(blocks, hash: hash, of: 9)
        }
    }

    /// `absorbAggregated` for a count known where it's inlined: X₁…X_count against H^count…H¹.
    @inline(__always)
    func aggregate(_ blocks: borrowing InlineArray<9, SIMD2<UInt64>>, hash: SIMD2<UInt64>, of count: Int) -> SIMD2<UInt64> {
        let first = blocks[0] ^ hash
        var sums = HashSums(first, direct: directPowers[count &- 1], cross: crossPowers[count &- 1])
        // Written out, not a loop: LLVM stopped unrolling the loop at six blocks and up, and a loop's variable index
        // copies the powers to the stack for every block.
        if count > 1 { sums.add(blocks[1], direct: directPowers[count &- 2], cross: crossPowers[count &- 2]) }
        if count > 2 { sums.add(blocks[2], direct: directPowers[count &- 3], cross: crossPowers[count &- 3]) }
        if count > 3 { sums.add(blocks[3], direct: directPowers[count &- 4], cross: crossPowers[count &- 4]) }
        if count > 4 { sums.add(blocks[4], direct: directPowers[count &- 5], cross: crossPowers[count &- 5]) }
        if count > 5 { sums.add(blocks[5], direct: directPowers[count &- 6], cross: crossPowers[count &- 6]) }
        if count > 6 { sums.add(blocks[6], direct: directPowers[count &- 7], cross: crossPowers[count &- 7]) }
        if count > 7 { sums.add(blocks[7], direct: directPowers[count &- 8], cross: crossPowers[count &- 8]) }
        if count > 8 { sums.add(blocks[8], direct: directPowers[count &- 9], cross: crossPowers[count &- 9]) }
        sums.fold()
        return sums.folded()
    }
    #endif

    /// J₀ = nonce ‖ 0³¹ ‖ 1 as bytes, and the counter for the message, which starts at J₀ + 1.
    static func counterBlocks(_ nonce: RawSpan) -> (j0: InlineArray<16, UInt8>, counter: AES.Counter) {
        precondition(nonce.byteCount == 12, "AES-GCM nonces are 12 bytes here")
        var block = InlineArray<16, UInt8>(repeating: 0)
        for index in 0..<12 {
            block[index] = nonce.byte(at: index)
        }
        block[15] = 1
        var counter = AES.Counter(bigEndian32BitCounterIn: block.span.bytes)
        _ = counter.next() // J₀ itself encrypts the tag, below.
        return (block, counter)
    }

    /// The tag from GHASH over the data so far: the bit lengths hashed in last, then XOR E(K, J₀).
    func finishTag(_ hash: FieldElement, aadByteCount: Int, ciphertextByteCount: Int, j0: InlineArray<16, UInt8>) -> InlineArray<16, UInt8> {
        var hash = hash
        let lengths = FieldElement(low: UInt64(ciphertextByteCount) &<< 3, high: UInt64(aadByteCount) &<< 3)
        hash = multiply(FieldElement(low: hash.low ^ lengths.low, high: hash.high ^ lengths.high), hashKey)
        var block = SIMD16<UInt8>.zero
        for index in 0..<16 {
            block[index] = j0[index]
        }
        let mask = aes.encrypt(block)
        var tag = InlineArray<16, UInt8>(repeating: 0)
        for index in 0..<8 {
            tag[index] = UInt8(truncatingIfNeeded: hash.high &>> UInt64(56 &- 8 &* index)) ^ mask[index]
            tag[8 &+ index] = UInt8(truncatingIfNeeded: hash.low &>> UInt64(56 &- 8 &* index)) ^ mask[8 &+ index]
        }
        return tag
    }

    // MARK: GHASH

    /// GHASH's update over `bytes`, the last block padded with zeros.
    func absorb(_ bytes: RawSpan, into hash: inout FieldElement) {
        #if HardwareCrypto && arch(arm64) && !Portable
        let offset = absorbBatches(bytes, into: &hash)
        // The rest (under 128 bytes) against Hᵏ…H¹ with one reduction.
        if offset < bytes.byteCount {
            var blocks = InlineArray<9, SIMD2<UInt64>>(repeating: .zero)
            let count = Self.gatherBlocks(bytes.extracting(offset...), into: &blocks, from: 0)
            let y = absorbAggregated(blocks, count: count, hash: SIMD2(hash.high, hash.low))
            hash = FieldElement(low: y[1], high: y[0])
        }
        #else
        var offset = 0
        while bytes.byteCount &- offset >= 16 {
            let block = FieldElement(bytes, at: offset)
            hash = multiply(FieldElement(low: hash.low ^ block.low, high: hash.high ^ block.high), hashKey)
            offset &+= 16
        }
        if offset < bytes.byteCount {
            var padded = InlineArray<16, UInt8>(repeating: 0)
            for index in 0..<(bytes.byteCount &- offset) {
                padded[index] = bytes.byte(at: offset &+ index)
            }
            let block = FieldElement(padded.span.bytes, at: 0)
            hash = multiply(FieldElement(low: hash.low ^ block.low, high: hash.high ^ block.high), hashKey)
        }
        #endif
    }

    /// `x × y` in GCM's field.
    func multiply(_ x: FieldElement, _ y: FieldElement) -> FieldElement {
        AESGCM.multiply(x, y)
    }

    package static func multiply(_ x: FieldElement, _ y: FieldElement) -> FieldElement {
        #if HardwareCrypto && arch(arm64) && !Portable
        let cross = shiftedPower(SIMD2(y.low, y.high))
        var sums = HashSums(SIMD2(x.high, x.low), direct: ext8(cross, cross), cross: cross)
        sums.fold()
        let product = sums.folded()
        return FieldElement(low: product[1], high: product[0])
        #else
        return FieldElement.multiplyByIntegerProducts(x, y)
        #endif
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// a ⊕ b ⊕ c: one `eor3` (see `bytes_eor3`).
    @inline(__always)
    static func xor3(_ a: SIMD2<UInt64>, _ b: SIMD2<UInt64>, _ c: SIMD2<UInt64>) -> SIMD2<UInt64> {
        hasEOR3 ? bytes_eor3(a, b, c) : a ^ b ^ c
    }

    /// Whether this build has `eor3`: a constant, so the test folds away. (A property, not the comparison in place:
    /// there it's a "will never be executed" warning.)
    @inline(__always)
    static var hasEOR3: Bool { BYTES_CRYPTO_HAS_EOR3 != 0 }

    /// Lane 1 of `a`, then lane 0 of `b`: one `ext`.
    @inline(__always)
    static func ext8(_ a: SIMD2<UInt64>, _ b: SIMD2<UInt64>) -> SIMD2<UInt64> {
        bitCast(bytes_ext8(bitCast(a, to: SIMD16<UInt8>.self), bitCast(b, to: SIMD16<UInt8>.self)), to: SIMD2<UInt64>.self)
    }

    /// Hᵏ (as `FieldElement`: low lane first) as GHASH's steps multiply by it: times x, that is shifted left by one, with
    /// the bit shifted out folded back in. The product of two bit-reflected elements is the reflected product shifted
    /// right by one; with one factor already shifted, neither the products nor their sum need it. By masks: H is secret.
    @inline(__always)
    static func shiftedPower(_ power: SIMD2<UInt64>) -> SIMD2<UInt64> {
        let carries = power &>> 63
        // All ones in lane 1 if the top bit is set: x¹²⁸ = x⁷ + x² + x + 1, reflected.
        let mask = SIMD2<UInt64>(truncatingIfNeeded: SIMD2<Int64>(truncatingIfNeeded: power) &>> 63)
        return (power &<< 1) ^ ext8(carries, carries) ^ (mask & SIMD2(0, 0xC200_0000_0000_0000))
    }

    /// GHASH's sums of products, not yet reduced: blocks are added one at a time (between AES rounds in the batch loops),
    /// then reduced once.
    ///
    /// A block comes as `rev64` leaves it (each half big-endian, the high half in lane 0), so against a power with its
    /// halves in order (`cross`) `pmull` and `pmull2` give the two middle products, and against it with them swapped
    /// (`direct`) the high and the low one. Four products, no additions of halves: Karatsuba's three need two more XORs
    /// a block, and here a product and the XOR into its sum are one operation (`bytes_eor_into`), so the fourth product
    /// costs less than they do.
    struct HashSums {
        var low: SIMD2<UInt64>, high: SIMD2<UInt64>, middle: SIMD2<UInt64>, otherMiddle: SIMD2<UInt64>

        /// The sums' first block.
        @inline(__always)
        init(_ x: SIMD2<UInt64>, direct: SIMD2<UInt64>, cross: SIMD2<UInt64>) {
            // Whole registers: LLVM otherwise loads each `pmull`'s lane by itself.
            let direct = bytes_in_register(direct), cross = bytes_in_register(cross)
            high = bytes_pmull_low(x, direct)
            low = bytes_pmull_high(x, direct)
            middle = bytes_pmull_low(x, cross)
            otherMiddle = bytes_pmull_high(x, cross)
        }

        @inline(__always)
        mutating func add(_ x: SIMD2<UInt64>, direct: SIMD2<UInt64>, cross: SIMD2<UInt64>) {
            let direct = bytes_in_register(direct), cross = bytes_in_register(cross)
            high = bytes_eor_into(bytes_pmull_low(x, direct), high)
            low = bytes_eor_into(bytes_pmull_high(x, direct), low)
            middle = bytes_eor_into(bytes_pmull_low(x, cross), middle)
            otherMiddle = bytes_eor_into(bytes_pmull_high(x, cross), otherMiddle)
        }

        /// The reduction's first half: the low 64 bits folded into the middle by a carry-less product with
        /// 0xC2… (x⁶³ + x⁶² + x⁵⁷, the reflected polynomial's low terms).
        @inline(__always)
        mutating func fold() {
            let folded = bytes_eor_into(bytes_pmull_low(low, SIMD2(0xC200_0000_0000_0000, 0)), middle)
            middle = bytes_in_register(AESGCM.xor3(folded, otherMiddle, AESGCM.ext8(low, low)))
        }

        /// The second half, after ``fold()``: the hash, its high half in lane 0, as the next block's to be added to.
        @inline(__always)
        func folded() -> SIMD2<UInt64> {
            let sum = bytes_eor_into(bytes_pmull_low(middle, SIMD2(0xC200_0000_0000_0000, 0)), high)
            return AESGCM.ext8(sum, sum) ^ middle
        }
    }

    /// Block `index` at `group` as GHASH multiplies it.
    ///
    /// Safety: 16 readable bytes at `group + 16 × index`.
    @unsafe @inline(__always)
    static func hashBlock(_ group: UnsafeRawPointer, _ index: Int) -> SIMD2<UInt64> {
        // Unsafe: an unchecked load. Safe: the caller's 16 bytes.
        bytes_rev64_words(unsafe group.loadUnaligned(fromByteOffset: 16 &* index, as: SIMD16<UInt8>.self))
    }

    /// The hash `y` with the eight blocks at `group` added.
    ///
    /// Safety: 128 readable bytes at `group`.
    @unsafe @inline(__always)
    static func hashGroup(
        _ group: UnsafeRawPointer, _ y: SIMD2<UInt64>, _ direct: InlineArray<9, SIMD2<UInt64>>, _ cross: InlineArray<9, SIMD2<UInt64>>
    ) -> SIMD2<UInt64> {
        // Unsafe (each load): blocks 0…7 of the caller's 128 bytes.
        // Block 0, which carries the hash so far, comes last: the chain from a group to the next is one product and the
        // reduction.
        var sums = HashSums(unsafe hashBlock(group, 1), direct: direct[6], cross: cross[6])
        sums.add(unsafe hashBlock(group, 2), direct: direct[5], cross: cross[5])
        sums.add(unsafe hashBlock(group, 3), direct: direct[4], cross: cross[4])
        sums.add(unsafe hashBlock(group, 4), direct: direct[3], cross: cross[3])
        sums.add(unsafe hashBlock(group, 5), direct: direct[2], cross: cross[2])
        sums.add(unsafe hashBlock(group, 6), direct: direct[1], cross: cross[1])
        sums.add(unsafe hashBlock(group, 7), direct: direct[0], cross: cross[0])
        sums.add(bytes_in_register(unsafe hashBlock(group, 0) ^ y), direct: direct[7], cross: cross[7])
        sums.fold()
        return sums.folded()
    }

    /// Eight counter blocks on their way through the AES rounds.
    struct GroupStates {
        var b0: SIMD16<UInt8>, b1: SIMD16<UInt8>, b2: SIMD16<UInt8>, b3: SIMD16<UInt8>
        var b4: SIMD16<UInt8>, b5: SIMD16<UInt8>, b6: SIMD16<UInt8>, b7: SIMD16<UInt8>

        @inline(__always)
        mutating func round(_ key: SIMD16<UInt8>) { AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, key) }

        /// Everything before this happens before everything after it, for the states (`bytes_in_order8`): the core
        /// finds eight blocks' rounds to overlap where LLVM would have scheduled one block's rounds as a chain.
        @inline(__always)
        mutating func inOrder() {
            var s0 = b0, s1 = b1, s2 = b2, s3 = b3, s4 = b4, s5 = b5, s6 = b6, s7 = b7
            // Unsafe: locals' addresses, for the call. Safe: the wrapper reads and writes just those, and keeps none.
            unsafe bytes_in_order8(&s0, &s1, &s2, &s3, &s4, &s5, &s6, &s7)
            (b0, b1, b2, b3, b4, b5, b6, b7) = (s0, s1, s2, s3, s4, s5, s6, s7)
        }

        /// ``inOrder()`` for the states and the hash's sums.
        @inline(__always)
        mutating func inOrder(with sums: inout HashSums) {
            var s0 = b0, s1 = b1, s2 = b2, s3 = b3, s4 = b4, s5 = b5, s6 = b6, s7 = b7
            var low = sums.low, high = sums.high, middle = sums.middle, otherMiddle = sums.otherMiddle
            // Unsafe: as in `inOrder()`.
            unsafe bytes_in_order12(&s0, &s1, &s2, &s3, &s4, &s5, &s6, &s7, &low, &high, &middle, &otherMiddle)
            (b0, b1, b2, b3, b4, b5, b6, b7) = (s0, s1, s2, s3, s4, s5, s6, s7)
            (sums.low, sums.high, sums.middle, sums.otherMiddle) = (low, high, middle, otherMiddle)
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

    /// GCM's counter for the batch loops: the next block, big-endian as AES takes it. Eight blocks at a time are byte
    /// additions to the last byte, except in the one group of 32 where that byte wraps; the counter is public, so a
    /// branch on it is fine.
    struct GroupCounter {
        var block: SIMD16<UInt8>
        var lastByte: UInt8

        @inline(__always)
        init(_ counter: AES.Counter) {
            block = bitCast(counter.block, to: SIMD16<UInt8>.self)
            lastByte = UInt8(truncatingIfNeeded: UInt64(littleEndian: counter.block[1]) &>> 56)
        }

        @inline(__always)
        var counterBlock: SIMD2<UInt64> { bitCast(block, to: SIMD2<UInt64>.self) }

        /// The next eight blocks.
        @inline(__always)
        mutating func next() -> GroupStates {
            let states: GroupStates
            if lastByte <= 247 {
                states = GroupStates(
                    b0: block, b1: block &+ Self.last(1), b2: block &+ Self.last(2), b3: block &+ Self.last(3),
                    b4: block &+ Self.last(4), b5: block &+ Self.last(5), b6: block &+ Self.last(6), b7: block &+ Self.last(7)
                )
                block = block &+ Self.last(8)
            } else {
                // The words in native order, so the last is the 32-bit counter, which wraps by itself.
                let native = bytes_rev32(block)
                states = GroupStates(
                    b0: block, b1: bytes_rev32_words(native &+ SIMD4(0, 0, 0, 1)), b2: bytes_rev32_words(native &+ SIMD4(0, 0, 0, 2)),
                    b3: bytes_rev32_words(native &+ SIMD4(0, 0, 0, 3)), b4: bytes_rev32_words(native &+ SIMD4(0, 0, 0, 4)),
                    b5: bytes_rev32_words(native &+ SIMD4(0, 0, 0, 5)), b6: bytes_rev32_words(native &+ SIMD4(0, 0, 0, 6)),
                    b7: bytes_rev32_words(native &+ SIMD4(0, 0, 0, 7))
                )
                block = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 8))
            }
            lastByte &+= 8
            return states
        }

        @inline(__always)
        static func last(_ byte: UInt8) -> SIMD16<UInt8> { SIMD16(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte) }
    }

    /// Encrypts whole groups of eight blocks from `input` to `output` and hashes the ciphertext, in one pass: each
    /// group's AES rounds interleaved with GHASH over a group already written, one block a round, so the AES and
    /// carry-less multiply units work at once.
    ///
    /// Safety: `count` bytes readable at `input` and writable at `output`: the same ones, or none in common.
    ///
    /// - Returns: The bytes done: a multiple of 128.
    @unsafe @inline(never)
    package func sealBatches(
        _ input: UnsafeRawPointer?, to output: UnsafeMutableRawPointer?, count: Int, counter: inout AES.Counter, hash: inout FieldElement
    ) -> Int {
        let batches = count / 128
        guard batches > 0, let input = unsafe input, let output = unsafe output else { return 0 }
        // Unsafe (each call): `stitchGroups` reads and writes 128 × `batches` bytes. Safe: the guard makes `batches` at
        // least 1, and 128 × `batches` ≤ `count`, the caller's bytes.
        // AES-128's loop alone, and one for AES-192 and AES-256 (rounds tested in the loop): less code than a loop per
        // key size, and no slower (2026-12-21).
        switch aes.rounds {
        case 10: unsafe stitchGroups(input, output, batches, &counter, &hash, opening: false, rounds: 10)
        default: unsafe stitchGroups(input, output, batches, &counter, &hash, opening: false, rounds: aes.rounds)
        }
        return batches &* 128
    }

    /// Hashes and decrypts whole groups of eight blocks from `input` to `output`, in one pass, as
    /// ``sealBatches(_:to:count:counter:hash:)`` does: each group hashed, before it's overwritten, while its own
    /// keystream is made.
    ///
    /// Safety: `count` bytes readable at `input` and writable at `output`: the same ones, or none in common.
    ///
    /// - Returns: The bytes done: a multiple of 128.
    @unsafe @inline(never)
    package func openBatches(
        _ input: UnsafeRawPointer?, to output: UnsafeMutableRawPointer?, count: Int, counter: inout AES.Counter, hash: inout FieldElement
    ) -> Int {
        let batches = count / 128
        guard batches > 0, let input = unsafe input, let output = unsafe output else { return 0 }
        // Unsafe (each call): as in `sealBatches`.
        switch aes.rounds {
        case 10: unsafe stitchGroups(input, output, batches, &counter, &hash, opening: true, rounds: 10)
        default: unsafe stitchGroups(input, output, batches, &counter, &hash, opening: true, rounds: aes.rounds)
        }
        return batches &* 128
    }

    /// The batch loops of ``sealBatches(_:to:count:counter:hash:)`` and ``openBatches(_:to:count:counter:hash:)``, for a
    /// direction and a key size (constants where it's inlined).
    ///
    /// The order written here is the order in the machine code: a round of eight blocks, then a block's hash, with
    /// `inOrder` between them. Without it LLVM's scheduler, which models neither how much the core can overlap nor that
    /// a product and its XOR are one operation, put a group's whole hash first and then each block's ten rounds, one
    /// block after another: 64 cycles a group against 41 (M1 Max, 2026-12-23).
    ///
    /// Opening hashes the group it decrypts. Sealing hashes the group two before the one it encrypts (the one just
    /// before is still on its way to the cache: 2–3 cycles a group), so its first two groups are only encrypted, and
    /// its last two hashed after the loop.
    ///
    /// Safety: `batches` (at least 1) groups of 128 bytes readable at `input` and writable at `output`: the same bytes, or
    /// none in common.
    @unsafe @inline(__always)
    func stitchGroups(
        _ input: UnsafeRawPointer, _ output: UnsafeMutableRawPointer, _ batches: Int, _ counter: inout AES.Counter,
        _ hash: inout FieldElement, opening: Bool, rounds: Int
    ) {
        let keys = aes.roundKeys
        let k0 = keys[0], k1 = keys[1], k2 = keys[2], k3 = keys[3], k4 = keys[4], k5 = keys[5], k6 = keys[6], k7 = keys[7]
        let k8 = keys[8], k9 = keys[9], k10 = keys[10], k11 = keys[11], k12 = keys[12], k13 = keys[13], k14 = keys[14]
        let (lastKey, finalKey) = rounds == 10 ? (k9, k10) : rounds == 12 ? (k11, k12) : (k13, k14)
        let direct = directPowers, cross = crossPowers
        // The hash with its high half in lane 0, as `rev64` leaves the blocks it's added to.
        var y = SIMD2(hash.high, hash.low)
        var blocks = GroupCounter(counter)
        let lag = opening ? 0 : 2
        var batch = 0
        while batch < min(lag, batches) {
            var states = blocks.next()
            states.round(k0); states.round(k1); states.round(k2); states.round(k3); states.round(k4)
            states.round(k5); states.round(k6); states.round(k7); states.round(k8)
            if rounds >= 12 { states.round(k9); states.round(k10) }
            if rounds == 14 { states.round(k11); states.round(k12) }
            // Unsafe: group `batch`. Safe: `batch < batches`.
            unsafe states.finish(lastKey, finalKey, input + 128 &* batch, output + 128 &* batch)
            batch &+= 1
        }
        while batch < batches {
            // Unsafe: the start of the group hashed: this one's ciphertext, or one already written. Safe: `batch` is at
            // least `lag` and less than `batches`.
            let hashed = opening ? unsafe input + 128 &* batch : unsafe UnsafeRawPointer(output) + 128 &* (batch &- lag)
            var states = blocks.next()
            states.inOrder()
            states.round(k0)
            states.inOrder()
            // Unsafe (each load below): a block of that group.
            var sums = HashSums(unsafe Self.hashBlock(hashed, 1), direct: direct[6], cross: cross[6])
            states.inOrder(with: &sums)
            states.round(k1)
            states.inOrder(with: &sums)
            sums.add(unsafe Self.hashBlock(hashed, 2), direct: direct[5], cross: cross[5])
            states.inOrder(with: &sums)
            states.round(k2)
            states.inOrder(with: &sums)
            sums.add(unsafe Self.hashBlock(hashed, 3), direct: direct[4], cross: cross[4])
            states.inOrder(with: &sums)
            states.round(k3)
            states.inOrder(with: &sums)
            sums.add(unsafe Self.hashBlock(hashed, 4), direct: direct[3], cross: cross[3])
            states.inOrder(with: &sums)
            states.round(k4)
            states.inOrder(with: &sums)
            sums.add(unsafe Self.hashBlock(hashed, 5), direct: direct[2], cross: cross[2])
            states.inOrder(with: &sums)
            states.round(k5)
            states.inOrder(with: &sums)
            sums.add(unsafe Self.hashBlock(hashed, 6), direct: direct[1], cross: cross[1])
            states.inOrder(with: &sums)
            states.round(k6)
            states.inOrder(with: &sums)
            sums.add(unsafe Self.hashBlock(hashed, 7), direct: direct[0], cross: cross[0])
            states.inOrder(with: &sums)
            states.round(k7)
            states.inOrder(with: &sums)
            // The block that carries the hash so far, last: the chain from a group to the next is one product and the
            // reduction.
            sums.add(bytes_in_register(unsafe Self.hashBlock(hashed, 0) ^ y), direct: direct[7], cross: cross[7])
            states.inOrder(with: &sums)
            states.round(k8)
            states.inOrder(with: &sums)
            sums.fold()
            states.inOrder(with: &sums)
            if rounds >= 12 {
                states.round(k9)
                states.round(k10)
                states.inOrder(with: &sums)
            }
            y = bytes_in_register(sums.folded())
            if rounds == 14 {
                states.round(k11)
                states.round(k12)
            }
            // Unsafe: this group. Safe: `batch < batches`.
            unsafe states.finish(lastKey, finalKey, input + 128 &* batch, output + 128 &* batch)
            batch &+= 1
        }
        if !opening {
            var group = max(batches &- lag, 0)
            while group < batches {
                // Unsafe: a group already written. Safe: `group < batches`.
                y = unsafe Self.hashGroup(UnsafeRawPointer(output) + 128 &* group, y, direct, cross)
                group &+= 1
            }
        }
        counter.block = blocks.counterBlock
        hash = FieldElement(low: y[1], high: y[0])
    }

    /// GHASH over whole groups of eight blocks: each group's products against H⁸…H¹ summed, then reduced once.
    ///
    /// - Returns: Where it stopped: the start of the last fewer-than-128 bytes.
    func absorbBatches(_ bytes: RawSpan, into hash: inout FieldElement) -> Int {
        let batches = bytes.byteCount / 128
        guard batches > 0 else { return 0 }
        let direct = directPowers, cross = crossPowers
        let start = SIMD2(hash.high, hash.low)
        // Unsafe: the bytes' address, for the groups' unchecked loads. Safe: whole groups within `byteCount`, and it
        // doesn't outlive the closure.
        let y = bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return start }
            var y = start, batch = 0
            while batch < batches {
                y = unsafe Self.hashGroup(base + 128 &* batch, y, direct, cross)
                batch &+= 1
            }
            return y
        }
        hash = FieldElement(low: y[1], high: y[0])
        return batches &* 128
    }
    #endif
}
