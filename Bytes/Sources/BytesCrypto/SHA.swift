public import Bytes
#if HardwareCrypto && arch(arm64) && !Portable
internal import CBytesCrypto
#endif

// SHA-1, SHA-256, and SHA-512/384 (FIPS 180-4): streaming, allocation-free, one block function per hash with two
// implementations. On Apple silicon (the `HardwareCrypto` trait, the default) the block functions use ARM's
// SHA instructions through `CBytesCrypto` (four rounds per instruction for SHA-1 and SHA-256, two for SHA-512);
// elsewhere, and in `Portable` builds, plain Swift. Both are constant-time: no table is indexed by data.

/// A cryptographic hash function: SHA-1, SHA-256, SHA-384, SHA-512. Generic code (``HMAC``, ``PBKDF2``) works
/// with any of them.
///
/// ```swift
/// var hash = SHA256()
/// hash.update(header)
/// hash.update(body)
/// let digest = hash.finalize()          // InlineArray<32, UInt8>
/// ```
///
/// A hash is a plain value (words, a buffer, a count: no references), so that one that read a secret can be cleared whole
/// (``secureZero(_:)``).
public protocol HashFunction: Sendable, BitwiseCopyable {
    /// The size of the blocks the function compresses, in bytes: 64 for SHA-1 and SHA-256, 128 for SHA-384
    /// and SHA-512. HMAC pads its key to this size.
    static var blockByteCount: Int { get }
    /// The size of the digest in bytes.
    static var digestByteCount: Int { get }

    /// A hash of nothing yet.
    init()

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    mutating func update(_ bytes: RawSpan)

    /// Finishes the message and writes its digest to the start of `digest`.
    ///
    /// The hash is spent afterwards: start a new one (or copy one made before finishing) for another message.
    ///
    /// - Parameter digest: Room for at least ``digestByteCount`` bytes.
    mutating func finalize(into digest: inout MutableRawSpan)
}

/// Whether `a` and `b` hold the same bytes, taking the same time for any contents of equal length: for
/// comparing authentication tags and password verifiers, where an early exit would reveal how many leading
/// bytes an attacker guessed.
///
/// - Parameters:
///   - a: The first bytes.
///   - b: The second bytes.
/// - Returns: `true` if both have the same length and bytes.
@inlinable
public func constantTimeEquals(_ a: RawSpan, _ b: RawSpan) -> Bool {
    guard a.byteCount == b.byteCount else { return false }
    var difference: UInt8 = 0
    for offset in 0..<a.byteCount {
        difference |= a.byte(at: offset) ^ b.byte(at: offset)
    }
    return difference == 0
}

// MARK: - Shared message buffering

/// The part of a Merkle–Damgård hash every variant shares: a partial block, and the message length.
@usableFromInline
struct HashBuffer<let size: Int>: Sendable, BitwiseCopyable {
    @usableFromInline var block = InlineArray<size, UInt8>(repeating: 0)
    @usableFromInline var count = 0
    @usableFromInline var length: UInt64 = 0

    @inlinable init() {}

    /// Feeds `bytes` through: completes the partial block first, then whole blocks straight from `bytes`
    /// (no copy), then keeps the rest.
    @inlinable
    mutating func absorb(_ bytes: RawSpan, _ compress: (RawSpan) -> Void) {
        length &+= UInt64(bytes.byteCount)
        var rest = bytes
        if count > 0 {
            let take = min(size &- count, rest.byteCount)
            var span = block.mutableSpan
            span.copyBytes(from: rest.extracting(first: take), toByteOffset: count)
            count &+= take
            rest = rest.extracting(droppingFirst: take)
            guard count == size else { return }
            compress(block.span.bytes)
            count = 0
        }
        let whole = rest.byteCount / size * size
        if whole > 0 { compress(rest.extracting(first: whole)) }
        let tail = rest.byteCount &- whole
        if tail > 0 {
            var span = block.mutableSpan
            span.copyBytes(from: rest.extracting(droppingFirst: whole), toByteOffset: 0)
            count = tail
        }
    }

    /// `absorb`'s first step, for a caller compressing the whole blocks itself: adds `bytes` to the length and
    /// completes the partial block from them, and returns the rest, which starts on a block boundary (empty when
    /// `bytes` didn't complete the block). Give what the caller doesn't compress to `keep(_:)`.
    @inlinable
    @_lifetime(copy bytes)
    mutating func startAbsorbing(_ bytes: RawSpan, _ compress: (RawSpan) -> Void) -> RawSpan {
        length &+= UInt64(bytes.byteCount)
        guard count > 0 else { return bytes }
        let take = min(size &- count, bytes.byteCount)
        var span = block.mutableSpan
        span.copyBytes(from: bytes.extracting(first: take), toByteOffset: count)
        count &+= take
        guard count == size else { return bytes.extracting(droppingFirst: take) }
        compress(block.span.bytes)
        count = 0
        return bytes.extracting(droppingFirst: take)
    }

    /// `absorb`'s last step: keeps `tail`, less than a block, after `startAbsorbing(_:_:)` returned rest that
    /// started at a block boundary (an empty `tail` leaves a partial block it filled alone).
    @inlinable
    mutating func keep(_ tail: RawSpan) {
        guard tail.byteCount > 0 else { return }
        precondition(count == 0 && tail.byteCount < size, "a hash's tail is kept after whole blocks only")
        var span = block.mutableSpan
        span.copyBytes(from: tail, toByteOffset: 0)
        count = tail.byteCount
    }

    /// Appends the padding: 0x80, zeros, and the message length in bits, big-endian (little-endian for MD5), in the
    /// last `lengthByteCount` bytes (8 for MD5, SHA-1, SHA-256, 16 for SHA-384/512); compresses the last one or two
    /// blocks.
    @inlinable
    mutating func pad(lengthByteCount: Int, littleEndian: Bool = false, _ compress: (RawSpan) -> Void) {
        let bits = length &<< 3
        let lastWord = littleEndian ? bits.littleEndian : bits.bigEndian
        // Whether the length fits in the message's last block, or goes in another with nothing else in it.
        let fits = count &+ 1 <= size &- lengthByteCount
        endBlock(at: count, lastWord: fits ? lastWord : 0)
        if !fits {
            compress(block.span.bytes)
            var span = block.mutableSpan
            var bytes = MutableRawSpan(mutating: &span)
            for offset in stride(from: 0, to: size &- 16, by: 16) {
                bytes.storeBytes(of: SIMD16<UInt8>(), toByteOffset: offset, as: SIMD16<UInt8>.self)
            }
            bytes.storeBytes(of: SIMD2(0, lastWord), toByteOffset: size &- 16, as: SIMD2<UInt64>.self)
        }
        compress(block.span.bytes)
    }

    /// Ends the message at `end`, below `size`: 0x80 there, zeros after it, and `lastWord`'s bits in the last eight
    /// bytes. Sixteen bytes a store, as wide as the block functions' loads (a load that spans several smaller stores waits
    /// for them to reach the cache), and none over the message's whole sixteens, which may still be on their way.
    @inlinable
    @inline(__always)
    mutating func endBlock(at end: Int, lastWord: UInt64) {
        var span = block.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        // The sixteen bytes the message ends in: those before its end kept, the rest (an earlier block's) cleared.
        let start = end & ~15, last = size &- 16
        let positions = SIMD16<UInt8>(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)
        let ends = SIMD16(repeating: UInt8(truncatingIfNeeded: end & 15))
        let message = bytes.bytes.load(fromByteOffset: start, as: SIMD16<UInt8>.self)
        var ending = SIMD16<UInt8>().replacing(with: message, where: positions .< ends)
        ending.replace(with: SIMD16(repeating: 0x80), where: positions .== ends)
        if start < last {
            bytes.storeBytes(of: ending, toByteOffset: start, as: SIMD16<UInt8>.self)
            ending = SIMD16()
            for offset in stride(from: start &+ 16, to: last, by: 16) {
                bytes.storeBytes(of: ending, toByteOffset: offset, as: SIMD16<UInt8>.self)
            }
        }
        var words = bitCast(ending, to: SIMD2<UInt64>.self)
        words[1] |= lastWord
        bytes.storeBytes(of: words, toByteOffset: last, as: SIMD2<UInt64>.self)
    }
}

/// The block functions' shared parts.
enum SHA {
    /// `blocks` as whole `n`-byte blocks: a typed view, whose loop has one bound and whose blocks are read by `bitCast`
    /// with no checks within a block. (Four or eight checked loads a block kept a compare and a branch each: SHA-256's
    /// loop was 126 instructions with 8 compares and 9 branches.)
    ///
    /// - Precondition: `blocks` is whole blocks, as `HashBuffer` always passes. A partial block trapped in a checked load
    ///   before; a view would drop it silently.
    @inline(__always)
    @_lifetime(copy blocks)
    static func wholeBlocks<let n: Int>(_ blocks: RawSpan, of type: InlineArray<n, UInt8>.Type) -> Span<InlineArray<n, UInt8>> {
        precondition(blocks.byteCount % n == 0, "SHA blocks must be whole")
        return blocks.chunks(of: type)
    }

    /// A digest buffer's bytes as big-endian words (a digest's words: PBKDF2's U and T).
    @inline(__always)
    static func bigEndianWords(_ bytes: InlineArray<64, UInt8>) -> InlineArray<16, UInt32> {
        var words = bitCast(bytes, to: InlineArray<16, UInt32>.self)
        for index in 0..<16 {
            words[index] = UInt32(bigEndian: words[index])
        }
        return words
    }

    /// Writes `words` big-endian over the start of a digest buffer, keeping its other bytes.
    ///
    /// - Precondition: `n` is at most 16 (a constant: the check folds away).
    @inline(__always)
    static func storeBigEndianWords<let n: Int>(_ words: InlineArray<n, UInt32>, into bytes: inout InlineArray<64, UInt8>) {
        precondition(n <= 16, "A digest buffer holds 16 words")
        var all = bitCast(bytes, to: InlineArray<16, UInt32>.self)
        for index in 0..<n {
            all[index] = words[index].bigEndian
        }
        bytes = bitCast(all, to: InlineArray<64, UInt8>.self)
    }
}

