public import Bytes

/// ChaCha20-Poly1305 (RFC 8439), the AEAD of TLS 1.3's `TLS_CHACHA20_POLY1305_SHA256`: encrypts and
/// authenticates in place, allocating nothing.
///
/// ```swift
/// let aead = ChaCha20Poly1305(key: key)                       // 32 bytes
/// let tag = aead.seal(&message, nonce: nonce, authenticating: header)   // encrypts `message` in place
/// try aead.open(&message, nonce: nonce, authenticating: header, tag: tag.span.bytes)  // throws `.mismatch` if forged
/// ```
///
/// ChaCha20 runs several blocks at a time in vector lanes. With the `HardwareCrypto` trait it keeps every word twice, in the halves of
/// a 64-bit lane, so that an XOR and its rotation are one `xar`: four or eight blocks a pass (`ChaCha20Pairs.swift`), Poly1305's
/// products made between the rounds. Elsewhere one block takes a lane of 16 state words (`SIMD8<UInt32>`, then `SIMD4<UInt32>`), and a
/// 4×4 transpose per group of words puts each block's keystream back in order. Poly1305 works in radix 2^64 with
/// 64 × 64 → 128-bit multiplies, as OpenSSL's 64-bit code.
///
/// Security: tested against all of Project Wycheproof's vectors for this AEAD (RFC 8439 §2.8.2's is its first) and
/// CryptoKit; no table lookup or branch depends on the key or data (Poly1305's carries are 128-bit sums: written as
/// `Bool`s they compiled to branches in some inlined copies; checked with `Tools/calls --branches` on `seal`, `open`,
/// and `ChaCha20.seal`/`open`, 2026-11-29), and the tag is compared in constant time.
///
/// Opening leaves a forged message as it was: short messages (up to 511 bytes) are authenticated before anything is decrypted; longer ones are decrypted while they're authenticated and encrypted back if the tag doesn't match, so don't read the buffer from elsewhere during the call.
/// A message is at most 2³² − 1 blocks (RFC 8439's limit, which keeps the 32-bit block counter from wrapping). Not
/// independently audited.
public struct ChaCha20Poly1305: Sendable, BitwiseCopyable {
    /// The longest message: 2³² − 1 blocks of 64 bytes (block 0 makes the Poly1305 key), or `Int.max` where that's less
    /// (32-bit platforms, where the product would overflow).
    package static var maximumMessageByteCount: Int { Int(clamping: UInt64(UInt32.max) &* 64) }

    /// The key, as eight little-endian words.
    let key: InlineArray<8, UInt32>

    // `init`, `seal`, and `open` are not inlinable: measured, per-key or per-message work. (Inlined with all they
    // call, a seal took 10 instructions more at 0, 64, and 1,350 bytes: CryptoComparison/RESULTS.md, 2026-12-21.)

    /// Creates an AEAD with a 32-byte key.
    ///
    /// - Precondition: `key` is 32 bytes.
    public init(key: RawSpan) {
        precondition(key.byteCount == 32, "ChaCha20-Poly1305 keys are 32 bytes")
        var words = InlineArray<8, UInt32>(repeating: 0)
        var reader = AlignedBytesReader(key)
        for index in 0..<8 {
            words[index] = try! reader.read(Byte4.self, .littleEndian) // Can't throw: 32 bytes, checked above.
        }
        self.key = words
        secureZero(&words)
    }

    /// Clears the key with a store the optimizer keeps, and what the cipher's calls left of it on the stack (``eraseDeadStack(depth:)``): once it's of no
    /// use any more. The cipher can't be used afterwards; copies of it aren't reached.
    public mutating func wipe() {
        secureZero(&self)
        eraseDeadStack()
    }

    /// The nonce's three little-endian words.
    ///
    /// - Precondition: `nonce` is 12 bytes.
    @inline(__always)
    static func nonceWords(_ nonce: RawSpan) -> (UInt32, UInt32, UInt32) {
        precondition(nonce.byteCount == 12, "ChaCha20-Poly1305 nonces are 12 bytes")
        var reader = AlignedBytesReader(nonce)
        // Can't throw: 12 bytes, checked above.
        return (try! reader.read(Byte4.self, .littleEndian), try! reader.read(Byte4.self, .littleEndian), try! reader.read(Byte4.self, .littleEndian))
    }

    /// Encrypts `message` in place and returns the tag authenticating it and `aad`.
    ///
    /// - Parameters:
    ///   - message: The plaintext, replaced by the ciphertext.
    ///   - nonce: 12 bytes, never reused with this key.
    ///   - aad: Additional data authenticated but not encrypted (a record header).
    /// - Returns: The 16-byte tag.
    /// - Precondition: `message` is at most 2³² − 1 blocks of 64 bytes, and `nonce` is 12 bytes.
    public func seal(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan) -> InlineArray<16, UInt8> {
        precondition(message.byteCount <= Self.maximumMessageByteCount, "ChaCha20-Poly1305 messages are at most 2^32 - 1 blocks")
        let (n0, n1, n2) = Self.nonceWords(nonce)
        let count = message.byteCount
        #if HardwareCrypto && arch(arm64) && !Portable
        if ChaCha20.hasXAR, count >= 1 { return sealPairs(&message, nonce: (n0, n1, n2), authenticating: aad) }
        #endif
        if count >= 1, count <= 192 {
            // The Poly1305 key (block 0) and the keystream (blocks 1–3) in one vector pass.
            let blocks = ChaCha20.blocks4(key: key, counter: 0, nonce: (n0, n1, n2))
            var mac = Poly1305(r: blocks[0], s: blocks[1])
            mac.blocks(aad)
            ChaCha20.xorChunks(&message, from: 0, count: count, blocks, first: 4)
            mac.blocks(message.bytes)
            mac.lengths(aad: aad.byteCount, ciphertext: count)
            return mac.tag()
        }
        let (r, s) = ChaCha20.keyBlock(key: key, counter: 0, nonce: (n0, n1, n2))
        var mac = Poly1305(r: r, s: s)
        mac.blocks(aad)
        // Stitched from one eight-block batch on; shorter messages in two passes (the stitched path's split
        // tail cost 180 instructions more per 64-byte seal).
        if message.byteCount >= 512 {
            ChaCha20.seal(&message, key: key, counter: 1, nonce: (n0, n1, n2), mac: &mac)
        } else {
            Self.xorShort(&message, key: key, nonce: (n0, n1, n2))
            mac.blocks(message.bytes)
        }
        mac.lengths(aad: aad.byteCount, ciphertext: message.byteCount)
        return mac.tag()
    }

