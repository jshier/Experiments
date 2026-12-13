public import Bytes
#if HardwareCrypto && arch(arm64) && !Portable
internal import CBytesCrypto

/// All sixteen bytes reversed (`rev64`, then the halves swapped: `ext`): a GCM block as one big-endian 128-bit integer,
/// in two native 64-bit lanes (low, high).
@inline(__always)
func reverse16(_ bytes: SIMD16<UInt8>) -> SIMD2<UInt64> {
    let swapped = bytes_rev64(bytes)
    return bitCast(bytes_ext8(swapped, swapped), to: SIMD2<UInt64>.self)
}

/// The inverse of `reverse16`: two native lanes back to sixteen bytes in GCM's order.
@inline(__always)
func unreverse16(_ words: SIMD2<UInt64>) -> SIMD16<UInt8> {
    let swapped = bytes_rev64(bitCast(words, to: SIMD16<UInt8>.self))
    return bytes_ext8(swapped, swapped)
}
#endif

// AES-GCM (NIST SP 800-38D) with 96-bit nonces and 128-bit tags: TLS 1.3's `TLS_AES_128_GCM_SHA256` (the suite
// every implementation must support) and `TLS_AES_256_GCM_SHA384`.
//
// GHASH multiplies in GF(2¹²⁸). With `HardwareCrypto` (the default on Apple silicon) each product is three
// `pmull`s (Karatsuba) on the blocks byte-reversed into 128-bit integers, eight blocks are summed against H⁸…H¹
// before one reduction (Gueron and Kounavis's reflected method, its shift-XOR folds done as two more `pmull`s by
// 0xC2…: `reduceInVectors`; `reduce`, the same in scalar shifts and XORs, is the tests' reference). Elsewhere,
// BearSSL's `ghash_ctmul64` (`FieldElement.multiplyByIntegerProducts`: carry-less products from integer multiplies
// with holes between the bits), constant-time; SP 800-38D's bit-serial multiply remains as a reference for tests.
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
package struct FieldElement: Sendable, Equatable {
    @usableFromInline var low: UInt64
    @usableFromInline var high: UInt64

    @inlinable package init(low: UInt64, high: UInt64) {
        self.low = low
        self.high = high
    }

    /// A block's 16 bytes, at `offset` in `bytes`.
    @inlinable
    init(_ bytes: RawSpan, at offset: Int) {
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
public struct AESGCM: Sendable {
    @export(implementation) let aes: AES
    /// The hash key H = E(K, 0¹²⁸).
    @export(implementation) let hashKey: FieldElement
    #if HardwareCrypto && arch(arm64) && !Portable
    /// H¹…H⁹, for summing up to nine blocks' products before reducing once (eight in the long loops; a short
    /// message's last eight and the lengths block), and each one's halves XORed (Karatsuba's middle factor), in lane 0.
    let powers: InlineArray<9, SIMD2<UInt64>>
    let powerSums: InlineArray<9, SIMD2<UInt64>>
    #endif

    /// The longest message: 2³⁹ − 256 bits.
    /// (`Int.max` where that's less: on 32-bit platforms 2³⁶ − 32 doesn't fit.)
    public static var maximumMessageByteCount: Int { Int(clamping: (UInt64(1) &<< 36) &- 32) }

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
        hashKey = element
        #if HardwareCrypto && arch(arm64) && !Portable
        var powers = InlineArray<9, SIMD2<UInt64>>(repeating: .zero)
        var sums = InlineArray<9, SIMD2<UInt64>>(repeating: .zero)
        var power = element
        for index in 0..<9 {
            powers[index] = SIMD2(power.low, power.high)
            sums[index] = SIMD2(power.low ^ power.high, 0)
            power = AESGCM.multiply(power, element)
        }
        self.powers = powers
        powerSums = sums
        #endif
    }

    // MARK: Sealing and opening

    /// Encrypts `message` in place and returns the tag authenticating it and `aad`.
    ///
    /// - Parameters:
    ///   - message: The plaintext, replaced by the ciphertext.
    ///   - nonce: 12 bytes, never reused with this key.
    ///   - aad: Additional data authenticated but not encrypted (a record header).
    /// - Returns: The 16-byte tag.
    /// - Precondition: `nonce` is 12 bytes, and `message` is at most ``maximumMessageByteCount`` bytes.
    public func seal(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan) -> InlineArray<16, UInt8> {
        precondition(message.byteCount <= Self.maximumMessageByteCount, "AES-GCM messages are at most 2^36 - 32 bytes")
        #if HardwareCrypto && arch(arm64) && !Portable
        let j0 = Self.j0(nonce)
        var counter = AES.Counter(gcmJ0: j0)
        var hash = FieldElement.zero
        absorb(aad, into: &hash)
        // Unsafe: the message's memory for the stitched loop. Safe: the loop stays within `byteCount`, and the
        // pointer doesn't outlive the closure.
        let done = message.byteCount < 128 ? 0 : message.withUnsafeMutableBytes { buffer in
            unsafe sealBatches(buffer.baseAddress, count: buffer.count, counter: &counter, hash: &hash)
        }
        let messageByteCount = message.byteCount
        var rest = message._mutatingExtracting(done...)
        let stream = tailKeystream(blocks: (rest.byteCount &+ 15) &>> 4, counter: counter, j0: j0)
        // The ciphertext's blocks go to GHASH from registers, not reloaded from where they were just stored.
        var blocks = InlineArray<9, SIMD2<UInt64>>(repeating: .zero)
        let count = Self.sealTail(&rest, stream, into: &blocks)
        blocks[count] = SIMD2(UInt64(messageByteCount) &<< 3, UInt64(aad.byteCount) &<< 3)
        let y = absorbAggregated(blocks, count: count &+ 1, hash: SIMD2(hash.low, hash.high))
        return bitCast(unreverse16(y) ^ stream[0], to: InlineArray<16, UInt8>.self)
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
        let counter = AES.Counter(gcmJ0: j0)
        var counterState = counter
        var hash = FieldElement.zero
        absorb(aad, into: &hash)
        // Whole groups of eight blocks hashed and decrypted in one pass (stitched), and encrypted again below if the
        // tag doesn't match; the rest (under 128 bytes) hashed first and decrypted only once it does.
        // Unsafe: the message's memory for the stitched loop. Safe: the loop stays within `byteCount`, and the
        // pointer doesn't outlive the closure.
        let done = message.byteCount < 128 ? 0 : message.withUnsafeMutableBytes { buffer in
            unsafe openBatches(buffer.baseAddress, count: buffer.count, counter: &counterState, hash: &hash)
        }
        let messageByteCount = message.byteCount
        let stream = tailKeystream(blocks: (messageByteCount &- done &+ 15) &>> 4, counter: counterState, j0: j0)
        let y = absorbTail(message.bytes.extracting(done...), hash: hash, aadByteCount: aad.byteCount, messageByteCount: messageByteCount)
        let expected = bitCast(unreverse16(y) ^ stream[0], to: InlineArray<16, UInt8>.self)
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

    /// A message's last fewer-than-128 bytes take `blocks` (0…8) keystream blocks: those and E(K, J₀) (element 0)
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

    /// XORs the keystream's blocks 1… into `rest` (under 128 bytes): whole blocks as vectors, a last partial one as a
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
    /// field elements, for GHASH, from the registers that computed them; returns how many.
    @inline(__always)
    static func sealTail(
        _ rest: inout MutableRawSpan, _ stream: borrowing InlineArray<9, SIMD16<UInt8>>, into blocks: inout InlineArray<9, SIMD2<UInt64>>
    ) -> Int {
        let count = rest.byteCount
        var offset = 0, index = 0
        while count &- offset >= 16 {
            let block = rest.bytes.load(fromByteOffset: offset, as: SIMD16<UInt8>.self) ^ stream[1 &+ index]
            rest.storeBytes(of: block, toByteOffset: offset, as: SIMD16<UInt8>.self)
            blocks[index] = reverse16(block)
            offset &+= 16
            index &+= 1
        }
        if offset < count {
            let used = count &- offset
            let key = bitCast(stream[1 &+ index], to: SIMD2<UInt64>.self)
            let (low, high) = loadPaddedWords(rest.bytes, at: offset, count: used)
            let c0 = low ^ UInt64(littleEndian: key[0]), c1 = high ^ UInt64(littleEndian: key[1])
            storePartialWords(&rest, at: offset, count: used, c0, c1)
            // The padding's keystream masked off (GHASH pads with zeros): the low `used` bytes of (c0, c1) kept.
            let lowMask = UInt64.max &>> UInt64(truncatingIfNeeded: 64 &- 8 &* min(used, 8))
            let highMask = used > 8 ? UInt64.max &>> UInt64(truncatingIfNeeded: 128 &- 8 &* used) : 0
            // As `reverse16` of the padded block: bytes 8…15 read big-endian in lane 0, bytes 0…7 in lane 1.
            blocks[index] = SIMD2((c1 & highMask).byteSwapped, (c0 & lowMask).byteSwapped)
            index &+= 1
        }
        return index
    }

    /// GHASH's end: `ciphertext` (under 128 bytes, its last block padded with zeros) and the lengths block, with
    /// `hash` folded in, against Hᵏ…H¹ and reduced once.
    @inline(__always)
    func absorbTail(_ ciphertext: RawSpan, hash: FieldElement, aadByteCount: Int, messageByteCount: Int) -> SIMD2<UInt64> {
        var blocks = InlineArray<9, SIMD2<UInt64>>(repeating: .zero)
        let count = Self.gatherBlocks(ciphertext, into: &blocks)
        blocks[count] = SIMD2(UInt64(messageByteCount) &<< 3, UInt64(aadByteCount) &<< 3)
        return absorbAggregated(blocks, count: count &+ 1, hash: SIMD2(hash.low, hash.high))
    }

    /// The blocks of `bytes` (under 144 bytes) as field elements, the last padded with zeros; returns how many.
    @inline(__always)
    static func gatherBlocks(_ bytes: RawSpan, into blocks: inout InlineArray<9, SIMD2<UInt64>>) -> Int {
        var offset = 0, count = 0
        while bytes.byteCount &- offset >= 16 {
            blocks[count] = reverse16(bytes.load(fromByteOffset: offset, as: SIMD16<UInt8>.self))
            offset &+= 16
            count &+= 1
        }
        if offset < bytes.byteCount {
            blocks[count] = reverse16(loadPadded(bytes, at: offset, count: bytes.byteCount &- offset))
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
    /// Karatsuba's three products each, summed, and one reduction.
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
        var low = SIMD2<UInt64>.zero, middle = SIMD2<UInt64>.zero, high = SIMD2<UInt64>.zero
        for index in 0..<count {
            let x = index == 0 ? blocks[0] ^ hash : blocks[index]
            let power = count &- 1 &- index
            low ^= bytes_pmull_low(x, powers[power])
            high ^= bytes_pmull_high(x, powers[power])
            middle ^= bytes_pmull_low(x ^ AESGCM.swapped(x), powerSums[power])
        }
        return AESGCM.reduceInVectors(low: low, middle: middle, high: high)
    }
    #endif

    /// J₀ = nonce ‖ 0³¹ ‖ 1 as bytes, and the counter for the message, which starts at J₀ + 1.
    static func counterBlocks(_ nonce: RawSpan) -> (j0: InlineArray<16, UInt8>, counter: AES.Counter) {
        precondition(nonce.byteCount == 12, "AES-GCM nonces are 12 bytes here")
        var block = InlineArray<16, UInt8>(repeating: 0)
        for index in 0..<12 {
            block[index] = nonce.load(fromByteOffset: index, as: UInt8.self)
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
            let count = Self.gatherBlocks(bytes.extracting(offset...), into: &blocks)
            let y = absorbAggregated(blocks, count: count, hash: SIMD2(hash.low, hash.high))
            hash = FieldElement(low: y[0], high: y[1])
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
                padded[index] = bytes.load(fromByteOffset: offset &+ index, as: UInt8.self)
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
        let a = SIMD2(x.low, x.high), b = SIMD2(y.low, y.high)
        let product = reduceInVectors(
            low: bytes_pmull_low(a, b), middle: bytes_pmull_low(a ^ swapped(a), b ^ swapped(b)),
            high: bytes_pmull_high(a, b)
        )
        return FieldElement(low: product[0], high: product[1])
        #else
        return FieldElement.multiplyByIntegerProducts(x, y)
        #endif
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// The lanes of `x` swapped: one `ext`.
    @inline(__always)
    static func swapped(_ x: SIMD2<UInt64>) -> SIMD2<UInt64> { SIMD2(x[1], x[0]) }

    /// `reduce(low:middle:high:)` in vector instructions: the shift and the shift-XOR folds as two carry-less
    /// multiplications by 0xC200000000000000 (x⁶³ + x⁶² + x⁵⁷, the reflected polynomial's low terms).
    ///
    /// The scalar form's `(x₀ ≪ 63) ⊕ (x₀ ≪ 62) ⊕ (x₀ ≪ 57)` and `(x₀ ≫ 1) ⊕ (x₀ ≫ 2) ⊕ (x₀ ≫ 7)` are the low and
    /// high halves of x₀ × c; folding twice, swapping halves between: T = L × c, M = swap(L) ⊕ T, U = M × c, and
    /// the result is H ⊕ swap(M) ⊕ U.
    @inline(__always)
    package static func reduceInVectors(low: SIMD2<UInt64>, middle: SIMD2<UInt64>, high: SIMD2<UInt64>) -> SIMD2<UInt64> {
        let middle = middle ^ low ^ high
        // The 256-bit product as two halves: L = (x₀, x₁), H = (x₂, x₃).
        var l = low ^ SIMD2(0, middle[0])
        var h = high ^ SIMD2(middle[1], 0)
        // Shifted left by one: the product of two reflected elements is the reflected product shifted right by one.
        h = h &<< 1 | SIMD2(l[1] &>> 63, h[0] &>> 63)
        l = l &<< 1 | SIMD2(0, l[0] &>> 63)
        let c = SIMD2<UInt64>(0xC200_0000_0000_0000, 0)
        let t = bytes_pmull_low(l, c)
        let m = swapped(l) ^ t
        let u = bytes_pmull_low(m, c)
        return h ^ swapped(m) ^ u
    }

    /// Reduces a 256-bit carry-less product, given as Karatsuba's three partial products (`middle` not yet
    /// corrected by the other two), to a field element, in the order of `FieldElement` (lane 0 low).
    ///
    /// The product of two bit-reflected elements is the reflected product shifted right by one, so it's shifted
    /// left by one first; then the reflected reduction modulo x¹²⁸ + x⁷ + x² + x + 1, in shifts and XORs.
    @inline(__always)
    package static func reduce(low: SIMD2<UInt64>, middle: SIMD2<UInt64>, high: SIMD2<UInt64>) -> SIMD2<UInt64> {
        let middle = middle ^ low ^ high
        var x0 = low[0], x1 = low[1] ^ middle[0], x2 = high[0] ^ middle[1], x3 = high[1]
        x3 = x3 &<< 1 | x2 &>> 63
        x2 = x2 &<< 1 | x1 &>> 63
        x1 = x1 &<< 1 | x0 &>> 63
        x0 = x0 &<< 1
        let d = x1 ^ (x0 &<< 63) ^ (x0 &<< 62) ^ (x0 &<< 57)
        let e0 = x0 &>> 1 | d &<< 63, e1 = d &>> 1
        let f0 = x0 &>> 2 | d &<< 62, f1 = d &>> 2
        let g0 = x0 &>> 7 | d &<< 57, g1 = d &>> 7
        let h0 = x0 ^ e0 ^ f0 ^ g0, h1 = d ^ e1 ^ f1 ^ g1
        return SIMD2(x2 ^ h0, x3 ^ h1)
    }

    /// Encrypts whole groups of eight blocks of `base` in place and hashes the ciphertext, in one pass: each
    /// group's AES rounds interleaved with GHASH over the previous group's ciphertext (already in memory, in L1),
    /// one block per round, so the AES and carry-less multiply units work at once. Separately, counter mode and
    /// GHASH took 61 and 107 µs per MB.
    ///
    /// - Returns: The bytes done: a multiple of 128.
    @unsafe @inline(never)
    func sealBatches(_ base: UnsafeMutableRawPointer?, count: Int, counter: inout AES.Counter, hash: inout FieldElement) -> Int {
        let batches = count / 128
        guard batches > 0, let base = unsafe base else { return 0 }
        let keys = aes.roundKeys
        let k0 = keys[0], k1 = keys[1], k2 = keys[2], k3 = keys[3], k4 = keys[4], k5 = keys[5], k6 = keys[6], k7 = keys[7]
        let k8 = keys[8], k9 = keys[9], k10 = keys[10], k11 = keys[11], k12 = keys[12], k13 = keys[13], k14 = keys[14]
        let rounds = aes.rounds
        let p = powers, s = powerSums
        var y = SIMD2(hash.low, hash.high)
        // GCM's counter: the block's words byte-swapped to native, so the last is the counter.
        var native = bytes_rev32(bitCast(counter.block, to: SIMD16<UInt8>.self))
        var low = SIMD2<UInt64>.zero, middle = SIMD2<UInt64>.zero, high = SIMD2<UInt64>.zero

        /// One block of the previous group into the sums (`first` adds the running hash).
        @inline(__always) func accumulate(_ previous: UnsafeRawPointer, _ index: Int, _ first: Bool) {
            // Unsafe: an unchecked load. Safe: `previous` is a whole group already written, within `count`.
            var x = reverse16(unsafe previous.loadUnaligned(fromByteOffset: 16 &* index, as: SIMD16<UInt8>.self))
            if first { x ^= y }
            let power = 7 &- index
            low ^= bytes_pmull_low(x, p[power])
            high ^= bytes_pmull_high(x, p[power])
            middle ^= bytes_pmull_low(x ^ AESGCM.swapped(x), s[power])
        }

        for batch in 0...batches {
            let hashing = batch > 0
            // Unsafe: the previous group's start (the buffer's start for the first batch, which doesn't read it: no
            // pointer before the buffer is formed). Safe: within the buffer, and read only when `hashing`.
            let previous = unsafe UnsafeRawPointer(base + 128 &* max(batch &- 1, 0))
            low = .zero; middle = .zero; high = .zero
            if batch == batches {
                // The last group's hash, alone.
                for index in 0..<8 {
                    unsafe accumulate(previous, index, index == 0)
                }
                y = AESGCM.reduceInVectors(low: low, middle: middle, high: high)
                break
            }
            var b0 = bytes_rev32_words(native)
            var b1 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 1))
            var b2 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 2))
            var b3 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 3))
            var b4 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 4))
            var b5 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 5))
            var b6 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 6))
            var b7 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 7))
            native &+= SIMD4(0, 0, 0, 8)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k0); if hashing { unsafe accumulate(previous, 0, true) }
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k1); if hashing { unsafe accumulate(previous, 1, false) }
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k2); if hashing { unsafe accumulate(previous, 2, false) }
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k3); if hashing { unsafe accumulate(previous, 3, false) }
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k4); if hashing { unsafe accumulate(previous, 4, false) }
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k5); if hashing { unsafe accumulate(previous, 5, false) }
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k6); if hashing { unsafe accumulate(previous, 6, false) }
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k7); if hashing { unsafe accumulate(previous, 7, false) }
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k8)
            if hashing { y = AESGCM.reduceInVectors(low: low, middle: middle, high: high) }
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
            // Unsafe: in-place loads and stores of this group. Safe: `128 × (batch + 1) <= count`.
            let block = unsafe base + 128 &* batch
            unsafe AES.finish(b0, lastKey, finalKey, block, block)
            unsafe AES.finish(b1, lastKey, finalKey, block + 16, block + 16)
            unsafe AES.finish(b2, lastKey, finalKey, block + 32, block + 32)
            unsafe AES.finish(b3, lastKey, finalKey, block + 48, block + 48)
            unsafe AES.finish(b4, lastKey, finalKey, block + 64, block + 64)
            unsafe AES.finish(b5, lastKey, finalKey, block + 80, block + 80)
            unsafe AES.finish(b6, lastKey, finalKey, block + 96, block + 96)
            unsafe AES.finish(b7, lastKey, finalKey, block + 112, block + 112)
        }
        counter.block = bitCast(bytes_rev32_words(native), to: SIMD2<UInt64>.self)
        hash = FieldElement(low: y[0], high: y[1])
        return batches &* 128
    }

    /// Hashes and decrypts whole groups of eight blocks of `base` in place, in one pass: each group's ciphertext
    /// hashed (one block per AES round, read before the group is overwritten) while its keystream is made, so the
    /// AES and carry-less multiply units work at once, as in ``sealBatches(_:count:counter:hash:)``.
    ///
    /// - Returns: The bytes done: a multiple of 128.
    @unsafe @inline(never)
    func openBatches(_ base: UnsafeMutableRawPointer?, count: Int, counter: inout AES.Counter, hash: inout FieldElement) -> Int {
        let batches = count / 128
        guard batches > 0, let base = unsafe base else { return 0 }
        let keys = aes.roundKeys
        let k0 = keys[0], k1 = keys[1], k2 = keys[2], k3 = keys[3], k4 = keys[4], k5 = keys[5], k6 = keys[6], k7 = keys[7]
        let k8 = keys[8], k9 = keys[9], k10 = keys[10], k11 = keys[11], k12 = keys[12], k13 = keys[13], k14 = keys[14]
        let rounds = aes.rounds
        let p = powers, s = powerSums
        var y = SIMD2(hash.low, hash.high)
        // GCM's counter: the block's words byte-swapped to native, so the last is the counter.
        var native = bytes_rev32(bitCast(counter.block, to: SIMD16<UInt8>.self))
        var low = SIMD2<UInt64>.zero, middle = SIMD2<UInt64>.zero, high = SIMD2<UInt64>.zero

        /// One ciphertext block of the group at `group` into the sums (`first` adds the running hash).
        @inline(__always) func accumulate(_ group: UnsafeRawPointer, _ index: Int, _ first: Bool) {
            // Unsafe: an unchecked load. Safe: `group` is a whole group within `count`, not yet decrypted.
            var x = reverse16(unsafe group.loadUnaligned(fromByteOffset: 16 &* index, as: SIMD16<UInt8>.self))
            if first { x ^= y }
            let power = 7 &- index
            low ^= bytes_pmull_low(x, p[power])
            high ^= bytes_pmull_high(x, p[power])
            middle ^= bytes_pmull_low(x ^ AESGCM.swapped(x), s[power])
        }

        for batch in 0..<batches {
            // Unsafe: this group's start. Safe: `128 × (batch + 1) <= count`.
            let block = unsafe base + 128 &* batch
            let ciphertext = UnsafeRawPointer(block)
            low = .zero; middle = .zero; high = .zero
            var b0 = bytes_rev32_words(native)
            var b1 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 1))
            var b2 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 2))
            var b3 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 3))
            var b4 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 4))
            var b5 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 5))
            var b6 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 6))
            var b7 = bytes_rev32_words(native &+ SIMD4(0, 0, 0, 7))
            native &+= SIMD4(0, 0, 0, 8)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k0); unsafe accumulate(ciphertext, 0, true)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k1); unsafe accumulate(ciphertext, 1, false)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k2); unsafe accumulate(ciphertext, 2, false)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k3); unsafe accumulate(ciphertext, 3, false)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k4); unsafe accumulate(ciphertext, 4, false)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k5); unsafe accumulate(ciphertext, 5, false)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k6); unsafe accumulate(ciphertext, 6, false)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k7); unsafe accumulate(ciphertext, 7, false)
            AES.round8(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7, k8)
            y = AESGCM.reduceInVectors(low: low, middle: middle, high: high)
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
            // Unsafe: in-place loads and stores of this group, after it's hashed. Safe: within the group, above.
            unsafe AES.finish(b0, lastKey, finalKey, block, block)
            unsafe AES.finish(b1, lastKey, finalKey, block + 16, block + 16)
            unsafe AES.finish(b2, lastKey, finalKey, block + 32, block + 32)
            unsafe AES.finish(b3, lastKey, finalKey, block + 48, block + 48)
            unsafe AES.finish(b4, lastKey, finalKey, block + 64, block + 64)
            unsafe AES.finish(b5, lastKey, finalKey, block + 80, block + 80)
            unsafe AES.finish(b6, lastKey, finalKey, block + 96, block + 96)
            unsafe AES.finish(b7, lastKey, finalKey, block + 112, block + 112)
        }
        counter.block = bitCast(bytes_rev32_words(native), to: SIMD2<UInt64>.self)
        hash = FieldElement(low: y[0], high: y[1])
        return batches &* 128
    }

    /// GHASH over whole groups of eight blocks: each group's products against H⁸…H¹ summed, then reduced once.
    ///
    /// - Returns: Where it stopped: the start of the last fewer-than-128 bytes.
    func absorbBatches(_ bytes: RawSpan, into hash: inout FieldElement) -> Int {
        var offset = 0
        guard bytes.byteCount >= 128 else { return 0 }
        let p = powers, s = powerSums
        var y = SIMD2(hash.low, hash.high)
        // Checked loads, kept: they cost 9 compares and 9 branches in this 171-instruction loop, but read through a typed
        // view of 128-byte batches (`RawSpan.chunks(of:)`, no checks) LLVM moved Karatsuba's middle XOR into general
        // registers: 173 instructions, 22 lane moves against 14 (2026-11-25).
        while bytes.byteCount &- offset >= 128 {
            var low = SIMD2<UInt64>.zero, middle = SIMD2<UInt64>.zero, high = SIMD2<UInt64>.zero
            @inline(__always) func accumulate(_ x: SIMD2<UInt64>, _ power: Int) {
                low ^= bytes_pmull_low(x, p[power])
                high ^= bytes_pmull_high(x, p[power])
                // Lane 0 of x ⊕ swap(x) is x's halves XORed: Karatsuba's middle factor, with one `ext`.
                middle ^= bytes_pmull_low(x ^ AESGCM.swapped(x), s[power])
            }
            @inline(__always) func block(_ index: Int) -> SIMD2<UInt64> {
                reverse16(bytes.load(fromByteOffset: offset &+ 16 &* index, as: SIMD16<UInt8>.self))
            }
            accumulate(block(0) ^ y, 7)
            accumulate(block(1), 6)
            accumulate(block(2), 5)
            accumulate(block(3), 4)
            accumulate(block(4), 3)
            accumulate(block(5), 2)
            accumulate(block(6), 1)
            accumulate(block(7), 0)
            y = AESGCM.reduceInVectors(low: low, middle: middle, high: high)
            offset &+= 128
        }
        hash = FieldElement(low: y[0], high: y[1])
        return offset
    }
    #endif
}