/// Writes `words` big-endian to the start of `digest`, `count` of them.
@export(implementation)
func writeBigEndian<let n: Int>(_ words: InlineArray<n, UInt32>, count: Int, into digest: inout MutableRawSpan) {
    precondition(digest.byteCount >= 4 &* count, "The digest needs \(4 &* count) bytes")
    for index in 0..<count {
        digest.storeBytes(of: words[index].bigEndian, toByteOffset: 4 &* index, as: UInt32.self)
    }
}

// MARK: - SHA-1

/// SHA-1 (FIPS 180-4). Broken for collision resistance, but still what HMAC-SHA1 and PBKDF2-HMAC-SHA1 use where
/// formats require them (WinZip AES, TOTP); HMAC doesn't depend on collision resistance.
public struct SHA1: HashFunction {
    /// The state words H0…H4.
    @export(implementation) package var state: InlineArray<5, UInt32> = [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476, 0xC3D2_E1F0]
    @export(implementation) var buffer = HashBuffer<64>()

    /// 64.
    @inlinable public static var blockByteCount: Int { 64 }
    /// 20.
    @inlinable public static var digestByteCount: Int { 20 }

    /// A hash of nothing yet.
    @inlinable public init() {}

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    @inlinable
    public mutating func update(_ bytes: RawSpan) {
        var state = state
        buffer.absorb(bytes) { SHA1.compress(&state, blocks: $0) }
        self.state = state
    }

    /// Finishes the message and writes its 20-byte digest to the start of `digest`.
    ///
    /// - Parameter digest: Room for at least 20 bytes.
    @inlinable
    public mutating func finalize(into digest: inout MutableRawSpan) {
        var state = state
        buffer.pad(lengthByteCount: 8) { SHA1.compress(&state, blocks: $0) }
        writeBigEndian(state, count: 5, into: &digest)
    }

    /// Finishes the message and returns its digest.
    ///
    /// - Returns: The 20-byte digest.
    @inlinable
    public mutating func finalize() -> InlineArray<20, UInt8> {
        var digest = InlineArray<20, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        finalize(into: &bytes)
        return digest
    }

    /// The digest of `bytes`.
    ///
    /// - Parameter bytes: The whole message.
    /// - Returns: The 20-byte digest.
    @inlinable
    public static func hash(_ bytes: RawSpan) -> InlineArray<20, UInt8> {
        var hash = SHA1()
        hash.update(bytes)
        return hash.finalize()
    }