    /// Checks the tag of `message` (ciphertext) and `aad`, then decrypts `message` in place.
    ///
    /// - Parameters:
    ///   - message: The ciphertext, replaced by the plaintext.
    ///   - nonce: The 12 bytes it was sealed with.
    ///   - aad: The additional data it was sealed with.
    ///   - tag: The 16-byte tag.
    /// - Throws: ``BytesError/mismatch`` if the tag doesn't match; ``BytesError/invalidValue`` if `tag` isn't 16
    ///   bytes or the message is longer than 2³² − 1 blocks of 64 bytes. `message` is then unchanged.
    /// - Precondition: `nonce` is 12 bytes.
    public func open(
        _ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan, tag: RawSpan
    ) throws(BytesError) {
        guard tag.byteCount == 16, message.byteCount <= Self.maximumMessageByteCount else { throw .invalidValue }
        let (n0, n1, n2) = Self.nonceWords(nonce)
        let count = message.byteCount
        #if HardwareCrypto && arch(arm64) && !Portable
        if ChaCha20.hasXAR, count >= 1 { return try openPairs(&message, nonce: (n0, n1, n2), authenticating: aad, tag: tag) }
        #endif
        if count >= 1, count <= 192 {
            // The Poly1305 key (block 0) and the keystream (blocks 1–3) in one vector pass; decrypted once checked.
            let blocks = ChaCha20.blocks4(key: key, counter: 0, nonce: (n0, n1, n2))
            var mac = Poly1305(r: blocks[0], s: blocks[1])
            mac.blocks(aad)
            mac.blocks(message.bytes)
            mac.lengths(aad: aad.byteCount, ciphertext: count)
            let expected = mac.tag()
            guard constantTimeEquals(expected.span.bytes, tag) else { throw .mismatch }
            ChaCha20.xorChunks(&message, from: 0, count: count, blocks, first: 4)
            return
        }
        let (r, s) = ChaCha20.keyBlock(key: key, counter: 0, nonce: (n0, n1, n2))
        var mac = Poly1305(r: r, s: s)
        mac.blocks(aad)
        // From one eight-block batch on, decrypted while authenticated (stitched), and re-encrypted below if
        // the tag doesn't match; shorter messages authenticated first.
        let stitched = message.byteCount >= 512
        if stitched {
            ChaCha20.open(&message, key: key, counter: 1, nonce: (n0, n1, n2), mac: &mac)
        } else {
            mac.blocks(message.bytes)
        }
        mac.lengths(aad: aad.byteCount, ciphertext: message.byteCount)
        let expected = mac.tag()
        guard constantTimeEquals(expected.span.bytes, tag) else {
            // XOR again with the same keystream: the ciphertext, as it was.
            if stitched { ChaCha20.xor(&message, key: key, counter: 1, nonce: (n0, n1, n2)) }
            throw .mismatch
        }
        if !stitched { Self.xorShort(&message, key: key, nonce: (n0, n1, n2)) }
    }

    /// A message under 512 bytes XORed with the keystream from block 1: up to 256 bytes in one four-block vector
    /// pass, more through ``ChaCha20/xor(_:key:counter:nonce:)``.
    @inline(__always)
    static func xorShort(_ message: inout MutableRawSpan, key: InlineArray<8, UInt32>, nonce: (UInt32, UInt32, UInt32)) {
        let count = message.byteCount
        guard count > 0 else { return }
        if count <= 256 {
            let blocks = ChaCha20.blocks4(key: key, counter: 1, nonce: nonce)
            ChaCha20.xorChunks(&message, from: 0, count: count, blocks, first: 0)
        } else {
            ChaCha20.xor(&message, key: key, counter: 1, nonce: nonce)
        }
    }
}