    /// Compresses whole 64-byte blocks into `state`.
    @usableFromInline
    package static func compress(_ state: inout InlineArray<5, UInt32>, blocks: RawSpan) {
        #if HardwareCrypto && arch(arm64) && !Portable
        compressWithInstructions(&state, blocks: blocks)
        #else
        compressPortably(&state, blocks: blocks)
        #endif
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// Four rounds per instruction: `sha1c`/`sha1p`/`sha1m` take ABCD, E, and four schedule words plus the
    /// round constant; `sha1su0`/`sha1su1` extend the schedule four words at a time.
    @inline(never)
    static func compressWithInstructions(_ state: inout InlineArray<5, UInt32>, blocks: RawSpan) {
        var abcd = SIMD4(state[0], state[1], state[2], state[3])
        var e = SIMD4<UInt32>(state[4], 0, 0, 0)
        let chunks = SHA.wholeBlocks(blocks, of: InlineArray<64, UInt8>.self)
        for index in chunks.indices {
            // The block's sixteen big-endian words, as four vectors.
            let block = ByteBlock(chunks[index])
            rounds(&abcd, &e, bytes_rev32(block.lanes0.vector), bytes_rev32(block.lanes1.vector),
                   bytes_rev32(block.lanes2.vector), bytes_rev32(block.lanes3.vector))
        }
        (state[0], state[1], state[2], state[3], state[4]) = (abcd[0], abcd[1], abcd[2], abcd[3], e[0])
    }

    /// One block's eighty rounds on `abcd` and `e` (E in lane 0, the others zero), the block's sixteen words given as four vectors (already in the
    /// hash's word order), the chaining values added at the end: the block function of both the byte path and
    /// PBKDF2's word loop (``pbkdf2Iterate(inner:outer:u:t:count:)``), whose blocks are words to begin with.
    @inline(__always)
    static func rounds(_ abcd: inout SIMD4<UInt32>, _ e: inout SIMD4<UInt32>, _ w0: SIMD4<UInt32>, _ w1: SIMD4<UInt32>,
                       _ w2: SIMD4<UInt32>, _ w3: SIMD4<UInt32>) {
        let k0 = SIMD4<UInt32>(repeating: 0x5A82_7999), k1 = SIMD4<UInt32>(repeating: 0x6ED9_EBA1)
        let k2 = SIMD4<UInt32>(repeating: 0x8F1B_BCDC), k3 = SIMD4<UInt32>(repeating: 0xCA62_C1D6)
        var (w0, w1, w2, w3) = (w0, w1, w2, w3)
        let (savedABCD, savedE) = (bytes_in_register_words(abcd), e)
        var (current, currentE) = (abcd, e)
        // 20 groups of four rounds; the function changes every 5. Written out: the compiler then keeps every
        // vector in a register and the constants hoisted.
        @inline(__always) func group(_ function: Int, _ k: SIMD4<UInt32>, _ w: SIMD4<UInt32>) {
            let next = bytes_sha1h_lane(current)
            switch function {
            case 0: current = bytes_sha1c_into(current, currentE, w &+ k)
            case 1: current = bytes_sha1p_into(current, currentE, w &+ k)
            default: current = bytes_sha1m_into(current, currentE, w &+ k)
            }
            currentE = next
        }
        @inline(__always) func schedule() {
            let next = bytes_sha1su1(bytes_sha1su0(w0, w1, w2), w3)
            (w0, w1, w2, w3) = (w1, w2, w3, next)
        }
        group(0, k0, w0); schedule(); group(0, k0, w0); schedule(); group(0, k0, w0); schedule()
        group(0, k0, w0); schedule(); group(0, k0, w0); schedule()
        group(1, k1, w0); schedule(); group(1, k1, w0); schedule(); group(1, k1, w0); schedule()
        group(1, k1, w0); schedule(); group(1, k1, w0); schedule()
        group(2, k2, w0); schedule(); group(2, k2, w0); schedule(); group(2, k2, w0); schedule()
        group(2, k2, w0); schedule(); group(2, k2, w0); schedule()
        group(1, k3, w0); schedule(); group(1, k3, w0); schedule(); group(1, k3, w0); schedule()
        group(1, k3, w0); schedule(); group(1, k3, w0)
        abcd = current &+ savedABCD
        // E kept and added as a vector, where `sha1h` leaves it: as a 32-bit integer it went to a general register and back
        // (`fmov`, `add`, `fmov`), on the chain into the next block's first `sha1c` (89 cycles a block against 83).
        e = currentE &+ savedE
    }
    #endif

    /// The portable block function: eighty rounds on a sixteen-word circular schedule.
    @inline(never)
    package static func compressPortably(_ state: inout InlineArray<5, UInt32>, blocks: RawSpan) {
        var h = (state[0], state[1], state[2], state[3], state[4])
        var w = InlineArray<16, UInt32>(repeating: 0)
        let chunks = SHA.wholeBlocks(blocks, of: InlineArray<64, UInt8>.self)
        for block in chunks.indices {
            let words = bitCast(chunks[block], to: InlineArray<16, UInt32>.self)
            for index in 0..<16 {
                w[index] = UInt32(bigEndian: words[index])
            }
            portableRounds(&h, &w)
        }
        (state[0], state[1], state[2], state[3], state[4]) = h
    }

    /// One block's eighty rounds on the chaining values `h`, the block's sixteen words in `w` (in the hash's word
    /// order; the schedule overwrites them), the chaining values added at the end: the portable block function of both
    /// the byte path and PBKDF2's word loop.
    ///
    /// `@inline(always)`: the SIL inliner declined `__always`'s hint in PBKDF2's loop, which calls it twice.
    @inline(always)
    static func portableRounds(_ h: inout (UInt32, UInt32, UInt32, UInt32, UInt32), _ w: inout InlineArray<16, UInt32>) {
        var (a, b, c, d, e) = h
        // Written out, five rounds at a time with the variables renamed instead of shifted (each round changes only e
        // and b: the next round's a is this one's e). Every round's number is a constant, so its function and constant
        // (fixed for each 20-round phase) and its schedule slot (`scheduleWord`'s `round >= 16` and indices) fold: a
        // loop over the groups chose the function and indexed the schedule at run time (5,283 instructions a PBKDF2
        // iteration against SHA-256's 3,605, 2026-12-21).
        @inline(__always) func round(_ a: UInt32, _ b: inout UInt32, _ c: UInt32, _ d: UInt32, _ e: inout UInt32,
                                     _ w: inout InlineArray<16, UInt32>, _ round: Int) {
            let (f, k): (UInt32, UInt32) = switch round / 20 {
            case 0: (d ^ (b & (c ^ d)), 0x5A82_7999)
            case 1: (b ^ c ^ d, 0x6ED9_EBA1)
            case 2: ((b & c) | (d & (b | c)), 0x8F1B_BCDC)
            default: (b ^ c ^ d, 0xCA62_C1D6)
            }
            e &+= a.rotatedLeft(by: 5) &+ f &+ k &+ scheduleWord(&w, round)
            b = b.rotatedLeft(by: 30)
        }
        @inline(__always) func five(_ a: inout UInt32, _ b: inout UInt32, _ c: inout UInt32, _ d: inout UInt32, _ e: inout UInt32,
                                    _ w: inout InlineArray<16, UInt32>, _ first: Int) {
            round(a, &b, c, d, &e, &w, first)
            round(e, &a, b, c, &d, &w, first &+ 1)
            round(d, &e, a, b, &c, &w, first &+ 2)
            round(c, &d, e, a, &b, &w, first &+ 3)
            round(b, &c, d, e, &a, &w, first &+ 4)
        }
        five(&a, &b, &c, &d, &e, &w, 0); five(&a, &b, &c, &d, &e, &w, 5)
        five(&a, &b, &c, &d, &e, &w, 10); five(&a, &b, &c, &d, &e, &w, 15)
        five(&a, &b, &c, &d, &e, &w, 20); five(&a, &b, &c, &d, &e, &w, 25)
        five(&a, &b, &c, &d, &e, &w, 30); five(&a, &b, &c, &d, &e, &w, 35)
        five(&a, &b, &c, &d, &e, &w, 40); five(&a, &b, &c, &d, &e, &w, 45)
        five(&a, &b, &c, &d, &e, &w, 50); five(&a, &b, &c, &d, &e, &w, 55)
        five(&a, &b, &c, &d, &e, &w, 60); five(&a, &b, &c, &d, &e, &w, 65)
        five(&a, &b, &c, &d, &e, &w, 70); five(&a, &b, &c, &d, &e, &w, 75)
        h.0 &+= a; h.1 &+= b; h.2 &+= c; h.3 &+= d; h.4 &+= e
    }

    /// PBKDF2-HMAC-SHA1's iterations as words (`PBKDF2.Chain.iterate`'s SHA-1 path): Uⱼ = HMAC(password, Uⱼ₋₁), each
    /// XORed into T, `count` times. Each HMAC is two blocks, the inner hash's and the outer's, both a 20-byte message
    /// after a block of padded key: the message's five words, then SHA-1's padding as constant words (0x80, zeros, and
    /// the length, (64 + 20) × 8 bits). The inner digest's words are the outer block's message, and the outer digest's
    /// the next U, so nothing is buffered, padded, or byte-swapped per iteration.
    ///
    /// - Parameters:
    ///   - inner: The HMAC's inner state after its padded key's block (its buffer empty).
    ///   - outer: The outer state, likewise.
    ///   - u: U, the last HMAC's digest bytes (the first 20 used, the rest kept).
    ///   - t: T, likewise.
    ///   - count: The iterations, 0 or more.
    @usableFromInline @inline(never)
    package static func pbkdf2Iterate(inner: InlineArray<5, UInt32>, outer: InlineArray<5, UInt32>, u: inout InlineArray<64, UInt8>,
                                      t: inout InlineArray<64, UInt8>, count: Int) {
        let uWords = SHA.bigEndianWords(u), tWords = SHA.bigEndianWords(t)
        var u0 = SIMD4(uWords[0], uWords[1], uWords[2], uWords[3]), u4 = uWords[4]
        var t0 = SIMD4(tWords[0], tWords[1], tWords[2], tWords[3]), t4 = tWords[4]
        #if HardwareCrypto && arch(arm64) && !Portable
        let innerABCD = SIMD4(inner[0], inner[1], inner[2], inner[3]), innerE = inner[4]
        let outerABCD = SIMD4(outer[0], outer[1], outer[2], outer[3]), outerE = outer[4]
        // The padding's words: 0x80 after the message's fifth word, the length in bits last.
        let zero = SIMD4<UInt32>(repeating: 0), length = SIMD4<UInt32>(0, 0, 0, (64 + 20) &* 8)
        for _ in 0..<count {
            var abcd = innerABCD, e = SIMD4(innerE, 0, 0, 0)
            rounds(&abcd, &e, u0, SIMD4(u4, 0x8000_0000, 0, 0), zero, length)
            let digest = abcd
            let digestE = e[0]
            abcd = outerABCD
            e = SIMD4(outerE, 0, 0, 0)
            rounds(&abcd, &e, digest, SIMD4(digestE, 0x8000_0000, 0, 0), zero, length)
            u0 = abcd
            u4 = e[0]
            t0 ^= u0
            t4 ^= u4
        }
        #else
        let innerH = (inner[0], inner[1], inner[2], inner[3], inner[4])
        let outerH = (outer[0], outer[1], outer[2], outer[3], outer[4])
        // The block's words: five of message, 0x80, zeros, and the length in bits.
        @inline(__always) func block(_ m0: SIMD4<UInt32>, _ m4: UInt32) -> InlineArray<16, UInt32> {
            [m0[0], m0[1], m0[2], m0[3], m4, 0x8000_0000, 0, 0, 0, 0, 0, 0, 0, 0, 0, (64 + 20) &* 8]
        }
        for _ in 0..<count {
            var h = innerH
            var w = block(u0, u4)
            portableRounds(&h, &w)
            w = block(SIMD4(h.0, h.1, h.2, h.3), h.4)
            h = outerH
            portableRounds(&h, &w)
            u0 = SIMD4(h.0, h.1, h.2, h.3)
            u4 = h.4
            t0 ^= u0
            t4 ^= u4
        }
        #endif
        SHA.storeBigEndianWords([u0[0], u0[1], u0[2], u0[3], u4] as InlineArray<5, UInt32>, into: &u)
        SHA.storeBigEndianWords([t0[0], t0[1], t0[2], t0[3], t4] as InlineArray<5, UInt32>, into: &t)
    }

    /// Schedule word `round` on a sixteen-word circular schedule `w`: for round 16 and later, W[t] = rol1(W[t-3] ^
    /// W[t-8] ^ W[t-14] ^ W[t-16]) replaces W[t-16] in its slot; earlier rounds read the block's words.
    @inline(__always)
    static func scheduleWord(_ w: inout InlineArray<16, UInt32>, _ round: Int) -> UInt32 {
        let index = round & 15
        if round >= 16 {
            let mixed = w[(round &- 3) & 15] ^ w[(round &- 8) & 15] ^ w[(round &- 14) & 15] ^ w[index]
            w[index] = mixed.rotatedLeft(by: 1)
        }
        return w[index]
    }

    /// The last sixteen words of a block's message schedule, W[64]…W[79]: what the eighty rounds' expansion leaves
    /// in its sixteen-word window. The schedule depends on the block alone, not the chaining state.
    ///
    /// RAR 2.9–4.x's key derivation needs them: unrar's `sha1_process_rar29` writes them back over the password
    /// buffer it hashes in place, and later rounds hash what was written.
    ///
    /// On Apple silicon, four `sha1su0`/`sha1su1` pairs per four words; elsewhere the portable compression's
    /// expansion.
    ///
    /// - Parameter block: One 64-byte block, read as big-endian words, as SHA-1 does.
    /// - Returns: W[64]…W[79], in order.
    public static func scheduleTail(of block: RawSpan) -> InlineArray<16, UInt32> {
        precondition(block.byteCount == 64, "A SHA-1 block is 64 bytes")
        let chunk = SHA.wholeBlocks(block, of: InlineArray<64, UInt8>.self)[0]
        #if HardwareCrypto && arch(arm64) && !Portable
        return scheduleTailWithInstructions(chunk)
        #else
        return scheduleTailPortably(chunk)
        #endif
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// ``scheduleTail(of:)`` with `sha1su0`/`sha1su1`: sixteen steps of four words each, as the hardware compression
    /// extends its schedule.
    package static func scheduleTailWithInstructions(_ chunk: InlineArray<64, UInt8>) -> InlineArray<16, UInt32> {
        let block = ByteBlock(chunk)
        var w0 = bytes_rev32(block.lanes0.vector)
        var w1 = bytes_rev32(block.lanes1.vector)
        var w2 = bytes_rev32(block.lanes2.vector)
        var w3 = bytes_rev32(block.lanes3.vector)
        for _ in 0..<16 {
            let next = bytes_sha1su1(bytes_sha1su0(w0, w1, w2), w3)
            (w0, w1, w2, w3) = (w1, w2, w3, next)
        }
        let vectors: InlineArray<4, SIMD4<UInt32>> = [w0, w1, w2, w3]
        return bitCast(vectors, to: InlineArray<16, UInt32>.self)
    }
    #endif

    /// ``scheduleTail(of:)`` on the portable compression's expansion: after round 79, slot `k` holds W[64 + k].
    package static func scheduleTailPortably(_ chunk: InlineArray<64, UInt8>) -> InlineArray<16, UInt32> {
        let words = bitCast(chunk, to: InlineArray<16, UInt32>.self)
        var w = InlineArray<16, UInt32>(repeating: 0)
        for index in 0..<16 {
            w[index] = UInt32(bigEndian: words[index])
        }
        for round in 16..<80 {
            _ = scheduleWord(&w, round)
        }
        return w
    }
}

// MARK: - SHA-256

/// SHA-256 (FIPS 180-4): TLS 1.3's hash for its `…_SHA256` suites, and HKDF's.
public struct SHA256: HashFunction {
    /// The state words H0…H7.
    @export(implementation) package var state: InlineArray<8, UInt32> = [
        0x6A09_E667, 0xBB67_AE85, 0x3C6E_F372, 0xA54F_F53A, 0x510E_527F, 0x9B05_688C, 0x1F83_D9AB, 0x5BE0_CD19,
    ]
    @export(implementation) var buffer = HashBuffer<64>()

    /// 64.
    @inlinable public static var blockByteCount: Int { 64 }
    /// 32.
    @inlinable public static var digestByteCount: Int { 32 }

    /// A hash of nothing yet.
    @inlinable public init() {}

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    @inlinable
    public mutating func update(_ bytes: RawSpan) {
        var state = state
        buffer.absorb(bytes) { SHA256.compress(&state, blocks: $0) }
        self.state = state
    }

    /// Finishes the message and writes its 32-byte digest to the start of `digest`.
    ///
    /// - Parameter digest: Room for at least 32 bytes.
    @inlinable
    public mutating func finalize(into digest: inout MutableRawSpan) {
        var state = state
        buffer.pad(lengthByteCount: 8) { SHA256.compress(&state, blocks: $0) }
        writeBigEndian(state, count: 8, into: &digest)
    }

    /// Finishes the message and returns its digest.
    ///
    /// - Returns: The 32-byte digest.
    @inlinable
    public mutating func finalize() -> InlineArray<32, UInt8> {
        var digest = InlineArray<32, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        finalize(into: &bytes)
        return digest
    }

    /// The digest of `bytes`.
    ///
    /// - Parameter bytes: The whole message.
    /// - Returns: The 32-byte digest.
    @inlinable
    public static func hash(_ bytes: RawSpan) -> InlineArray<32, UInt8> {
        var hash = SHA256()
        hash.update(bytes)
        return hash.finalize()
    }

    /// Adds `firstBytes` to `first`'s message and `secondBytes` to `second`'s: the same states as `update` on each, with
    /// the whole blocks the two have in common compressed together (`compress(_:blocks:_:blocks:)`) and the longer
    /// one's other blocks alone. HMAC's two-message update is this on the inner hashes.
    ///
    /// - Parameters:
    ///   - first: A hash.
    ///   - firstBytes: The next bytes of `first`'s message.
    ///   - second: Another hash.
    ///   - secondBytes: The next bytes of `second`'s message, of any length.
    @usableFromInline
    package static func update(_ first: inout SHA256, with firstBytes: RawSpan, _ second: inout SHA256, with secondBytes: RawSpan) {
        // The states in locals, as `update` keeps them: the closures below capture them, not the hashes.
        var firstState = first.state, secondState = second.state
        // Each partial block completed alone, so the rest of both starts on a block boundary.
        let firstRest = first.buffer.startAbsorbing(firstBytes) { SHA256.compress(&firstState, blocks: $0) }
        let secondRest = second.buffer.startAbsorbing(secondBytes) { SHA256.compress(&secondState, blocks: $0) }
        let firstWhole = firstRest.byteCount & ~63, secondWhole = secondRest.byteCount & ~63
        let common = min(firstWhole, secondWhole)
        if common > 0 {
            compress(&firstState, blocks: firstRest.extracting(first: common), &secondState, blocks: secondRest.extracting(first: common))
        }
        if firstWhole > common { compress(&firstState, blocks: firstRest.extracting(common..<firstWhole)) }
        if secondWhole > common { compress(&secondState, blocks: secondRest.extracting(common..<secondWhole)) }
        first.buffer.keep(firstRest.extracting(droppingFirst: firstWhole))
        second.buffer.keep(secondRest.extracting(droppingFirst: secondWhole))
        first.state = firstState
        second.state = secondState
    }

    /// The round constants: the first 32 bits of the fractional parts of the first 64 primes' cube roots.
    static let roundConstants: InlineArray<64, UInt32> = [
        0x428A_2F98, 0x7137_4491, 0xB5C0_FBCF, 0xE9B5_DBA5, 0x3956_C25B, 0x59F1_11F1, 0x923F_82A4, 0xAB1C_5ED5,
        0xD807_AA98, 0x1283_5B01, 0x2431_85BE, 0x550C_7DC3, 0x72BE_5D74, 0x80DE_B1FE, 0x9BDC_06A7, 0xC19B_F174,
        0xE49B_69C1, 0xEFBE_4786, 0x0FC1_9DC6, 0x240C_A1CC, 0x2DE9_2C6F, 0x4A74_84AA, 0x5CB0_A9DC, 0x76F9_88DA,
        0x983E_5152, 0xA831_C66D, 0xB003_27C8, 0xBF59_7FC7, 0xC6E0_0BF3, 0xD5A7_9147, 0x06CA_6351, 0x1429_2967,
        0x27B7_0A85, 0x2E1B_2138, 0x4D2C_6DFC, 0x5338_0D13, 0x650A_7354, 0x766A_0ABB, 0x81C2_C92E, 0x9272_2C85,
        0xA2BF_E8A1, 0xA81A_664B, 0xC24B_8B70, 0xC76C_51A3, 0xD192_E819, 0xD699_0624, 0xF40E_3585, 0x106A_A070,
        0x19A4_C116, 0x1E37_6C08, 0x2748_774C, 0x34B0_BCB5, 0x391C_0CB3, 0x4ED8_AA4A, 0x5B9C_CA4F, 0x682E_6FF3,
        0x748F_82EE, 0x78A5_636F, 0x84C8_7814, 0x8CC7_0208, 0x90BE_FFFA, 0xA450_6CEB, 0xBEF9_A3F7, 0xC671_78F2,
    ]

    /// Compresses whole 64-byte blocks into `state`.
    @usableFromInline
    package static func compress(_ state: inout InlineArray<8, UInt32>, blocks: RawSpan) {
        #if HardwareCrypto && arch(arm64) && !Portable
        compressWithInstructions(&state, blocks: blocks)
        #else
        compressPortably(&state, blocks: blocks)
        #endif
    }

    /// Compresses `firstBlocks` into `first` and `secondBlocks` into `second`, the same number of whole blocks each.
    /// With the SHA instructions, two independent streams in one loop: one stream is bound by the instructions'
    /// latency, so the second's run in the gaps (1.5x the bytes a second). Elsewhere, the portable function on each.
    ///
    /// - Precondition: `firstBlocks` and `secondBlocks` are the same length.
    @usableFromInline
    package static func compress(_ first: inout InlineArray<8, UInt32>, blocks firstBlocks: RawSpan, _ second: inout InlineArray<8, UInt32>,
                                 blocks secondBlocks: RawSpan) {
        precondition(firstBlocks.byteCount == secondBlocks.byteCount, "SHA-256 streams compressed together are the same length")
        #if HardwareCrypto && arch(arm64) && !Portable
        compressWithInstructions(&first, blocks: firstBlocks, &second, blocks: secondBlocks)
        #else
        compressPortably(&first, blocks: firstBlocks)
        compressPortably(&second, blocks: secondBlocks)
        #endif
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// Two streams in one loop: the one-stream function's rounds for each, interleaved instruction by instruction, so
    /// each `sha256h`/`sha256h2` has an independent one beside it while it waits for its own last result.
    @inline(never)
    static func compressWithInstructions(_ first: inout InlineArray<8, UInt32>, blocks firstBlocks: RawSpan, _ second: inout InlineArray<8, UInt32>,
                                         blocks secondBlocks: RawSpan) {
        var abcd = SIMD4(first[0], first[1], first[2], first[3])
        var efgh = SIMD4(first[4], first[5], first[6], first[7])
        var otherABCD = SIMD4(second[0], second[1], second[2], second[3])
        var otherEFGH = SIMD4(second[4], second[5], second[6], second[7])
        let k = roundConstants
        @inline(__always) func constants(_ group: Int) -> SIMD4<UInt32> {
            SIMD4(k[4 &* group], k[4 &* group &+ 1], k[4 &* group &+ 2], k[4 &* group &+ 3])
        }
        let c0 = constants(0), c1 = constants(1), c2 = constants(2), c3 = constants(3)
        let c4 = constants(4), c5 = constants(5), c6 = constants(6), c7 = constants(7)
        let c8 = constants(8), c9 = constants(9), c10 = constants(10), c11 = constants(11)
        let c12 = constants(12), c13 = constants(13), c14 = constants(14), c15 = constants(15)
        let chunks = SHA.wholeBlocks(firstBlocks, of: InlineArray<64, UInt8>.self)
        let otherChunks = SHA.wholeBlocks(secondBlocks, of: InlineArray<64, UInt8>.self)
        precondition(chunks.count == otherChunks.count, "SHA-256 streams compressed together are the same length")
        for index in chunks.indices {
            let (savedABCD, savedEFGH, savedOtherABCD, savedOtherEFGH) = (abcd, efgh, otherABCD, otherEFGH)
            let block = ByteBlock(chunks[index]), otherBlock = ByteBlock(otherChunks[index])
            var w0 = bytes_rev32(block.lanes0.vector), x0 = bytes_rev32(otherBlock.lanes0.vector)
            var w1 = bytes_rev32(block.lanes1.vector), x1 = bytes_rev32(otherBlock.lanes1.vector)
            var w2 = bytes_rev32(block.lanes2.vector), x2 = bytes_rev32(otherBlock.lanes2.vector)
            var w3 = bytes_rev32(block.lanes3.vector), x3 = bytes_rev32(otherBlock.lanes3.vector)
            // Four rounds of each stream: the first with schedule words `w`, the second with `x`.
            @inline(__always) func quads(_ w: SIMD4<UInt32>, _ x: SIMD4<UInt32>, _ c: SIMD4<UInt32>) {
                let wk = w &+ c, xk = x &+ c
                let previous = abcd, otherPrevious = otherABCD
                abcd = bytes_sha256h(abcd, efgh, wk)
                otherABCD = bytes_sha256h(otherABCD, otherEFGH, xk)
                efgh = bytes_sha256h2(efgh, previous, wk)
                otherEFGH = bytes_sha256h2(otherEFGH, otherPrevious, xk)
            }
            quads(w0, x0, c0); w0 = bytes_sha256su1(bytes_sha256su0(w0, w1), w2, w3); x0 = bytes_sha256su1(bytes_sha256su0(x0, x1), x2, x3)
            quads(w1, x1, c1); w1 = bytes_sha256su1(bytes_sha256su0(w1, w2), w3, w0); x1 = bytes_sha256su1(bytes_sha256su0(x1, x2), x3, x0)
            quads(w2, x2, c2); w2 = bytes_sha256su1(bytes_sha256su0(w2, w3), w0, w1); x2 = bytes_sha256su1(bytes_sha256su0(x2, x3), x0, x1)
            quads(w3, x3, c3); w3 = bytes_sha256su1(bytes_sha256su0(w3, w0), w1, w2); x3 = bytes_sha256su1(bytes_sha256su0(x3, x0), x1, x2)
            quads(w0, x0, c4); w0 = bytes_sha256su1(bytes_sha256su0(w0, w1), w2, w3); x0 = bytes_sha256su1(bytes_sha256su0(x0, x1), x2, x3)
            quads(w1, x1, c5); w1 = bytes_sha256su1(bytes_sha256su0(w1, w2), w3, w0); x1 = bytes_sha256su1(bytes_sha256su0(x1, x2), x3, x0)
            quads(w2, x2, c6); w2 = bytes_sha256su1(bytes_sha256su0(w2, w3), w0, w1); x2 = bytes_sha256su1(bytes_sha256su0(x2, x3), x0, x1)
            quads(w3, x3, c7); w3 = bytes_sha256su1(bytes_sha256su0(w3, w0), w1, w2); x3 = bytes_sha256su1(bytes_sha256su0(x3, x0), x1, x2)
            quads(w0, x0, c8); w0 = bytes_sha256su1(bytes_sha256su0(w0, w1), w2, w3); x0 = bytes_sha256su1(bytes_sha256su0(x0, x1), x2, x3)
            quads(w1, x1, c9); w1 = bytes_sha256su1(bytes_sha256su0(w1, w2), w3, w0); x1 = bytes_sha256su1(bytes_sha256su0(x1, x2), x3, x0)
            quads(w2, x2, c10); w2 = bytes_sha256su1(bytes_sha256su0(w2, w3), w0, w1); x2 = bytes_sha256su1(bytes_sha256su0(x2, x3), x0, x1)
            quads(w3, x3, c11); w3 = bytes_sha256su1(bytes_sha256su0(w3, w0), w1, w2); x3 = bytes_sha256su1(bytes_sha256su0(x3, x0), x1, x2)
            quads(w0, x0, c12)
            quads(w1, x1, c13)
            quads(w2, x2, c14)
            quads(w3, x3, c15)
            abcd &+= savedABCD
            efgh &+= savedEFGH
            otherABCD &+= savedOtherABCD
            otherEFGH &+= savedOtherEFGH
        }
        (first[0], first[1], first[2], first[3]) = (abcd[0], abcd[1], abcd[2], abcd[3])
        (first[4], first[5], first[6], first[7]) = (efgh[0], efgh[1], efgh[2], efgh[3])
        (second[0], second[1], second[2], second[3]) = (otherABCD[0], otherABCD[1], otherABCD[2], otherABCD[3])
        (second[4], second[5], second[6], second[7]) = (otherEFGH[0], otherEFGH[1], otherEFGH[2], otherEFGH[3])
    }

    /// Four rounds per `sha256h`/`sha256h2` pair; `sha256su0`/`sha256su1` extend the schedule four words at a time.
    @inline(never)
    static func compressWithInstructions(_ state: inout InlineArray<8, UInt32>, blocks: RawSpan) {
        var abcd = SIMD4(state[0], state[1], state[2], state[3])
        var efgh = SIMD4(state[4], state[5], state[6], state[7])
        let constants = ConstantVectors()
        let chunks = SHA.wholeBlocks(blocks, of: InlineArray<64, UInt8>.self)
        for index in chunks.indices {
            let block = ByteBlock(chunks[index])
            rounds(&abcd, &efgh, bytes_rev32(block.lanes0.vector), bytes_rev32(block.lanes1.vector),
                   bytes_rev32(block.lanes2.vector), bytes_rev32(block.lanes3.vector), constants)
        }
        (state[0], state[1], state[2], state[3]) = (abcd[0], abcd[1], abcd[2], abcd[3])
        (state[4], state[5], state[6], state[7]) = (efgh[0], efgh[1], efgh[2], efgh[3])
    }

    /// The round constants as sixteen vectors, made once before a loop over blocks: in a loop over the groups, building
    /// each from the table and the schedule's conditional kept the loop rolled (2.8x CryptoKit's instructions).
    struct ConstantVectors {
        let c0, c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11, c12, c13, c14, c15: SIMD4<UInt32>

        @inline(__always)
        init() {
            let k = SHA256.roundConstants
            @inline(__always) func constants(_ group: Int) -> SIMD4<UInt32> {
                SIMD4(k[4 &* group], k[4 &* group &+ 1], k[4 &* group &+ 2], k[4 &* group &+ 3])
            }
            (c0, c1, c2, c3) = (constants(0), constants(1), constants(2), constants(3))
            (c4, c5, c6, c7) = (constants(4), constants(5), constants(6), constants(7))
            (c8, c9, c10, c11) = (constants(8), constants(9), constants(10), constants(11))
            (c12, c13, c14, c15) = (constants(12), constants(13), constants(14), constants(15))
        }
    }

    /// One block's 64 rounds on `abcd` and `efgh`, the block's sixteen words given as four vectors (already in the
    /// hash's word order), the chaining values added at the end: the block function of both the byte path and PBKDF2's
    /// word loop (``pbkdf2Iterate(inner:outer:u:t:count:)``), whose blocks are words to begin with.
    @inline(__always)
    static func rounds(_ abcd: inout SIMD4<UInt32>, _ efgh: inout SIMD4<UInt32>, _ w0: SIMD4<UInt32>, _ w1: SIMD4<UInt32>,
                       _ w2: SIMD4<UInt32>, _ w3: SIMD4<UInt32>, _ c: ConstantVectors) {
        var (w0, w1, w2, w3) = (w0, w1, w2, w3)
        let (savedABCD, savedEFGH) = (bytes_in_register_words(abcd), bytes_in_register_words(efgh))
        var (current, currentEFGH) = (abcd, efgh)
        // Four rounds with the next schedule words `w`, then (while the schedule continues) the next four words.
        @inline(__always) func quad(_ w: SIMD4<UInt32>, _ c: SIMD4<UInt32>) {
            let wk = w &+ c
            let previous = bytes_in_register_words(current)
            current = bytes_sha256h_into(current, currentEFGH, wk)
            currentEFGH = bytes_sha256h2_into(currentEFGH, previous, wk)
        }
        // Both instructions run in place (`bytes_sha256h_into`, `bytes_sha256h2_into`), and the copies are the old ABCD
        // for `sha256h2` and the chaining values (`bytes_in_register_words`): with the intrinsics LLVM ran `sha256h` on a
        // fresh copy of ABCD, 93.2 cycles a block over 1 MB against 83.3 now (M1 Max). Each instruction reads the other
        // half one cycle later than its own (5 against 4), so a block's floor is 16 quads of 5 cycles plus the chaining
        // add: 83.0 in an assembly probe in any order of the schedule instructions, the libraries' figure too.
        quad(w0, c.c0); w0 = bytes_sha256su1(bytes_sha256su0(w0, w1), w2, w3)
        quad(w1, c.c1); w1 = bytes_sha256su1(bytes_sha256su0(w1, w2), w3, w0)
        quad(w2, c.c2); w2 = bytes_sha256su1(bytes_sha256su0(w2, w3), w0, w1)
        quad(w3, c.c3); w3 = bytes_sha256su1(bytes_sha256su0(w3, w0), w1, w2)
        quad(w0, c.c4); w0 = bytes_sha256su1(bytes_sha256su0(w0, w1), w2, w3)
        quad(w1, c.c5); w1 = bytes_sha256su1(bytes_sha256su0(w1, w2), w3, w0)
        quad(w2, c.c6); w2 = bytes_sha256su1(bytes_sha256su0(w2, w3), w0, w1)
        quad(w3, c.c7); w3 = bytes_sha256su1(bytes_sha256su0(w3, w0), w1, w2)
        quad(w0, c.c8); w0 = bytes_sha256su1(bytes_sha256su0(w0, w1), w2, w3)
        quad(w1, c.c9); w1 = bytes_sha256su1(bytes_sha256su0(w1, w2), w3, w0)
        quad(w2, c.c10); w2 = bytes_sha256su1(bytes_sha256su0(w2, w3), w0, w1)
        quad(w3, c.c11); w3 = bytes_sha256su1(bytes_sha256su0(w3, w0), w1, w2)
        quad(w0, c.c12)
        quad(w1, c.c13)
        quad(w2, c.c14)
        quad(w3, c.c15)
        abcd = current &+ savedABCD
        efgh = currentEFGH &+ savedEFGH
    }
    #endif

    /// The portable block function: 64 rounds on a sixteen-word circular schedule.
    @inline(never)
    package static func compressPortably(_ state: inout InlineArray<8, UInt32>, blocks: RawSpan) {
        var w = InlineArray<16, UInt32>(repeating: 0)
        let chunks = SHA.wholeBlocks(blocks, of: InlineArray<64, UInt8>.self)
        for block in chunks.indices {
            let words = bitCast(chunks[block], to: InlineArray<16, UInt32>.self)
            for index in 0..<16 {
                w[index] = UInt32(bigEndian: words[index])
            }
            portableRounds(&state, &w)
        }
    }

    /// One block's 64 rounds on the chaining values `state`, the block's sixteen words in `w` (in the hash's word
    /// order; the schedule overwrites them), the chaining values added at the end: the portable block function of both
    /// the byte path and PBKDF2's word loop.
    @inline(__always)
    static func portableRounds(_ state: inout InlineArray<8, UInt32>, _ w: inout InlineArray<16, UInt32>) {
        let k = roundConstants
        var (a, b, c, d) = (state[0], state[1], state[2], state[3])
        var (e, f, g, h) = (state[4], state[5], state[6], state[7])
        // Eight rounds at a time with the variables renamed instead of shifted (each round changes only d and h:
        // the next round's a is this one's h), as C implementations unroll it; the rolled loop shifted eight words
        // a round and branched on the schedule. Choice and majority in their four- and three-operation forms.
        // Rounds 0–15 read the block's words; each later pass of 16 extends the schedule in place, word j of the
        // pass at index j (a constant in each written-out round). The schedule is passed `inout`, not captured: a
        // captured `var` cost an exclusivity check (`swift_beginAccess`) per access.
        @inline(__always) func word(_ w: inout InlineArray<16, UInt32>, _ base: Int, _ j: Int) -> UInt32 {
            if base > 0 {
                let w15 = w[(j &+ 1) & 15], w2 = w[(j &+ 14) & 15]
                let s0 = w15.rotatedRight(by: 7) ^ w15.rotatedRight(by: 18) ^ (w15 &>> 3)
                let s1 = w2.rotatedRight(by: 17) ^ w2.rotatedRight(by: 19) ^ (w2 &>> 10)
                w[j] = w[j] &+ s0 &+ w[(j &+ 9) & 15] &+ s1
            }
            return w[j] &+ k[base &+ j]
        }
        @inline(__always) func round(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: inout UInt32, _ e: UInt32, _ f: UInt32,
                                     _ g: UInt32, _ h: inout UInt32, _ w: inout InlineArray<16, UInt32>, _ base: Int, _ j: Int) {
            let sum1 = e.rotatedRight(by: 6) ^ e.rotatedRight(by: 11) ^ e.rotatedRight(by: 25)
            let temp1 = h &+ sum1 &+ (g ^ (e & (f ^ g))) &+ word(&w, base, j)
            let sum0 = a.rotatedRight(by: 2) ^ a.rotatedRight(by: 13) ^ a.rotatedRight(by: 22)
            d &+= temp1
            h = temp1 &+ sum0 &+ ((a & b) | (c & (a | b)))
        }
        @inline(__always) func sixteen(_ w: inout InlineArray<16, UInt32>, _ base: Int) {
            round(a, b, c, &d, e, f, g, &h, &w, base, 0); round(h, a, b, &c, d, e, f, &g, &w, base, 1)
            round(g, h, a, &b, c, d, e, &f, &w, base, 2); round(f, g, h, &a, b, c, d, &e, &w, base, 3)
            round(e, f, g, &h, a, b, c, &d, &w, base, 4); round(d, e, f, &g, h, a, b, &c, &w, base, 5)
            round(c, d, e, &f, g, h, a, &b, &w, base, 6); round(b, c, d, &e, f, g, h, &a, &w, base, 7)
            round(a, b, c, &d, e, f, g, &h, &w, base, 8); round(h, a, b, &c, d, e, f, &g, &w, base, 9)
            round(g, h, a, &b, c, d, e, &f, &w, base, 10); round(f, g, h, &a, b, c, d, &e, &w, base, 11)
            round(e, f, g, &h, a, b, c, &d, &w, base, 12); round(d, e, f, &g, h, a, b, &c, &w, base, 13)
            round(c, d, e, &f, g, h, a, &b, &w, base, 14); round(b, c, d, &e, f, g, h, &a, &w, base, 15)
        }
        sixteen(&w, 0)
        sixteen(&w, 16)
        sixteen(&w, 32)
        sixteen(&w, 48)
        state[0] &+= a; state[1] &+= b; state[2] &+= c; state[3] &+= d
        state[4] &+= e; state[5] &+= f; state[6] &+= g; state[7] &+= h
    }

    /// PBKDF2-HMAC-SHA256's iterations as words (`PBKDF2.Chain.iterate`'s SHA-256 path): Uⱼ = HMAC(password, Uⱼ₋₁),
    /// each XORed into T, `count` times. Each HMAC is two blocks, the inner hash's and the outer's, both a 32-byte
    /// message after a block of padded key: the message's eight words, then SHA-256's padding as constant words (0x80,
    /// zeros, and the length, (64 + 32) × 8 bits). The inner digest's words are the outer block's message, and the outer
    /// digest's the next U, so nothing is buffered, padded, or byte-swapped per iteration.
    ///
    /// - Parameters:
    ///   - inner: The HMAC's inner state after its padded key's block (its buffer empty).
    ///   - outer: The outer state, likewise.
    ///   - u: U, the last HMAC's digest bytes (the first 32 used, the rest kept).
    ///   - t: T, likewise.
    ///   - count: The iterations, 0 or more.
    @usableFromInline @inline(never)
    package static func pbkdf2Iterate(inner: InlineArray<8, UInt32>, outer: InlineArray<8, UInt32>, u: inout InlineArray<64, UInt8>,
                                      t: inout InlineArray<64, UInt8>, count: Int) {
        let uWords = SHA.bigEndianWords(u), tWords = SHA.bigEndianWords(t)
        var u0 = SIMD4(uWords[0], uWords[1], uWords[2], uWords[3]), u1 = SIMD4(uWords[4], uWords[5], uWords[6], uWords[7])
        var t0 = SIMD4(tWords[0], tWords[1], tWords[2], tWords[3]), t1 = SIMD4(tWords[4], tWords[5], tWords[6], tWords[7])
        #if HardwareCrypto && arch(arm64) && !Portable
        let innerABCD = SIMD4(inner[0], inner[1], inner[2], inner[3]), innerEFGH = SIMD4(inner[4], inner[5], inner[6], inner[7])
        let outerABCD = SIMD4(outer[0], outer[1], outer[2], outer[3]), outerEFGH = SIMD4(outer[4], outer[5], outer[6], outer[7])
        // The padding's words: 0x80 right after the message, the length in bits last.
        let pad = SIMD4<UInt32>(0x8000_0000, 0, 0, 0), length = SIMD4<UInt32>(0, 0, 0, (64 + 32) &* 8)
        let constants = ConstantVectors()
        for _ in 0..<count {
            var abcd = innerABCD, efgh = innerEFGH
            rounds(&abcd, &efgh, u0, u1, pad, length, constants)
            let (digest0, digest1) = (abcd, efgh)
            abcd = outerABCD
            efgh = outerEFGH
            rounds(&abcd, &efgh, digest0, digest1, pad, length, constants)
            u0 = abcd
            u1 = efgh
            t0 ^= u0
            t1 ^= u1
        }
        #else
        // The block's words: eight of message, 0x80, zeros, and the length in bits.
        @inline(__always) func block(_ m0: SIMD4<UInt32>, _ m1: SIMD4<UInt32>) -> InlineArray<16, UInt32> {
            [m0[0], m0[1], m0[2], m0[3], m1[0], m1[1], m1[2], m1[3], 0x8000_0000, 0, 0, 0, 0, 0, 0, (64 + 32) &* 8]
        }
        for _ in 0..<count {
            var state = inner
            var w = block(u0, u1)
            portableRounds(&state, &w)
            w = block(SIMD4(state[0], state[1], state[2], state[3]), SIMD4(state[4], state[5], state[6], state[7]))
            state = outer
            portableRounds(&state, &w)
            u0 = SIMD4(state[0], state[1], state[2], state[3])
            u1 = SIMD4(state[4], state[5], state[6], state[7])
            t0 ^= u0
            t1 ^= u1
        }
        #endif
        SHA.storeBigEndianWords([u0[0], u0[1], u0[2], u0[3], u1[0], u1[1], u1[2], u1[3]] as InlineArray<8, UInt32>, into: &u)
        SHA.storeBigEndianWords([t0[0], t0[1], t0[2], t0[3], t1[0], t1[1], t1[2], t1[3]] as InlineArray<8, UInt32>, into: &t)
    }
}

// MARK: - SHA-224

/// SHA-224 (FIPS 180-4): SHA-256's block function from other initial values, its digest the first 28 bytes. RFC 6979's
/// deterministic ECDSA lists it among its hashes.
public struct SHA224: HashFunction {
    /// The state words H0…H7: the second 32 bits of the fractional parts of the 9th through 16th primes' square roots.
    @export(implementation) package var state: InlineArray<8, UInt32> = [
        0xC105_9ED8, 0x367C_D507, 0x3070_DD17, 0xF70E_5939, 0xFFC0_0B31, 0x6858_1511, 0x64F9_8FA7, 0xBEFA_4FA4,
    ]
    @export(implementation) var buffer = HashBuffer<64>()

    /// 64.
    @inlinable public static var blockByteCount: Int { 64 }
    /// 28.
    @inlinable public static var digestByteCount: Int { 28 }

    /// A hash of nothing yet.
    @inlinable public init() {}

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    @inlinable
    public mutating func update(_ bytes: RawSpan) {
        var state = state
        buffer.absorb(bytes) { SHA256.compress(&state, blocks: $0) }
        self.state = state
    }

    /// Finishes the message and writes its 28-byte digest to the start of `digest`.
    ///
    /// - Parameter digest: Room for at least 28 bytes.
    @inlinable
    public mutating func finalize(into digest: inout MutableRawSpan) {
        var state = state
        buffer.pad(lengthByteCount: 8) { SHA256.compress(&state, blocks: $0) }
        writeBigEndian(state, count: 7, into: &digest)
    }

    /// Finishes the message and returns its digest.
    ///
    /// - Returns: The 28-byte digest.
    @inlinable
    public mutating func finalize() -> InlineArray<28, UInt8> {
        var digest = InlineArray<28, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        finalize(into: &bytes)
        return digest
    }

    /// The digest of `bytes`.
    ///
    /// - Parameter bytes: The whole message.
    /// - Returns: The 28-byte digest.
    @inlinable
    public static func hash(_ bytes: RawSpan) -> InlineArray<28, UInt8> {
        var hash = SHA224()
        hash.update(bytes)
        return hash.finalize()
    }
}

// MARK: - SHA-512 and SHA-384

/// The 128-byte-block hashes, SHA-512 and SHA-384 (FIPS 180-4): one block function and buffer, with different
/// initial values and digest lengths. On Apple silicon the block function uses ARM's SHA-512 instructions, two rounds
/// per `sha512h`/`sha512h2` pair; elsewhere, plain Swift.
@usableFromInline
package struct SHA512Core: Sendable, BitwiseCopyable {
    @usableFromInline package var state: InlineArray<8, UInt64>
    @usableFromInline var buffer = HashBuffer<128>()

    @inlinable init(state: InlineArray<8, UInt64>) { self.state = state }

    @inlinable
    mutating func update(_ bytes: RawSpan) {
        var state = state
        buffer.absorb(bytes) { SHA512Core.compress(&state, blocks: $0) }
        self.state = state
    }

    /// Pads, and writes the first `count` words (an even number) big-endian.
    @inlinable
    mutating func finalize(words count: Int, into digest: inout MutableRawSpan) {
        var state = state
        buffer.pad(lengthByteCount: 16) { SHA512Core.compress(&state, blocks: $0) }
        precondition(digest.byteCount >= 8 &* count, "The digest needs \(8 &* count) bytes")
        // Two words a store: a reader that loads the digest 16 bytes at a time (a copy) would wait for two smaller
        // stores to reach the cache. A 64-byte message hashes 8% faster this way (HMAC 2% slower; SHA-256, whose digest
        // is written a word at a time, gained nothing and its HMAC lost 4%).
        for index in stride(from: 0, to: count, by: 2) {
            digest.storeBytes(of: SIMD2(state[index].bigEndian, state[index &+ 1].bigEndian), toByteOffset: 8 &* index, as: SIMD2<UInt64>.self)
        }
    }

    /// The round constants: the first 64 bits of the fractional parts of the first 80 primes' cube roots.
    static let roundConstants: InlineArray<80, UInt64> = [
        0x428A_2F98_D728_AE22, 0x7137_4491_23EF_65CD, 0xB5C0_FBCF_EC4D_3B2F, 0xE9B5_DBA5_8189_DBBC, 0x3956_C25B_F348_B538,
        0x59F1_11F1_B605_D019, 0x923F_82A4_AF19_4F9B, 0xAB1C_5ED5_DA6D_8118, 0xD807_AA98_A303_0242, 0x1283_5B01_4570_6FBE,
        0x2431_85BE_4EE4_B28C, 0x550C_7DC3_D5FF_B4E2, 0x72BE_5D74_F27B_896F, 0x80DE_B1FE_3B16_96B1, 0x9BDC_06A7_25C7_1235,
        0xC19B_F174_CF69_2694, 0xE49B_69C1_9EF1_4AD2, 0xEFBE_4786_384F_25E3, 0x0FC1_9DC6_8B8C_D5B5, 0x240C_A1CC_77AC_9C65,
        0x2DE9_2C6F_592B_0275, 0x4A74_84AA_6EA6_E483, 0x5CB0_A9DC_BD41_FBD4, 0x76F9_88DA_8311_53B5, 0x983E_5152_EE66_DFAB,
        0xA831_C66D_2DB4_3210, 0xB003_27C8_98FB_213F, 0xBF59_7FC7_BEEF_0EE4, 0xC6E0_0BF3_3DA8_8FC2, 0xD5A7_9147_930A_A725,
        0x06CA_6351_E003_826F, 0x1429_2967_0A0E_6E70, 0x27B7_0A85_46D2_2FFC, 0x2E1B_2138_5C26_C926, 0x4D2C_6DFC_5AC4_2AED,
        0x5338_0D13_9D95_B3DF, 0x650A_7354_8BAF_63DE, 0x766A_0ABB_3C77_B2A8, 0x81C2_C92E_47ED_AEE6, 0x9272_2C85_1482_353B,
        0xA2BF_E8A1_4CF1_0364, 0xA81A_664B_BC42_3001, 0xC24B_8B70_D0F8_9791, 0xC76C_51A3_0654_BE30, 0xD192_E819_D6EF_5218,
        0xD699_0624_5565_A910, 0xF40E_3585_5771_202A, 0x106A_A070_32BB_D1B8, 0x19A4_C116_B8D2_D0C8, 0x1E37_6C08_5141_AB53,
        0x2748_774C_DF8E_EB99, 0x34B0_BCB5_E19B_48A8, 0x391C_0CB3_C5C9_5A63, 0x4ED8_AA4A_E341_8ACB, 0x5B9C_CA4F_7763_E373,
        0x682E_6FF3_D6B2_B8A3, 0x748F_82EE_5DEF_B2FC, 0x78A5_636F_4317_2F60, 0x84C8_7814_A1F0_AB72, 0x8CC7_0208_1A64_39EC,
        0x90BE_FFFA_2363_1E28, 0xA450_6CEB_DE82_BDE9, 0xBEF9_A3F7_B2C6_7915, 0xC671_78F2_E372_532B, 0xCA27_3ECE_EA26_619C,
        0xD186_B8C7_21C0_C207, 0xEADA_7DD6_CDE0_EB1E, 0xF57D_4F7F_EE6E_D178, 0x06F0_67AA_7217_6FBA, 0x0A63_7DC5_A2C8_98A6,
        0x113F_9804_BEF9_0DAE, 0x1B71_0B35_131C_471B, 0x28DB_77F5_2304_7D84, 0x32CA_AB7B_40C7_2493, 0x3C9E_BE0A_15C9_BEBC,
        0x431D_67C4_9C10_0D4C, 0x4CC5_D4BE_CB3E_42B6, 0x597F_299C_FC65_7E2A, 0x5FCB_6FAB_3AD6_FAEC, 0x6C44_198C_4A47_5817,
    ]

    /// Compresses whole 128-byte blocks into `state`.
    @usableFromInline
    package static func compress(_ state: inout InlineArray<8, UInt64>, blocks: RawSpan) {
        #if HardwareCrypto && arch(arm64) && !Portable
        if hasInstructions {
            compressWithInstructions(&state, blocks: blocks)
            return
        }
        #endif
        compressPortably(&state, blocks: blocks)
    }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// Whether the C module was compiled with ARM's SHA-512 instructions (`__ARM_FEATURE_SHA512`: every Apple silicon
    /// Mac): a constant, so the test folds away.
    @inline(__always)
    static var hasInstructions: Bool { BYTES_HAS_SHA512_INSTRUCTIONS != 0 }

    /// Two rounds per `sha512h`/`sha512h2` pair, on the state as four pairs of words (AB, CD, EF, GH);
    /// `sha512su0`/`sha512su1` extend the schedule two words at a time, kept in eight vectors. The round constants are
    /// read from their table as the rounds use them, at an index LLVM knows nothing about: as literals, or at indices it
    /// knows, all 40 vectors were loaded and spilled to the stack before the first block (120 instructions and about 40
    /// cycles a call, a tenth of a short message's hash).
    @inline(never)
    static func compressWithInstructions(_ state: inout InlineArray<8, UInt64>, blocks: RawSpan) {
        // The state and the schedule in structs whose methods mutate them, not in variables that nested functions
        // capture: captured, the vectors lived in memory behind 12 `swift_beginAccess` calls a block.
        var s = SHA512Pairs(ab: SIMD2(state[0], state[1]), cd: SIMD2(state[2], state[3]),
                            ef: SIMD2(state[4], state[5]), gh: SIMD2(state[6], state[7]))
        let chunks = SHA.wholeBlocks(blocks, of: InlineArray<128, UInt8>.self)
        var first = 0
        for index in chunks.indices {
            let saved = s
            // Always 0, but another value in each block to LLVM, which leaves the loads that use it in the loop.
            first = bytes_opaque_index(first)
            // The block's sixteen big-endian words, as eight pairs.
            let vectors = bitCast(chunks[index], to: InlineArray<8, SIMD16<UInt8>>.self)
            @inline(__always) func pair(_ index: Int) -> SIMD2<UInt64> {
                bytes_rev64_words(vectors[index])
            }
            var m = SHA512Window(w0: pair(0), w1: pair(1), w2: pair(2), w3: pair(3),
                                 w4: pair(4), w5: pair(5), w6: pair(6), w7: pair(7))
            s.rounds(m.w0, first, 0); m.advance()
            s.rounds(m.w0, first, 1); m.advance()
            s.rounds(m.w0, first, 2); m.advance()
            s.rounds(m.w0, first, 3); m.advance()
            s.rounds(m.w0, first, 4); m.advance()
            s.rounds(m.w0, first, 5); m.advance()
            s.rounds(m.w0, first, 6); m.advance()
            s.rounds(m.w0, first, 7); m.advance()
            s.rounds(m.w0, first, 8); m.advance()
            s.rounds(m.w0, first, 9); m.advance()
            s.rounds(m.w0, first, 10); m.advance()
            s.rounds(m.w0, first, 11); m.advance()
            s.rounds(m.w0, first, 12); m.advance()
            s.rounds(m.w0, first, 13); m.advance()
            s.rounds(m.w0, first, 14); m.advance()
            s.rounds(m.w0, first, 15); m.advance()
            s.rounds(m.w0, first, 16); m.advance()
            s.rounds(m.w0, first, 17); m.advance()
            s.rounds(m.w0, first, 18); m.advance()
            s.rounds(m.w0, first, 19); m.advance()
            s.rounds(m.w0, first, 20); m.advance()
            s.rounds(m.w0, first, 21); m.advance()
            s.rounds(m.w0, first, 22); m.advance()
            s.rounds(m.w0, first, 23); m.advance()
            s.rounds(m.w0, first, 24); m.advance()
            s.rounds(m.w0, first, 25); m.advance()
            s.rounds(m.w0, first, 26); m.advance()
            s.rounds(m.w0, first, 27); m.advance()
            s.rounds(m.w0, first, 28); m.advance()
            s.rounds(m.w0, first, 29); m.advance()
            s.rounds(m.w0, first, 30); m.advance()
            s.rounds(m.w0, first, 31); m.advance()
            s.rounds(m.w0, first, 32); m.shift()
            s.rounds(m.w0, first, 33); m.shift()
            s.rounds(m.w0, first, 34); m.shift()
            s.rounds(m.w0, first, 35); m.shift()
            s.rounds(m.w0, first, 36); m.shift()
            s.rounds(m.w0, first, 37); m.shift()
            s.rounds(m.w0, first, 38); m.shift()
            s.rounds(m.w0, first, 39)
            s.ab &+= saved.ab; s.cd &+= saved.cd; s.ef &+= saved.ef; s.gh &+= saved.gh
        }
        (state[0], state[1], state[2], state[3]) = (s.ab[0], s.ab[1], s.cd[0], s.cd[1])
        (state[4], state[5], state[6], state[7]) = (s.ef[0], s.ef[1], s.gh[0], s.gh[1])
    }
    #endif

    /// The portable block function: 80 rounds in five groups of sixteen, the first on the block's words and each
    /// later one after the schedule's next sixteen, all in locals. (A rolled loop over the rounds with the schedule
    /// in an array and a `round >= 16` test in each was 4,600 instructions a block.)
    @inline(never)
    package static func compressPortably(_ state: inout InlineArray<8, UInt64>, blocks: RawSpan) {
        // State and schedule in structs with mutating methods, not variables captured by nested functions (which
        // can leave them in memory behind dynamic exclusivity checks).
        var s = SHA512Words(a: state[0], b: state[1], c: state[2], d: state[3],
                            e: state[4], f: state[5], g: state[6], h: state[7])
        let chunks = SHA.wholeBlocks(blocks, of: InlineArray<128, UInt8>.self)
        for index in chunks.indices {
            let saved = s
            let words = bitCast(chunks[index], to: InlineArray<16, UInt64>.self)
            @inline(__always) func word(_ index: Int) -> UInt64 {
                UInt64(bigEndian: words[index])
            }
            var m = SHA512Schedule(
                w0: word(0), w1: word(1), w2: word(2), w3: word(3), w4: word(4), w5: word(5), w6: word(6), w7: word(7),
                w8: word(8), w9: word(9), w10: word(10), w11: word(11), w12: word(12), w13: word(13), w14: word(14),
                w15: word(15)
            )
            s.sixteenRounds(m, from: 0)
            var base = 16
            while base < 80 {
                m.advance()
                s.sixteenRounds(m, from: base)
                base &+= 16
            }
            s.a &+= saved.a; s.b &+= saved.b; s.c &+= saved.c; s.d &+= saved.d
            s.e &+= saved.e; s.f &+= saved.f; s.g &+= saved.g; s.h &+= saved.h
        }
        (state[0], state[1], state[2], state[3]) = (s.a, s.b, s.c, s.d)
        (state[4], state[5], state[6], state[7]) = (s.e, s.f, s.g, s.h)
    }
}

/// SHA-512's working variables, for the portable block function.
struct SHA512Words {
    var a, b, c, d, e, f, g, h: UInt64

    /// One round with the constant `k` and the schedule word `w`.
    @inline(__always)
    mutating func round(_ k: UInt64, _ w: UInt64) {
        let sum1 = e.rotatedRight(by: 14) ^ e.rotatedRight(by: 18) ^ e.rotatedRight(by: 41)
        let choice = g ^ (e & (f ^ g))
        let temp1 = h &+ sum1 &+ choice &+ k &+ w
        let sum0 = a.rotatedRight(by: 28) ^ a.rotatedRight(by: 34) ^ a.rotatedRight(by: 39)
        let majority = (a & b) | (c & (a | b))
        (h, g, f, e, d, c, b, a) = (g, f, e, d &+ temp1, c, b, a, temp1 &+ sum0 &+ majority)
    }

    /// Rounds `base` to `base + 15`, with the schedule's sixteen words for them.
    @inline(__always)
    mutating func sixteenRounds(_ m: SHA512Schedule, from base: Int) {
        let k = SHA512Core.roundConstants
        round(k[base], m.w0); round(k[base &+ 1], m.w1); round(k[base &+ 2], m.w2); round(k[base &+ 3], m.w3)
        round(k[base &+ 4], m.w4); round(k[base &+ 5], m.w5); round(k[base &+ 6], m.w6); round(k[base &+ 7], m.w7)
        round(k[base &+ 8], m.w8); round(k[base &+ 9], m.w9); round(k[base &+ 10], m.w10); round(k[base &+ 11], m.w11)
        round(k[base &+ 12], m.w12); round(k[base &+ 13], m.w13); round(k[base &+ 14], m.w14); round(k[base &+ 15], m.w15)
    }
}

/// Sixteen words of SHA-512's message schedule, for the portable block function.
struct SHA512Schedule {
    var w0, w1, w2, w3, w4, w5, w6, w7, w8, w9, w10, w11, w12, w13, w14, w15: UInt64

    /// W[j + 16] = W[j] + σ0(W[j + 1]) + W[j + 9] + σ1(W[j + 14]).
    @inline(__always)
    static func next(_ w: UInt64, _ w1: UInt64, _ w9: UInt64, _ w14: UInt64) -> UInt64 {
        let s0 = w1.rotatedRight(by: 1) ^ w1.rotatedRight(by: 8) ^ (w1 &>> 7)
        let s1 = w14.rotatedRight(by: 19) ^ w14.rotatedRight(by: 61) ^ (w14 &>> 6)
        return w &+ s0 &+ w9 &+ s1
    }

    /// The next sixteen words, in place: positions modulo 16, in order, so the later terms already hold the new
    /// words where the formula needs them.
    @inline(__always)
    mutating func advance() {
        w0 = Self.next(w0, w1, w9, w14); w1 = Self.next(w1, w2, w10, w15)
        w2 = Self.next(w2, w3, w11, w0); w3 = Self.next(w3, w4, w12, w1)
        w4 = Self.next(w4, w5, w13, w2); w5 = Self.next(w5, w6, w14, w3)
        w6 = Self.next(w6, w7, w15, w4); w7 = Self.next(w7, w8, w0, w5)
        w8 = Self.next(w8, w9, w1, w6); w9 = Self.next(w9, w10, w2, w7)
        w10 = Self.next(w10, w11, w3, w8); w11 = Self.next(w11, w12, w4, w9)
        w12 = Self.next(w12, w13, w5, w10); w13 = Self.next(w13, w14, w6, w11)
        w14 = Self.next(w14, w15, w7, w12); w15 = Self.next(w15, w0, w8, w13)
    }
}

#if HardwareCrypto && arch(arm64) && !Portable
/// SHA-512's working variables as four pairs, for the instructions.
struct SHA512Pairs {
    var ab, cd, ef, gh: SIMD2<UInt64>

    /// Rounds i and i + 1 (i = 2·`pair`) with the schedule words `w` and round constants `first` + i and `first` + i + 1,
    /// `first` being 0 (see `compressWithInstructions`). `sha512h` takes GH plus K + W
    /// with round i's in the high lane, and the pairs (F, G) and (D, E): each one `ext` of neighbouring vectors.
    /// Afterwards the state moves along: (AB, CD, EF, GH) becomes (new AB, AB, CD + T1, EF).
    @inline(__always)
    mutating func rounds(_ w: SIMD2<UInt64>, _ first: Int, _ pair: Int) {
        // Unsafe: `first` is 0 and `pair` a constant, 0…39, so the indices are below 80.
        let k0 = unsafe SHA512Core.roundConstants[unchecked: first &+ 2 &* pair]
        let k1 = unsafe SHA512Core.roundConstants[unchecked: first &+ 2 &* pair &+ 1]
        let kw = w &+ SIMD2(k0, k1)
        let t1 = bytes_sha512h(gh &+ SIMD2(kw[1], kw[0]), SIMD2(ef[1], gh[0]), SIMD2(cd[1], ef[0]))
        (ab, cd, ef, gh) = (bytes_sha512h2(t1, cd, ab), ab, cd &+ t1, ef)
    }
}

/// Sixteen words of SHA-512's message schedule as eight pairs, W[j] and W[j + 1] first, for the instructions.
struct SHA512Window {
    var w0, w1, w2, w3, w4, w5, w6, w7: SIMD2<UInt64>

    /// W[j + 16] and W[j + 17] from the pairs at j, j + 2, j + 8 (its high word and the next pair's low: W[j + 9],
    /// W[j + 10]), and j + 14; then the window moves on by a pair.
    @inline(__always)
    mutating func advance() {
        let next = bytes_sha512su1(bytes_sha512su0(w0, w1), w7, SIMD2(w4[1], w5[0]))
        (w0, w1, w2, w3, w4, w5, w6, w7) = (w1, w2, w3, w4, w5, w6, w7, next)
    }

    /// The window moved on with nothing after it: the last eight pairs need no successors.
    @inline(__always)
    mutating func shift() {
        (w0, w1, w2, w3, w4, w5, w6) = (w1, w2, w3, w4, w5, w6, w7)
    }
}
#endif

/// SHA-512 (FIPS 180-4).
public struct SHA512: HashFunction {
    @export(implementation) package var core = SHA512Core(state: [
        0x6A09_E667_F3BC_C908, 0xBB67_AE85_84CA_A73B, 0x3C6E_F372_FE94_F82B, 0xA54F_F53A_5F1D_36F1,
        0x510E_527F_ADE6_82D1, 0x9B05_688C_2B3E_6C1F, 0x1F83_D9AB_FB41_BD6B, 0x5BE0_CD19_137E_2179,
    ])

    /// 128.
    @inlinable public static var blockByteCount: Int { 128 }
    /// 64.
    @inlinable public static var digestByteCount: Int { 64 }

    /// A hash of nothing yet.
    @inlinable public init() {}

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    @inlinable public mutating func update(_ bytes: RawSpan) { core.update(bytes) }

    /// Finishes the message and writes its 64-byte digest to the start of `digest`.
    ///
    /// - Parameter digest: Room for at least 64 bytes.
    @inlinable public mutating func finalize(into digest: inout MutableRawSpan) { core.finalize(words: 8, into: &digest) }

    /// Finishes the message and returns its digest.
    ///
    /// - Returns: The 64-byte digest.
    @inlinable
    public mutating func finalize() -> InlineArray<64, UInt8> {
        var digest = InlineArray<64, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        finalize(into: &bytes)
        return digest
    }

    /// The digest of `bytes`.
    ///
    /// - Parameter bytes: The whole message.
    /// - Returns: The 64-byte digest.
    @inlinable
    public static func hash(_ bytes: RawSpan) -> InlineArray<64, UInt8> {
        var hash = SHA512()
        hash.update(bytes)
        return hash.finalize()
    }
}

/// SHA-384 (FIPS 180-4): SHA-512 with other initial values, truncated to 48 bytes. TLS 1.3's hash for
/// `TLS_AES_256_GCM_SHA384`.
public struct SHA384: HashFunction {
    @export(implementation) var core = SHA512Core(state: [
        0xCBBB_9D5D_C105_9ED8, 0x629A_292A_367C_D507, 0x9159_015A_3070_DD17, 0x152F_ECD8_F70E_5939,
        0x6733_2667_FFC0_0B31, 0x8EB4_4A87_6858_1511, 0xDB0C_2E0D_64F9_8FA7, 0x47B5_481D_BEFA_4FA4,
    ])

    /// 128.
    @inlinable public static var blockByteCount: Int { 128 }
    /// 48.
    @inlinable public static var digestByteCount: Int { 48 }

    /// A hash of nothing yet.
    @inlinable public init() {}

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    @inlinable public mutating func update(_ bytes: RawSpan) { core.update(bytes) }

    /// Finishes the message and writes its 48-byte digest to the start of `digest`.
    ///
    /// - Parameter digest: Room for at least 48 bytes.
    @inlinable public mutating func finalize(into digest: inout MutableRawSpan) { core.finalize(words: 6, into: &digest) }

    /// Finishes the message and returns its digest.
    ///
    /// - Returns: The 48-byte digest.
    @inlinable
    public mutating func finalize() -> InlineArray<48, UInt8> {
        var digest = InlineArray<48, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        finalize(into: &bytes)
        return digest
    }

    /// The digest of `bytes`.
    ///
    /// - Parameter bytes: The whole message.
    /// - Returns: The 48-byte digest.
    @inlinable
    public static func hash(_ bytes: RawSpan) -> InlineArray<48, UInt8> {
        var hash = SHA384()
        hash.update(bytes)
        return hash.finalize()
    }
}

/// SHA-512/256 (FIPS 180-4): SHA-512 with other initial values, truncated to 32 bytes: SHA-256's size at SHA-512's speed. HTTP's Digest
/// authentication has it (RFC 7616).
public struct SHA512_256: HashFunction {
    @export(implementation) var core = SHA512Core(state: [
        0x2231_2194_FC2B_F72C, 0x9F55_5FA3_C84C_64C2, 0x2393_B86B_6F53_B151, 0x9638_7719_5940_EABD,
        0x9628_3EE2_A88E_FFE3, 0xBE5E_1E25_5386_3992, 0x2B01_99FC_2C85_B8AA, 0x0EB7_2DDC_81C5_2CA2,
    ])

    /// 128.
    @inlinable public static var blockByteCount: Int { 128 }
    /// 32.
    @inlinable public static var digestByteCount: Int { 32 }

    /// A hash of nothing yet.
    @inlinable public init() {}

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    @inlinable public mutating func update(_ bytes: RawSpan) { core.update(bytes) }

    /// Finishes the message and writes its 32-byte digest to the start of `digest`.
    ///
    /// - Parameter digest: Room for at least 32 bytes.
    @inlinable public mutating func finalize(into digest: inout MutableRawSpan) { core.finalize(words: 4, into: &digest) }

    /// Finishes the message and returns its digest.
    ///
    /// - Returns: The 32-byte digest.
    @inlinable
    public mutating func finalize() -> InlineArray<32, UInt8> {
        var digest = InlineArray<32, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        finalize(into: &bytes)
        return digest
    }

    /// The digest of `bytes`.
    ///
    /// - Parameter bytes: The whole message.
    /// - Returns: The 32-byte digest.
    @inlinable
    public static func hash(_ bytes: RawSpan) -> InlineArray<32, UInt8> {
        var hash = SHA512_256()
        hash.update(bytes)
        return hash.finalize()
    }
}