/// The ChaCha20 stream cipher (RFC 8439, 2.3 and 2.4).
package enum ChaCha20 {
    /// "expand 32-byte k".
    static var constants: (UInt32, UInt32, UInt32, UInt32) { (0x6170_7865, 0x3320_646E, 0x7962_2D32, 0x6B20_6574) }

    /// Block `counter`'s first 32 bytes as four little-endian words each (the Poly1305 key: r, then s), in scalar
    /// code: four independent quarter rounds of one-cycle operations, a shorter chain than the vector pass's (an
    /// empty message sealed in 0.183 µs with this, 0.295 with the key from a vector pass), and it overlaps a short
    /// message's vector keystream.
    @inline(__always)
    static func keyBlock(key: InlineArray<8, UInt32>, counter: UInt32, nonce: (UInt32, UInt32, UInt32)) -> (SIMD4<UInt32>, SIMD4<UInt32>) {
        let c = constants
        // Locals, not an array: the sixteen words stay in registers.
        var x0 = c.0, x1 = c.1, x2 = c.2, x3 = c.3, x4 = key[0], x5 = key[1], x6 = key[2], x7 = key[3]
        var x8 = key[4], x9 = key[5], x10 = key[6], x11 = key[7], x12 = counter, x13 = nonce.0, x14 = nonce.1, x15 = nonce.2
        for _ in 0..<10 {
            quarterRounds(&x0, &x1, &x2, &x3, &x4, &x5, &x6, &x7, &x8, &x9, &x10, &x11, &x12, &x13, &x14, &x15)
            quarterRounds(&x0, &x1, &x2, &x3, &x5, &x6, &x7, &x4, &x10, &x11, &x8, &x9, &x15, &x12, &x13, &x14)
        }
        return (SIMD4(x0 &+ c.0, x1 &+ c.1, x2 &+ c.2, x3 &+ c.3), SIMD4(x4 &+ key[0], x5 &+ key[1], x6 &+ key[2], x7 &+ key[3]))
    }

    /// The first two words of a keystream block, the first in the low half: ``keyBlock(key:counter:nonce:)`` without what only the
    /// other words need, for QUIC's header protection masks.
    @inline(__always)
    static func firstWords(key: InlineArray<8, UInt32>, counter: UInt32, nonce: (UInt32, UInt32, UInt32)) -> UInt64 {
        let c = constants
        var x0 = c.0, x1 = c.1, x2 = c.2, x3 = c.3, x4 = key[0], x5 = key[1], x6 = key[2], x7 = key[3]
        var x8 = key[4], x9 = key[5], x10 = key[6], x11 = key[7], x12 = counter, x13 = nonce.0, x14 = nonce.1, x15 = nonce.2
        for _ in 0..<9 {
            quarterRounds(&x0, &x1, &x2, &x3, &x4, &x5, &x6, &x7, &x8, &x9, &x10, &x11, &x12, &x13, &x14, &x15)
            quarterRounds(&x0, &x1, &x2, &x3, &x5, &x6, &x7, &x4, &x10, &x11, &x8, &x9, &x15, &x12, &x13, &x14)
        }
        quarterRounds(&x0, &x1, &x2, &x3, &x4, &x5, &x6, &x7, &x8, &x9, &x10, &x11, &x12, &x13, &x14, &x15)
        // The last diagonals, two of the four, as far as words 0 and 1 go.
        x0 = x0 &+ x5
        x1 = x1 &+ x6
        x10 = x10 &+ (x15 ^ x0).rotatedLeft(by: 16)
        x11 = x11 &+ (x12 ^ x1).rotatedLeft(by: 16)
        x0 = x0 &+ (x5 ^ x10).rotatedLeft(by: 12)
        x1 = x1 &+ (x6 ^ x11).rotatedLeft(by: 12)
        return UInt64(x0 &+ c.0) | UInt64(x1 &+ c.1) &<< 32
    }

    /// Four quarter rounds of one block in scalar code, step by step.
    @inline(__always)
    static func quarterRounds(
        _ a0: inout UInt32, _ a1: inout UInt32, _ a2: inout UInt32, _ a3: inout UInt32, _ b0: inout UInt32, _ b1: inout UInt32,
        _ b2: inout UInt32, _ b3: inout UInt32, _ c0: inout UInt32, _ c1: inout UInt32, _ c2: inout UInt32, _ c3: inout UInt32,
        _ d0: inout UInt32, _ d1: inout UInt32, _ d2: inout UInt32, _ d3: inout UInt32
    ) {
        a0 &+= b0; a1 &+= b1; a2 &+= b2; a3 &+= b3
        d0 = (d0 ^ a0).rotatedLeft(by: 16); d1 = (d1 ^ a1).rotatedLeft(by: 16); d2 = (d2 ^ a2).rotatedLeft(by: 16); d3 = (d3 ^ a3).rotatedLeft(by: 16)
        c0 &+= d0; c1 &+= d1; c2 &+= d2; c3 &+= d3
        b0 = (b0 ^ c0).rotatedLeft(by: 12); b1 = (b1 ^ c1).rotatedLeft(by: 12); b2 = (b2 ^ c2).rotatedLeft(by: 12); b3 = (b3 ^ c3).rotatedLeft(by: 12)
        a0 &+= b0; a1 &+= b1; a2 &+= b2; a3 &+= b3
        d0 = (d0 ^ a0).rotatedLeft(by: 8); d1 = (d1 ^ a1).rotatedLeft(by: 8); d2 = (d2 ^ a2).rotatedLeft(by: 8); d3 = (d3 ^ a3).rotatedLeft(by: 8)
        c0 &+= d0; c1 &+= d1; c2 &+= d2; c3 &+= d3
        b0 = (b0 ^ c0).rotatedLeft(by: 7); b1 = (b1 ^ c1).rotatedLeft(by: 7); b2 = (b2 ^ c2).rotatedLeft(by: 7); b3 = (b3 ^ c3).rotatedLeft(by: 7)
    }

    @inline(__always)
    static func rotate(_ x: SIMD4<UInt32>, _ n: UInt32) -> SIMD4<UInt32> {
        x &<< SIMD4(repeating: n) | x &>> SIMD4(repeating: 32 &- n)
    }

    // Rotating by 8 as a byte shuffle (one `tbl` instead of `shl` + `usra`) was measured and reverted (2026-11-18):
    // the eight-block state fills all 32 vector registers, so the shuffle's index vector was rebuilt every round
    // (`dup`, `mov.b`, `zip1`), and the double round grew from 264 to 323 instructions.
    @inline(__always)
    static func rotate(_ x: SIMD8<UInt32>, _ n: UInt32) -> SIMD8<UInt32> {
        x &<< SIMD8(repeating: n) | x &>> SIMD8(repeating: 32 &- n)
    }

    /// XORs `message` with the keystream from block `counter` on: eight blocks at a time, then four, then the
    /// rest one block at a time.
    static func xor(_ message: inout MutableRawSpan, key: InlineArray<8, UInt32>, counter: UInt32, nonce: (UInt32, UInt32, UInt32)) {
        let c = constants
        let count = message.byteCount
        var offset = 0
        var blockCounter = counter
        let k0 = SIMD4(repeating: key[0]), k1 = SIMD4(repeating: key[1]), k2 = SIMD4(repeating: key[2]), k3 = SIMD4(repeating: key[3])
        let k4 = SIMD4(repeating: key[4]), k5 = SIMD4(repeating: key[5]), k6 = SIMD4(repeating: key[6]), k7 = SIMD4(repeating: key[7])
        let n0 = SIMD4(repeating: nonce.0), n1 = SIMD4(repeating: nonce.1), n2 = SIMD4(repeating: nonce.2)
        let c0 = SIMD4(repeating: c.0), c1 = SIMD4(repeating: c.1), c2 = SIMD4(repeating: c.2), c3 = SIMD4(repeating: c.3)
        let lanes = SIMD4<UInt32>(0, 1, 2, 3)
        // Eight blocks at a time, then four: each quarter round's steps depend on the one before, and four
        // blocks' worth (four chains) kept the vector pipes half busy. The 16 state words of 8 lanes are two
        // registers each: all 32, so the constants and key are splatted again at the end.
        let eightLanes = SIMD8<UInt32>(0, 1, 2, 3, 4, 5, 6, 7)
        while count &- offset >= 512 {
            let counters = SIMD8(repeating: blockCounter) &+ eightLanes
            var x0 = SIMD8(repeating: c.0), x1 = SIMD8(repeating: c.1), x2 = SIMD8(repeating: c.2), x3 = SIMD8(repeating: c.3)
            var x4 = SIMD8(repeating: key[0]), x5 = SIMD8(repeating: key[1]), x6 = SIMD8(repeating: key[2]), x7 = SIMD8(repeating: key[3])
            var x8 = SIMD8(repeating: key[4]), x9 = SIMD8(repeating: key[5]), x10 = SIMD8(repeating: key[6]), x11 = SIMD8(repeating: key[7])
            var x12 = counters, x13 = SIMD8(repeating: nonce.0), x14 = SIMD8(repeating: nonce.1), x15 = SIMD8(repeating: nonce.2)
            for _ in 0..<10 {
                x0 &+= x4; x12 ^= x0; x12 = rotate(x12, 16); x8 &+= x12; x4 ^= x8; x4 = rotate(x4, 12)
                x0 &+= x4; x12 ^= x0; x12 = rotate(x12, 8); x8 &+= x12; x4 ^= x8; x4 = rotate(x4, 7)
                x1 &+= x5; x13 ^= x1; x13 = rotate(x13, 16); x9 &+= x13; x5 ^= x9; x5 = rotate(x5, 12)
                x1 &+= x5; x13 ^= x1; x13 = rotate(x13, 8); x9 &+= x13; x5 ^= x9; x5 = rotate(x5, 7)
                x2 &+= x6; x14 ^= x2; x14 = rotate(x14, 16); x10 &+= x14; x6 ^= x10; x6 = rotate(x6, 12)
                x2 &+= x6; x14 ^= x2; x14 = rotate(x14, 8); x10 &+= x14; x6 ^= x10; x6 = rotate(x6, 7)
                x3 &+= x7; x15 ^= x3; x15 = rotate(x15, 16); x11 &+= x15; x7 ^= x11; x7 = rotate(x7, 12)
                x3 &+= x7; x15 ^= x3; x15 = rotate(x15, 8); x11 &+= x15; x7 ^= x11; x7 = rotate(x7, 7)
                x0 &+= x5; x15 ^= x0; x15 = rotate(x15, 16); x10 &+= x15; x5 ^= x10; x5 = rotate(x5, 12)
                x0 &+= x5; x15 ^= x0; x15 = rotate(x15, 8); x10 &+= x15; x5 ^= x10; x5 = rotate(x5, 7)
                x1 &+= x6; x12 ^= x1; x12 = rotate(x12, 16); x11 &+= x12; x6 ^= x11; x6 = rotate(x6, 12)
                x1 &+= x6; x12 ^= x1; x12 = rotate(x12, 8); x11 &+= x12; x6 ^= x11; x6 = rotate(x6, 7)
                x2 &+= x7; x13 ^= x2; x13 = rotate(x13, 16); x8 &+= x13; x7 ^= x8; x7 = rotate(x7, 12)
                x2 &+= x7; x13 ^= x2; x13 = rotate(x13, 8); x8 &+= x13; x7 ^= x8; x7 = rotate(x7, 7)
                x3 &+= x4; x14 ^= x3; x14 = rotate(x14, 16); x9 &+= x14; x4 ^= x9; x4 = rotate(x4, 12)
                x3 &+= x4; x14 ^= x3; x14 = rotate(x14, 8); x9 &+= x14; x4 ^= x9; x4 = rotate(x4, 7)
            }
            x0 &+= SIMD8(repeating: c.0); x1 &+= SIMD8(repeating: c.1); x2 &+= SIMD8(repeating: c.2); x3 &+= SIMD8(repeating: c.3)
            x4 &+= SIMD8(repeating: key[0]); x5 &+= SIMD8(repeating: key[1]); x6 &+= SIMD8(repeating: key[2]); x7 &+= SIMD8(repeating: key[3])
            x8 &+= SIMD8(repeating: key[4]); x9 &+= SIMD8(repeating: key[5]); x10 &+= SIMD8(repeating: key[6]); x11 &+= SIMD8(repeating: key[7])
            x12 &+= counters; x13 &+= SIMD8(repeating: nonce.0); x14 &+= SIMD8(repeating: nonce.1); x15 &+= SIMD8(repeating: nonce.2)
            // Blocks 0–3 in the low halves, 4–7 in the high halves.
            xorTransposed(&message, offset, x0.lowHalf, x1.lowHalf, x2.lowHalf, x3.lowHalf)
            xorTransposed(&message, offset &+ 16, x4.lowHalf, x5.lowHalf, x6.lowHalf, x7.lowHalf)
            xorTransposed(&message, offset &+ 32, x8.lowHalf, x9.lowHalf, x10.lowHalf, x11.lowHalf)
            xorTransposed(&message, offset &+ 48, x12.lowHalf, x13.lowHalf, x14.lowHalf, x15.lowHalf)
            xorTransposed(&message, offset &+ 256, x0.highHalf, x1.highHalf, x2.highHalf, x3.highHalf)
            xorTransposed(&message, offset &+ 272, x4.highHalf, x5.highHalf, x6.highHalf, x7.highHalf)
            xorTransposed(&message, offset &+ 288, x8.highHalf, x9.highHalf, x10.highHalf, x11.highHalf)
            xorTransposed(&message, offset &+ 304, x12.highHalf, x13.highHalf, x14.highHalf, x15.highHalf)
            offset &+= 512
            blockCounter &+= 8
        }
        while count &- offset >= 256 {
            let counters = SIMD4(repeating: blockCounter) &+ lanes
            var x0 = c0, x1 = c1, x2 = c2, x3 = c3
            var x4 = k0, x5 = k1, x6 = k2, x7 = k3, x8 = k4, x9 = k5, x10 = k6, x11 = k7
            var x12 = counters, x13 = n0, x14 = n1, x15 = n2
            for _ in 0..<10 {
                // Columns.
                x0 &+= x4; x12 ^= x0; x12 = rotate(x12, 16); x8 &+= x12; x4 ^= x8; x4 = rotate(x4, 12)
                x0 &+= x4; x12 ^= x0; x12 = rotate(x12, 8); x8 &+= x12; x4 ^= x8; x4 = rotate(x4, 7)
                x1 &+= x5; x13 ^= x1; x13 = rotate(x13, 16); x9 &+= x13; x5 ^= x9; x5 = rotate(x5, 12)
                x1 &+= x5; x13 ^= x1; x13 = rotate(x13, 8); x9 &+= x13; x5 ^= x9; x5 = rotate(x5, 7)
                x2 &+= x6; x14 ^= x2; x14 = rotate(x14, 16); x10 &+= x14; x6 ^= x10; x6 = rotate(x6, 12)
                x2 &+= x6; x14 ^= x2; x14 = rotate(x14, 8); x10 &+= x14; x6 ^= x10; x6 = rotate(x6, 7)
                x3 &+= x7; x15 ^= x3; x15 = rotate(x15, 16); x11 &+= x15; x7 ^= x11; x7 = rotate(x7, 12)
                x3 &+= x7; x15 ^= x3; x15 = rotate(x15, 8); x11 &+= x15; x7 ^= x11; x7 = rotate(x7, 7)
                // Diagonals.
                x0 &+= x5; x15 ^= x0; x15 = rotate(x15, 16); x10 &+= x15; x5 ^= x10; x5 = rotate(x5, 12)
                x0 &+= x5; x15 ^= x0; x15 = rotate(x15, 8); x10 &+= x15; x5 ^= x10; x5 = rotate(x5, 7)
                x1 &+= x6; x12 ^= x1; x12 = rotate(x12, 16); x11 &+= x12; x6 ^= x11; x6 = rotate(x6, 12)
                x1 &+= x6; x12 ^= x1; x12 = rotate(x12, 8); x11 &+= x12; x6 ^= x11; x6 = rotate(x6, 7)
                x2 &+= x7; x13 ^= x2; x13 = rotate(x13, 16); x8 &+= x13; x7 ^= x8; x7 = rotate(x7, 12)
                x2 &+= x7; x13 ^= x2; x13 = rotate(x13, 8); x8 &+= x13; x7 ^= x8; x7 = rotate(x7, 7)
                x3 &+= x4; x14 ^= x3; x14 = rotate(x14, 16); x9 &+= x14; x4 ^= x9; x4 = rotate(x4, 12)
                x3 &+= x4; x14 ^= x3; x14 = rotate(x14, 8); x9 &+= x14; x4 ^= x9; x4 = rotate(x4, 7)
            }
            x0 &+= c0; x1 &+= c1; x2 &+= c2; x3 &+= c3
            x4 &+= k0; x5 &+= k1; x6 &+= k2; x7 &+= k3; x8 &+= k4; x9 &+= k5; x10 &+= k6; x11 &+= k7
            x12 &+= counters; x13 &+= n0; x14 &+= n1; x15 &+= n2
            // Lane b of word w is word w of block b: transpose each group of four words so block b's words
            // w through w + 3 are one vector, and XOR it at block b's offset.
            xorTransposed(&message, offset, x0, x1, x2, x3)
            xorTransposed(&message, offset &+ 16, x4, x5, x6, x7)
            xorTransposed(&message, offset &+ 32, x8, x9, x10, x11)
            xorTransposed(&message, offset &+ 48, x12, x13, x14, x15)
            offset &+= 256
            blockCounter &+= 4
        }
        // The rest (under 256 bytes): four blocks in one vector pass.
        if offset < count {
            let blocks = blocks4(key: key, counter: blockCounter, nonce: nonce)
            xorChunks(&message, from: offset, count: count &- offset, blocks, first: 0)
        }
    }

    /// Encrypts `message` in place, adding the ciphertext to `mac`: ``xor(_:key:counter:nonce:)`` stitched
    /// with Poly1305. For builds without `xar` (`pairs` otherwise), and the tests of `pairs`.
    @inline(never)
    package static func seal(_ message: inout MutableRawSpan, key: InlineArray<8, UInt32>, counter: UInt32, nonce: (UInt32, UInt32, UInt32), mac: inout Poly1305) {
        xor(&message, key: key, counter: counter, nonce: nonce, authenticating: &mac, sealing: true)
    }

    /// Decrypts `message` in place, adding the ciphertext to `mac` first: ``xor(_:key:counter:nonce:)`` stitched
    /// with Poly1305. For builds without `xar`, as `seal`.
    @inline(never)
    package static func open(_ message: inout MutableRawSpan, key: InlineArray<8, UInt32>, counter: UInt32, nonce: (UInt32, UInt32, UInt32), mac: inout Poly1305) {
        xor(&message, key: key, counter: counter, nonce: nonce, authenticating: &mac, sealing: false)
    }

    /// Encrypts or decrypts one lane's piece of a longer message, adding its ciphertext to `mac`, with whichever kernel this build has.
    static func lane(
        _ message: inout MutableRawSpan, key: InlineArray<8, UInt32>, counter: UInt32, nonce: (UInt32, UInt32, UInt32), mac: inout Poly1305,
        sealing: Bool
    ) {
        #if HardwareCrypto && arch(arm64) && !Portable
        if hasXAR {
            pairs(&message, from: 0, authenticated: 0, Rows(key: key, nonce: nonce), counter: counter, mac: &mac, sealing: sealing)
            return
        }
        #endif
        if sealing {
            seal(&message, key: key, counter: counter, nonce: nonce, mac: &mac)
        } else {
            open(&message, key: key, counter: counter, nonce: nonce, mac: &mac)
        }
    }

    /// The ChaCha20 XOR with Poly1305 over the ciphertext stitched into it: Poly1305's multiplies are scalar
    /// and ChaCha20's rounds are vector, so interleaved they run on different units at once (OpenSSL's
    /// stitched ChaCha20-Poly1305). Each eight-block batch takes 32 Poly1305 blocks, three after each double
    /// round and two at the end.
    ///
    /// Sealing authenticates ciphertext, which exists only once its batch is XORed: each batch authenticates
    /// the batch before it. Opening authenticates the batch it decrypts, read during its rounds and written
    /// after them.
    ///
    /// - Parameter sealing: A constant at each call (the two wrappers above): each is its own specialization.
    @inline(__always)
    static func xor(
        _ message: inout MutableRawSpan, key: InlineArray<8, UInt32>, counter: UInt32, nonce: (UInt32, UInt32, UInt32),
        authenticating mac: inout Poly1305, sealing: Bool
    ) {
        let c = constants
        let count = message.byteCount
        var offset = 0
        var blockCounter = counter
        // The accumulator in locals, so it stays in registers through the rounds.
        var h0 = mac.h0, h1 = mac.h1, h2 = mac.h2
        let r0 = mac.r0, r1 = mac.r1, s1 = mac.s1
        @inline(__always)
        func absorb(_ data: RawSpan, at offset: Int) {
            // Unsafe: unchecked loads. Safe: within the 512-byte batch.
            let t0 = UInt64(littleEndian: unsafe data.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt64.self))
            let t1 = UInt64(littleEndian: unsafe data.unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ 8, as: UInt64.self))
            Poly1305.absorb(t0, t1, into: &h0, &h1, &h2, r0: r0, r1: r1, s1: s1)
        }
        // Bytes of `message` added to the MAC so far.
        var authenticated = 0
        let eightLanes = SIMD8<UInt32>(0, 1, 2, 3, 4, 5, 6, 7)
        while count &- offset >= 512 {
            // The batch to authenticate during this one's rounds: the previous one when sealing (none before
            // the first), this one when opening.
            let polyStart = sealing ? offset &- 512 : offset
            let stitched = polyStart >= 0
            var p = polyStart
            let counters = SIMD8(repeating: blockCounter) &+ eightLanes
            var x0 = SIMD8(repeating: c.0), x1 = SIMD8(repeating: c.1), x2 = SIMD8(repeating: c.2), x3 = SIMD8(repeating: c.3)
            var x4 = SIMD8(repeating: key[0]), x5 = SIMD8(repeating: key[1]), x6 = SIMD8(repeating: key[2]), x7 = SIMD8(repeating: key[3])
            var x8 = SIMD8(repeating: key[4]), x9 = SIMD8(repeating: key[5]), x10 = SIMD8(repeating: key[6]), x11 = SIMD8(repeating: key[7])
            var x12 = counters, x13 = SIMD8(repeating: nonce.0), x14 = SIMD8(repeating: nonce.1), x15 = SIMD8(repeating: nonce.2)
            for _ in 0..<10 {
                x0 &+= x4; x12 ^= x0; x12 = rotate(x12, 16); x8 &+= x12; x4 ^= x8; x4 = rotate(x4, 12)
                x0 &+= x4; x12 ^= x0; x12 = rotate(x12, 8); x8 &+= x12; x4 ^= x8; x4 = rotate(x4, 7)
                x1 &+= x5; x13 ^= x1; x13 = rotate(x13, 16); x9 &+= x13; x5 ^= x9; x5 = rotate(x5, 12)
                x1 &+= x5; x13 ^= x1; x13 = rotate(x13, 8); x9 &+= x13; x5 ^= x9; x5 = rotate(x5, 7)
                x2 &+= x6; x14 ^= x2; x14 = rotate(x14, 16); x10 &+= x14; x6 ^= x10; x6 = rotate(x6, 12)
                x2 &+= x6; x14 ^= x2; x14 = rotate(x14, 8); x10 &+= x14; x6 ^= x10; x6 = rotate(x6, 7)
                x3 &+= x7; x15 ^= x3; x15 = rotate(x15, 16); x11 &+= x15; x7 ^= x11; x7 = rotate(x7, 12)
                x3 &+= x7; x15 ^= x3; x15 = rotate(x15, 8); x11 &+= x15; x7 ^= x11; x7 = rotate(x7, 7)
                x0 &+= x5; x15 ^= x0; x15 = rotate(x15, 16); x10 &+= x15; x5 ^= x10; x5 = rotate(x5, 12)
                x0 &+= x5; x15 ^= x0; x15 = rotate(x15, 8); x10 &+= x15; x5 ^= x10; x5 = rotate(x5, 7)
                x1 &+= x6; x12 ^= x1; x12 = rotate(x12, 16); x11 &+= x12; x6 ^= x11; x6 = rotate(x6, 12)
                x1 &+= x6; x12 ^= x1; x12 = rotate(x12, 8); x11 &+= x12; x6 ^= x11; x6 = rotate(x6, 7)
                x2 &+= x7; x13 ^= x2; x13 = rotate(x13, 16); x8 &+= x13; x7 ^= x8; x7 = rotate(x7, 12)
                x2 &+= x7; x13 ^= x2; x13 = rotate(x13, 8); x8 &+= x13; x7 ^= x8; x7 = rotate(x7, 7)
                x3 &+= x4; x14 ^= x3; x14 = rotate(x14, 16); x9 &+= x14; x4 ^= x9; x4 = rotate(x4, 12)
                x3 &+= x4; x14 ^= x3; x14 = rotate(x14, 8); x9 &+= x14; x4 ^= x9; x4 = rotate(x4, 7)
                if stitched {
                    // The batch's bytes are whole (512 of them), so every 16-byte load is in bounds.
                    absorb(message.bytes, at: p)
                    absorb(message.bytes, at: p &+ 16)
                    absorb(message.bytes, at: p &+ 32)
                    p &+= 48
                }
            }
            if stitched {
                absorb(message.bytes, at: p)
                absorb(message.bytes, at: p &+ 16)
                authenticated = polyStart &+ 512
            }
            x0 &+= SIMD8(repeating: c.0); x1 &+= SIMD8(repeating: c.1); x2 &+= SIMD8(repeating: c.2); x3 &+= SIMD8(repeating: c.3)
            x4 &+= SIMD8(repeating: key[0]); x5 &+= SIMD8(repeating: key[1]); x6 &+= SIMD8(repeating: key[2]); x7 &+= SIMD8(repeating: key[3])
            x8 &+= SIMD8(repeating: key[4]); x9 &+= SIMD8(repeating: key[5]); x10 &+= SIMD8(repeating: key[6]); x11 &+= SIMD8(repeating: key[7])
            x12 &+= counters; x13 &+= SIMD8(repeating: nonce.0); x14 &+= SIMD8(repeating: nonce.1); x15 &+= SIMD8(repeating: nonce.2)
            xorTransposed(&message, offset, x0.lowHalf, x1.lowHalf, x2.lowHalf, x3.lowHalf)
            xorTransposed(&message, offset &+ 16, x4.lowHalf, x5.lowHalf, x6.lowHalf, x7.lowHalf)
            xorTransposed(&message, offset &+ 32, x8.lowHalf, x9.lowHalf, x10.lowHalf, x11.lowHalf)
            xorTransposed(&message, offset &+ 48, x12.lowHalf, x13.lowHalf, x14.lowHalf, x15.lowHalf)
            xorTransposed(&message, offset &+ 256, x0.highHalf, x1.highHalf, x2.highHalf, x3.highHalf)
            xorTransposed(&message, offset &+ 272, x4.highHalf, x5.highHalf, x6.highHalf, x7.highHalf)
            xorTransposed(&message, offset &+ 288, x8.highHalf, x9.highHalf, x10.highHalf, x11.highHalf)
            xorTransposed(&message, offset &+ 304, x12.highHalf, x13.highHalf, x14.highHalf, x15.highHalf)
            offset &+= 512
            blockCounter &+= 8
        }
        mac.h0 = h0
        mac.h1 = h1
        mac.h2 = h2
        // The rest unstitched: the XOR from `offset`, and the MAC from `authenticated`, ciphertext either way
        // (after the XOR when sealing, before it when opening).
        if !sealing { mac.blocks(message.bytes.extracting(authenticated...)) }
        do {
            var rest = message._mutatingExtracting(offset...)
            xor(&rest, key: key, counter: blockCounter, nonce: nonce)
        }
        if sealing { mac.blocks(message.bytes.extracting(authenticated...)) }
    }

    /// Four keystream blocks from `counter` on, in one pass across vector lanes: element 4b + q is block b's bytes
    /// 16q…16q + 15, as little-endian words. Short messages' keystream and, with counter 0, the Poly1305 key with
    /// the first three blocks (one block at a time in scalar code, a 64-byte seal ran five blocks' rounds serially).
    @inline(__always)
    static func blocks4(key: InlineArray<8, UInt32>, counter: UInt32, nonce: (UInt32, UInt32, UInt32)) -> InlineArray<16, SIMD4<UInt32>> {
        let c = constants
        let c0 = SIMD4(repeating: c.0), c1 = SIMD4(repeating: c.1), c2 = SIMD4(repeating: c.2), c3 = SIMD4(repeating: c.3)
        let k0 = SIMD4(repeating: key[0]), k1 = SIMD4(repeating: key[1]), k2 = SIMD4(repeating: key[2]), k3 = SIMD4(repeating: key[3])
        let k4 = SIMD4(repeating: key[4]), k5 = SIMD4(repeating: key[5]), k6 = SIMD4(repeating: key[6]), k7 = SIMD4(repeating: key[7])
        let n0 = SIMD4(repeating: nonce.0), n1 = SIMD4(repeating: nonce.1), n2 = SIMD4(repeating: nonce.2)
        let counters = SIMD4(repeating: counter) &+ SIMD4<UInt32>(0, 1, 2, 3)
        var x0 = c0, x1 = c1, x2 = c2, x3 = c3
        var x4 = k0, x5 = k1, x6 = k2, x7 = k3, x8 = k4, x9 = k5, x10 = k6, x11 = k7
        var x12 = counters, x13 = n0, x14 = n1, x15 = n2
        for _ in 0..<10 {
            x0 &+= x4; x12 ^= x0; x12 = rotate(x12, 16); x8 &+= x12; x4 ^= x8; x4 = rotate(x4, 12)
            x0 &+= x4; x12 ^= x0; x12 = rotate(x12, 8); x8 &+= x12; x4 ^= x8; x4 = rotate(x4, 7)
            x1 &+= x5; x13 ^= x1; x13 = rotate(x13, 16); x9 &+= x13; x5 ^= x9; x5 = rotate(x5, 12)
            x1 &+= x5; x13 ^= x1; x13 = rotate(x13, 8); x9 &+= x13; x5 ^= x9; x5 = rotate(x5, 7)
            x2 &+= x6; x14 ^= x2; x14 = rotate(x14, 16); x10 &+= x14; x6 ^= x10; x6 = rotate(x6, 12)
            x2 &+= x6; x14 ^= x2; x14 = rotate(x14, 8); x10 &+= x14; x6 ^= x10; x6 = rotate(x6, 7)
            x3 &+= x7; x15 ^= x3; x15 = rotate(x15, 16); x11 &+= x15; x7 ^= x11; x7 = rotate(x7, 12)
            x3 &+= x7; x15 ^= x3; x15 = rotate(x15, 8); x11 &+= x15; x7 ^= x11; x7 = rotate(x7, 7)
            x0 &+= x5; x15 ^= x0; x15 = rotate(x15, 16); x10 &+= x15; x5 ^= x10; x5 = rotate(x5, 12)
            x0 &+= x5; x15 ^= x0; x15 = rotate(x15, 8); x10 &+= x15; x5 ^= x10; x5 = rotate(x5, 7)
            x1 &+= x6; x12 ^= x1; x12 = rotate(x12, 16); x11 &+= x12; x6 ^= x11; x6 = rotate(x6, 12)
            x1 &+= x6; x12 ^= x1; x12 = rotate(x12, 8); x11 &+= x12; x6 ^= x11; x6 = rotate(x6, 7)
            x2 &+= x7; x13 ^= x2; x13 = rotate(x13, 16); x8 &+= x13; x7 ^= x8; x7 = rotate(x7, 12)
            x2 &+= x7; x13 ^= x2; x13 = rotate(x13, 8); x8 &+= x13; x7 ^= x8; x7 = rotate(x7, 7)
            x3 &+= x4; x14 ^= x3; x14 = rotate(x14, 16); x9 &+= x14; x4 ^= x9; x4 = rotate(x4, 12)
            x3 &+= x4; x14 ^= x3; x14 = rotate(x14, 8); x9 &+= x14; x4 ^= x9; x4 = rotate(x4, 7)
        }
        x0 &+= c0; x1 &+= c1; x2 &+= c2; x3 &+= c3
        x4 &+= k0; x5 &+= k1; x6 &+= k2; x7 &+= k3; x8 &+= k4; x9 &+= k5; x10 &+= k6; x11 &+= k7
        x12 &+= counters; x13 &+= n0; x14 &+= n1; x15 &+= n2
        var blocks = InlineArray<16, SIMD4<UInt32>>(repeating: .zero)
        place(&blocks, 0, x0, x1, x2, x3)
        place(&blocks, 1, x4, x5, x6, x7)
        place(&blocks, 2, x8, x9, x10, x11)
        place(&blocks, 3, x12, x13, x14, x15)
        return blocks
    }

    /// Transposes four words of the four blocks (lane b of `a`…`d` is block b's words 4q…4q + 3) into `blocks`'s
    /// chunks q, 4 + q, 8 + q, 12 + q. A static function: as a nested one capturing `var blocks` it cost a
    /// `swift_beginAccess` call on every message of 1–511 bytes.
    @inline(__always)
    static func place(
        _ blocks: inout InlineArray<16, SIMD4<UInt32>>, _ q: Int, _ a: SIMD4<UInt32>, _ b: SIMD4<UInt32>, _ c: SIMD4<UInt32>,
        _ d: SIMD4<UInt32>
    ) {
        let ab01 = SIMD4(a[0], b[0], a[1], b[1]), cd01 = SIMD4(c[0], d[0], c[1], d[1])
        let ab23 = SIMD4(a[2], b[2], a[3], b[3]), cd23 = SIMD4(c[2], d[2], c[3], d[3])
        blocks[q] = SIMD4(ab01[0], ab01[1], cd01[0], cd01[1])
        blocks[4 &+ q] = SIMD4(ab01[2], ab01[3], cd01[2], cd01[3])
        blocks[8 &+ q] = SIMD4(ab23[0], ab23[1], cd23[0], cd23[1])
        blocks[12 &+ q] = SIMD4(ab23[2], ab23[3], cd23[2], cd23[3])
    }

    /// XORs `count` bytes of `message` from `offset` with the chunks of `blocks` from chunk `first` on (16 bytes
    /// each; a last partial chunk as a padded load, XOR, and at most four stores).
    @inline(__always)
    static func xorChunks(_ message: inout MutableRawSpan, from offset: Int, count: Int,
                          _ blocks: borrowing InlineArray<16, SIMD4<UInt32>>, first: Int) {
        // Through a span: indexed, the array was copied (256 bytes) for every chunk.
        let keystream = blocks.span, chunks = blocks.count
        precondition(offset >= 0 && count >= 0 && count <= message.byteCount &- offset, "Keystream past the message")
        precondition(first >= 0 && count <= 16 &* (chunks &- first), "More bytes than keystream")
        var done = 0, chunk = first
        while count &- done >= 16 {
            // Unsafe: unchecked. Safe: `chunk` has at least 16 of the `count` bytes checked above against both the array and the message.
            xor16(&message, offset &+ done, unsafe keystream[unchecked: chunk])
            done &+= 16
            chunk &+= 1
        }
        if done < count {
            // Unsafe: unchecked. Safe: as above, with fewer than 16 bytes.
            let last = unsafe keystream[unchecked: chunk]
            xorPartialBlock(&message, at: offset &+ done, count: count &- done, bitCast(last.littleEndianBytes, to: SIMD16<UInt8>.self))
        }
    }

    /// XORs four words of four blocks into `message`: `a`, `b`, `c`, `d` hold words w to w + 3, lane b for
    /// block b; block b's 16 bytes go at `offset + 64b`. (The eight-block loop calls it once per half.)
    @inline(__always)
    static func xorTransposed(_ message: inout MutableRawSpan, _ offset: Int, _ a: SIMD4<UInt32>, _ b: SIMD4<UInt32>, _ c: SIMD4<UInt32>, _ d: SIMD4<UInt32>) {
        // A 4×4 transpose with constant lane picks, which compile to `zip`/`trn` shuffles.
        let ab01 = SIMD4(a[0], b[0], a[1], b[1])
        let cd01 = SIMD4(c[0], d[0], c[1], d[1])
        let ab23 = SIMD4(a[2], b[2], a[3], b[3])
        let cd23 = SIMD4(c[2], d[2], c[3], d[3])
        let block0 = SIMD4(ab01[0], ab01[1], cd01[0], cd01[1])
        let block1 = SIMD4(ab01[2], ab01[3], cd01[2], cd01[3])
        let block2 = SIMD4(ab23[0], ab23[1], cd23[0], cd23[1])
        let block3 = SIMD4(ab23[2], ab23[3], cd23[2], cd23[3])
        xor16(&message, offset, block0)
        xor16(&message, offset &+ 64, block1)
        xor16(&message, offset &+ 128, block2)
        xor16(&message, offset &+ 192, block3)
    }

    @inline(__always)
    static func xor16(_ message: inout MutableRawSpan, _ offset: Int, _ keystream: SIMD4<UInt32>) {
        // Unsafe: unchecked 16-byte load and store. Safe: callers stay within the 256 or 512 bytes checked by the loop.
        let words = unsafe message.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD4<UInt32>.self)
        #if _endian(little)
        let value = words ^ keystream
        #else
        let value = words ^ keystream.byteSwapped
        #endif
        // Unsafe: the store back to the 16 bytes just loaded (as above).
        unsafe message.storeBytes(of: value, toUncheckedByteOffset: offset, as: SIMD4<UInt32>.self)
    }
}

extension SIMD4 where Scalar == UInt32 {
    var byteSwapped: Self { Self(self[0].byteSwapped, self[1].byteSwapped, self[2].byteSwapped, self[3].byteSwapped) }

    /// The words in little-endian byte order (a keystream chunk's bytes in memory).
    var littleEndianBytes: Self {
        #if _endian(little)
        self
        #else
        byteSwapped
        #endif
    }
}

/// Poly1305 (RFC 8439, 2.5) in radix 2^64, as OpenSSL's 64-bit code: h in two 64-bit limbs and a few bits
/// more, so a block is four 64 × 64 → 128-bit products and two 64-bit ones. (44-bit limbs, poly1305-donna-64,
/// took nine 128-bit products.)
package struct Poly1305 {
    /// r, clamped, and `s1` = r1 × 5/4: r1's low 2 bits are clamped to zero, so the products that pass 2^130
    /// fold back as r1 + r1 >> 2.
    var r0: UInt64, r1: UInt64, s1: UInt64
    /// The accumulator: h0 + h1 × 2^64 + h2 × 2^128, h2 small.
    var h0: UInt64 = 0, h1: UInt64 = 0, h2: UInt64 = 0
    var pad0: UInt64, pad1: UInt64

    /// The key from a ChaCha20 block's first 32 bytes as two 16-byte vectors of little-endian words: r, then s.
    init(r: SIMD4<UInt32>, s: SIMD4<UInt32>) {
        let rWords = bitCast(r.littleEndianBytes, to: SIMD2<UInt64>.self), sWords = bitCast(s.littleEndianBytes, to: SIMD2<UInt64>.self)
        self.init(UInt64(littleEndian: rWords[0]), UInt64(littleEndian: rWords[1]), UInt64(littleEndian: sWords[0]),
                  UInt64(littleEndian: sWords[1]))
    }

    /// From r's and s's words (native order). `package`, as are ``authenticate(aad:ciphertext:)`` and ``tag()``, for
    /// CryptoTiming's `poly1305-key`; that also compiles `tag()` out of line once, the body `codegen-gates.tsv`'s
    /// `nobranch` row checks.
    @inline(__always)
    package init(_ rLow: UInt64, _ rHigh: UInt64, _ sLow: UInt64, _ sHigh: UInt64) {
        r0 = rLow & 0x0FFF_FFFC_0FFF_FFFF
        r1 = rHigh & 0x0FFF_FFFC_0FFF_FFFC
        s1 = r1 &+ (r1 &>> 2)
        pad0 = sLow
        pad1 = sHigh
    }

    /// Adds one 16-byte block, `t0` and `t1` its two little-endian halves, with 2^128 for its padding bit.
    @inline(__always)
    mutating func absorb(_ t0: UInt64, _ t1: UInt64) {
        Self.absorb(t0, t1, into: &h0, &h1, &h2, r0: r0, r1: r1, s1: s1)
    }

    /// The block step on an accumulator held in locals, so loops keep it in registers.
    @inline(__always)
    static func absorb(
        _ t0: UInt64, _ t1: UInt64, into h0: inout UInt64, _ h1: inout UInt64, _ h2: inout UInt64, r0: UInt64, r1: UInt64, s1: UInt64
    ) {
        // h += the block, with 2^128 for its padding bit. Every carry here is a 128-bit sum's top word, never a Bool:
        // `c ? 1 : 0` let LLVM turn carries of the secret-dependent accumulator into branches where this was inlined
        // (`b.lo` after `adds` in `ChaCha20Poly1305.seal`, 2026-11-29 review).
        let sum0 = UInt128(h0) &+ UInt128(t0)
        let sum1 = UInt128(h1) &+ UInt128(t1) &+ (sum0 &>> 64)
        let a0 = UInt64(truncatingIfNeeded: sum0), b1 = UInt64(truncatingIfNeeded: sum1)
        h2 &+= 1 &+ UInt64(truncatingIfNeeded: sum1 &>> 64)
        // h × r, folding the products past 2^130 back (2^130 ≡ 5).
        let d0 = UInt128(a0) &* UInt128(r0) &+ UInt128(b1) &* UInt128(s1)
        let d1 = UInt128(a0) &* UInt128(r1) &+ UInt128(b1) &* UInt128(r0) &+ UInt128(h2 &* s1) &+ (d0 &>> 64)
        let top = h2 &* r0 &+ UInt64(truncatingIfNeeded: d1 &>> 64)
        // Partial reduction: top × 2^128 = (top >> 2) × 2^130 + (top & 3) × 2^128, and 2^130 ≡ 5.
        let fold = (top &>> 2) &+ (top & ~3)
        h2 = top & 3
        let e0 = UInt128(UInt64(truncatingIfNeeded: d0)) &+ UInt128(fold)
        let e1 = UInt128(UInt64(truncatingIfNeeded: d1)) &+ (e0 &>> 64)
        h0 = UInt64(truncatingIfNeeded: e0)
        h1 = UInt64(truncatingIfNeeded: e1)
        h2 &+= UInt64(truncatingIfNeeded: e1 &>> 64)
    }

    /// Adds full 16-byte blocks of `data`, and a last partial block zero-padded (RFC 8439, 2.8).
    ///
    /// `@inline(always)`: with `@inline(__always)` the SIL inliner left three calls to it in `ChaCha20Poly1305.seal`
    /// (the release object of 2026-11-28), a fixed cost on every short message.
    @inline(always)
    mutating func blocks(_ data: RawSpan) {
        var offset = 0
        let count = data.byteCount
        var h0 = h0, h1 = h1, h2 = h2
        let r0 = r0, r1 = r1, s1 = s1
        // The whole blocks as 16-byte elements, each read as two words by `bitCast`: no checks within an element, and no
        // stack copy (reading it through its `span` made one).
        let whole = data.chunks(of: InlineArray<16, UInt8>.self)
        for index in whole.indices {
            let words = bitCast(whole[index], to: InlineArray<2, UInt64>.self)
            Self.absorb(UInt64(littleEndian: words[0]), UInt64(littleEndian: words[1]), into: &h0, &h1, &h2, r0: r0, r1: r1, s1: s1)
        }
        offset = count & ~15
        if offset < count {
            let (t0, t1) = loadPaddedWords(data, at: offset, count: count &- offset)
            Self.absorb(t0, t1, into: &h0, &h1, &h2, r0: r0, r1: r1, s1: s1)
        }
        self.h0 = h0
        self.h1 = h1
        self.h2 = h2
    }

    /// The AEAD construction's MAC input: the additional data, the ciphertext, each zero-padded to 16 bytes,
    /// then both lengths.
    package mutating func authenticate(aad: RawSpan, ciphertext: RawSpan) {
        blocks(aad)
        blocks(ciphertext)
        lengths(aad: aad.byteCount, ciphertext: ciphertext.byteCount)
    }

    /// The MAC input's last block: the additional data's and the ciphertext's lengths.
    @inline(__always)
    package mutating func lengths(aad: Int, ciphertext: Int) {
        absorb(UInt64(aad), UInt64(ciphertext))
    }

    /// The tag: h reduced modulo 2^130 - 5, plus the pad, modulo 2^128.
    @inline(__always)
    package func tag() -> InlineArray<16, UInt8> {
        // h is below 2^130 + a little (h2 ≤ 4); h - p = h + 5 - 2^130: if that reaches 2^130, take it.
        // Carries as 128-bit sums' top words, as in `absorb` (no Bool for LLVM to branch on).
        let g0 = UInt128(h0) &+ 5
        let g1 = UInt128(h1) &+ (g0 &>> 64)
        let g2 = h2 &+ UInt64(truncatingIfNeeded: g1 &>> 64)
        // All ones if g2 reached 4 (h ≥ p), else zero; selects without branching.
        let mask = 0 &- (g2 &>> 2)
        let low = (h0 & ~mask) | (UInt64(truncatingIfNeeded: g0) & mask)
        let high = (h1 & ~mask) | (UInt64(truncatingIfNeeded: g1) & mask)
        let sum = UInt128(low) &+ UInt128(pad0)
        let sum0 = UInt64(truncatingIfNeeded: sum)
        let sum1 = high &+ pad1 &+ UInt64(truncatingIfNeeded: sum &>> 64)
        return bitCast(SIMD2(sum0.littleEndian, sum1.littleEndian), to: InlineArray<16, UInt8>.self)
    }
}
