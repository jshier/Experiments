internal import Bytes

// BLAKE2s (RFC 7693) and BLAKE2sp, the eight-leaf tree of BLAKE2s that RAR5 archives use for files' hashes, each
// optionally keyed, with a digest of 1 to 32 bytes, a salt, and a personalization (the BLAKE2 specification's parameter
// block, https://www.blake2.net/blake2.pdf, section 2.8).
//
// BLAKE2sp gives leaf i the 64-byte blocks i, i + 8, i + 16, … of the message, then hashes the eight leaves' digests
// with a root node. The leaves are independent, so whole 512-byte stripes are compressed four leaves at a time, one
// leaf per lane of a vector (two passes of four lanes). BLAKE2 compresses a block only once it knows whether it's the
// last (the last carries a flag), and which leaf's block is last depends on how far into the final stripe the message
// ends: so the stripes are compressed only while at least 513 bytes follow them, and the last one or two (up to 1,024
// bytes) are finished per leaf by the scalar function. A keyed BLAKE2sp's leaves each start with the key block, which
// is held back the same way: compressed with the first stripe, or by `finalize` if no stripe was.
//
// Not `@inlinable`, unlike SHA-256, measured (2026-12-10, M3 Ultra, BytesBenchmarks as the client): with the public
// members `@inlinable`, the buffering inlined, and the compression functions out of line as SHA-256 has them, the 1 MB
// rows ran the same instructions (±0.003%), a 64-byte BLAKE2s 12 fewer of 2,847 and a 64-byte BLAKE2sp 111 more of
// 20,529, and the client's `__text` grew 2.3 KB. A compression is ~1,300 instructions (ten rounds, scalar) or ~6,000
// (four leaves twice): a call around it costs nothing measurable.

/// The BLAKE2s state shared by BLAKE2s and BLAKE2sp's nodes: the chain value, the counter, and a block kept back until
/// it's known not to be the last.
struct BLAKE2sNode: Sendable {
    /// The initialization vector: SHA-256's.
    static let iv: InlineArray<8, UInt32> = [
        0x6A09_E667, 0xBB67_AE85, 0x3C6E_F372, 0xA54F_F53A, 0x510E_527F, 0x9B05_688C, 0x1F83_D9AB, 0x5BE0_CD19,
    ]

    var chain: InlineArray<8, UInt32>
    /// Bytes compressed so far.
    var counter: UInt64 = 0
    var block = InlineArray<64, UInt8>(repeating: 0)
    /// Bytes in `block`, 0 through 64: a full block stays here until more of the message arrives.
    var count = 0
    /// Whether this is the last node of its level (BLAKE2sp's leaf 7 and root): its last block sets the second flag.
    let isLastNode: Bool

    /// A node with the parameter block's eight words (RFC 7693 §2.5) folded into the IV.
    init(parameters: InlineArray<8, UInt32>, isLastNode: Bool = false) {
        var chain = Self.iv
        for index in 0..<8 {
            chain[index] ^= parameters[index]
        }
        self.chain = chain
        self.isLastNode = isLastNode
    }

    /// A node continuing from `chain` after `counter` bytes, with nothing kept back.
    init(chain: InlineArray<8, UInt32>, counter: UInt64, isLastNode: Bool) {
        self.chain = chain
        self.counter = counter
        self.isLastNode = isLastNode
    }

    /// A parameter block (the specification's section 2.8, little-endian words): word 0 the digest length, key length,
    /// fanout, and depth; word 1 the leaf length (0 here); words 2 and 3 the node offset, node depth, and inner length;
    /// words 4–5 the salt and 6–7 the personalization.
    static func parameters(
        digestByteCount: Int, keyByteCount: Int, fanout: UInt32 = 1, depth: UInt32 = 1, nodeOffset: UInt32 = 0,
        nodeDepth: UInt32 = 0, innerByteCount: UInt32 = 0, saltAndPersonalization: InlineArray<4, UInt32>
    ) -> InlineArray<8, UInt32> {
        [
            UInt32(truncatingIfNeeded: digestByteCount) | UInt32(truncatingIfNeeded: keyByteCount) &<< 8 | fanout &<< 16 | depth &<< 24,
            0, nodeOffset, nodeDepth &<< 16 | innerByteCount &<< 24,
            saltAndPersonalization[0], saltAndPersonalization[1], saltAndPersonalization[2], saltAndPersonalization[3],
        ]
    }

    /// The salt's and personalization's words, each zero-padded to 8 bytes.
    static func saltAndPersonalization(_ salt: RawSpan, _ personalization: RawSpan) -> InlineArray<4, UInt32> {
        precondition(salt.byteCount <= 8, "BLAKE2s salts are at most 8 bytes")
        precondition(personalization.byteCount <= 8, "BLAKE2s personalizations are at most 8 bytes")
        var bytes = InlineArray<16, UInt8>(repeating: 0)
        var span = bytes.mutableSpan
        span.copyBytes(from: salt, toByteOffset: 0)
        span.copyBytes(from: personalization, toByteOffset: 8)
        let words = bitCast(bytes, to: InlineArray<4, UInt32>.self)
        return [UInt32(littleEndian: words[0]), UInt32(littleEndian: words[1]), UInt32(littleEndian: words[2]), UInt32(littleEndian: words[3])]
    }

    /// `key` zero-padded to a block: a keyed hash's first block.
    static func keyBlock(_ key: RawSpan) -> InlineArray<64, UInt8> {
        precondition(key.byteCount <= 32, "BLAKE2s keys are at most 32 bytes")
        var block = InlineArray<64, UInt8>(repeating: 0)
        var span = block.mutableSpan
        span.copyBytes(from: key, toByteOffset: 0)
        return block
    }

    mutating func update(_ bytes: RawSpan) {
        var rest = bytes
        guard rest.byteCount > 0 else { return }
        // Top up the kept block; once it's full and more follows, it isn't the last.
        if count < 64 {
            let take = min(64 &- count, rest.byteCount)
            var span = block.mutableSpan
            span.copyBytes(from: rest.extracting(first: take), toByteOffset: count)
            count &+= take
            rest = rest.extracting(droppingFirst: take)
            if rest.byteCount == 0 { return }
        }
        counter &+= 64
        Self.compress(&chain, block: block, counter: counter, last: false, lastNode: false)
        // Whole blocks straight from the message while more follows each, then the last 1–64 bytes kept back.
        let whole = (rest.byteCount &- 1) / 64
        let blocks = rest.extracting(first: whole &* 64).chunks(of: InlineArray<64, UInt8>.self)
        for index in 0..<whole {
            counter &+= 64
            Self.compress(&chain, block: blocks[index], counter: counter, last: false, lastNode: false)
        }
        rest = rest.extracting(droppingFirst: whole &* 64)
        var span = block.mutableSpan
        span.copyBytes(from: rest, toByteOffset: 0)
        count = rest.byteCount
    }

    /// Compresses the kept block (zero-padded) as the last, and returns the chain value.
    mutating func finish() -> InlineArray<8, UInt32> {
        for index in count..<64 {
            block[index] = 0
        }
        Self.compress(&chain, block: block, counter: counter &+ UInt64(count), last: true, lastNode: isLastNode)
        return chain
    }

    /// Compresses one block into `chain`; `counter` counts the bytes up to and including this block's.
    static func compress(_ chain: inout InlineArray<8, UInt32>, block: InlineArray<64, UInt8>, counter: UInt64, last: Bool, lastNode: Bool) {
        var m = bitCast(block, to: InlineArray<16, UInt32>.self)
        #if _endian(big)
        for index in 0..<16 {
            m[index] = m[index].byteSwapped
        }
        #endif
        let iv = Self.iv
        var v: InlineArray<16, UInt32> = [
            chain[0], chain[1], chain[2], chain[3], chain[4], chain[5], chain[6], chain[7],
            iv[0], iv[1], iv[2], iv[3],
            iv[4] ^ UInt32(truncatingIfNeeded: counter), iv[5] ^ UInt32(truncatingIfNeeded: counter &>> 32),
            last ? ~iv[6] : iv[6], lastNode ? ~iv[7] : iv[7],
        ]
        BLAKE2Rounds.all(&v, m)
        for index in 0..<8 {
            chain[index] ^= v[index] ^ v[index &+ 8]
        }
    }

    /// The chain value's 32 bytes, little-endian.
    static func digest(_ chain: InlineArray<8, UInt32>) -> InlineArray<32, UInt8> {
        var littleEndian = InlineArray<8, UInt32>(repeating: 0)
        for index in 0..<8 {
            littleEndian[index] = chain[index].littleEndian
        }
        return bitCast(littleEndian, to: InlineArray<32, UInt8>.self)
    }

    /// Writes the first `count` bytes of `chain`'s digest to the start of `output`.
    static func write(_ chain: InlineArray<8, UInt32>, count: Int, into output: inout MutableRawSpan) {
        precondition(output.byteCount >= count, "The digest needs \(count) bytes")
        let bytes = digest(chain)
        output.copyBytes(from: bytes.span.bytes.extracting(first: count), toByteOffset: 0)
    }
}

// MARK: - BLAKE2s

/// BLAKE2s (RFC 7693): a digest of 1 to 32 bytes (32 by default) of a message of any length, optionally keyed (a MAC
/// with no HMAC around it), salted, and personalized.
///
/// ```swift
/// let digest = BLAKE2s.hash(message)                  // InlineArray<32, UInt8>
///
/// var mac = BLAKE2s(key: key, digestByteCount: 16)    // a key of 1 to 32 bytes
/// mac.update(message)
/// var tag = [UInt8](repeating: 0, count: 16)
/// var span = tag.mutableSpan
/// var bytes = MutableRawSpan(mutating: &span)
/// mac.finalize(into: &bytes)
/// ```
///
/// As a ``HashFunction`` (for ``HMAC`` and ``HKDF``) it's the unkeyed 32-byte form, ``init()``.
package struct BLAKE2s: HashFunction {
    /// 64.
    package static var blockByteCount: Int { 64 }
    /// 32: the digest of `init()`, the form ``HashFunction`` uses.
    package static var digestByteCount: Int { 32 }

    var node: BLAKE2sNode
    /// The length of this hash's digest, 1 through 32: what `finalize(into:)` writes.
    package let digestByteCount: Int

    /// An unkeyed hash with a 32-byte digest, of nothing yet: BLAKE2s-256.
    package init() {
        node = BLAKE2sNode(parameters: [0x0101_0020, 0, 0, 0, 0, 0, 0, 0])
        digestByteCount = 32
    }

    /// A hash of nothing yet, keyed with `key` (if it isn't empty), with a digest of `digestByteCount` bytes, and the
    /// salt and personalization in its parameter block. The defaults make ``init()``'s hash.
    ///
    /// The digest's length is a parameter of the hash, not a truncation: a 16-byte digest isn't the first 16 bytes of
    /// the 32-byte one.
    ///
    /// - Parameters:
    ///   - key: The key, 0 to 32 bytes (empty for no key). A keyed hash is a MAC.
    ///   - digestByteCount: The digest's length, 1 through 32.
    ///   - salt: Up to 8 bytes, zero-padded to 8.
    ///   - personalization: Up to 8 bytes, zero-padded to 8: a string that sets one application's hashes apart.
    /// - Precondition: `key` is at most 32 bytes, `digestByteCount` 1 through 32, `salt` and `personalization` at most
    ///   8 bytes each.
    package init(key: RawSpan = RawSpan(), digestByteCount: Int = 32, salt: RawSpan = RawSpan(), personalization: RawSpan = RawSpan()) {
        precondition(digestByteCount >= 1 && digestByteCount <= 32, "BLAKE2s digests are 1 to 32 bytes")
        let extra = BLAKE2sNode.saltAndPersonalization(salt, personalization)
        node = BLAKE2sNode(parameters: BLAKE2sNode.parameters(digestByteCount: digestByteCount, keyByteCount: key.byteCount,
                                                              saltAndPersonalization: extra))
        self.digestByteCount = digestByteCount
        if key.byteCount > 0 {
            var block = BLAKE2sNode.keyBlock(key)
            node.update(block.span.bytes)
            secureZero(&block)
        }
    }

    /// Clears the hash, its key's block or the states made with it among it, with a store the optimizer keeps: for a keyed hash that's done, or that's given
    /// up. It can't be used afterwards; copies of it aren't reached.
    package mutating func wipe() { secureZero(&self) }

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    package mutating func update(_ bytes: RawSpan) {
        node.update(bytes)
    }

    /// Finishes the message and writes its digest, `digestByteCount` bytes, to the start of `digest`.
    /// The hash is spent afterwards.
    ///
    /// - Parameter digest: Room for at least `digestByteCount` bytes.
    package mutating func finalize(into digest: inout MutableRawSpan) {
        BLAKE2sNode.write(node.finish(), count: digestByteCount, into: &digest)
    }

    /// Finishes the message and returns its 32-byte digest. The hash is spent afterwards.
    ///
    /// - Returns: The 32-byte digest.
    /// - Precondition: The hash's `digestByteCount` is 32 (use `finalize(into:)` for others).
    package mutating func finalize() -> InlineArray<32, UInt8> {
        precondition(digestByteCount == 32, "finalize() returns 32-byte digests: use finalize(into:)")
        return BLAKE2sNode.digest(node.finish())
    }

    /// The unkeyed 32-byte digest of `bytes`.
    ///
    /// - Parameter bytes: The whole message.
    /// - Returns: The 32-byte digest.
    package static func hash(_ bytes: RawSpan) -> InlineArray<32, UInt8> {
        var hash = BLAKE2s()
        hash.update(bytes)
        return hash.finalize()
    }
}

// MARK: - BLAKE2sp

/// BLAKE2sp: eight BLAKE2s leaves over interleaved 64-byte blocks and a root over their digests, as the BLAKE2
/// reference implementation (`blake2sp.c`) defines it: a digest of 1 to 32 bytes (32 by default), optionally keyed.
/// RAR5's file hash.
///
/// Whole stripes of eight blocks are compressed four leaves at a time with vector instructions.
///
/// As a ``HashFunction`` it's the unkeyed 32-byte form, ``init()``.
public struct BLAKE2sp: HashFunction {
    /// 64.
    public static var blockByteCount: Int { 64 }
    /// 32: the digest of ``init()``, the form ``HashFunction`` uses.
    public static var digestByteCount: Int { 32 }

    static var stripe: Int { 512 }

    /// The length of this hash's digest, 1 through 32: what ``finalize(into:)`` writes.
    public let digestByteCount: Int
    /// The leaves' chain values, leaves 0–3 and 4–7, one leaf per lane.
    var low: InlineArray<8, SIMD4<UInt32>>
    var high: InlineArray<8, SIMD4<UInt32>>
    /// Bytes each leaf has compressed (the same for all: whole stripes, and the key block, only).
    var leafCounter: UInt64 = 0
    /// Message bytes not yet compressed: at most two stripes, the last one or two of the message so far.
    var pending = InlineArray<1024, UInt8>(repeating: 0)
    var pendingCount = 0
    /// The root's parameter block.
    let rootParameters: InlineArray<8, UInt32>
    /// A keyed hash's key, zero-padded: every leaf's first block, until it's compressed (`keyPending` false, the block
    /// cleared).
    var keyBlock = InlineArray<64, UInt8>(repeating: 0)
    var keyPending = false

    /// An unkeyed hash with a 32-byte digest, of nothing yet.
    public init() {
        self.init(digestByteCount: 32, keyByteCount: 0, saltAndPersonalization: [0, 0, 0, 0])
    }

    /// A hash of nothing yet, keyed with `key` (if it isn't empty), with a digest of `digestByteCount` bytes, and the
    /// salt and personalization in every node's parameter block. The defaults make ``init()``'s hash.
    ///
    /// Each leaf starts with the key block, as RFC 7693's keyed BLAKE2s does, and every node's parameter block carries
    /// the key's and digest's lengths, as the reference's keyed BLAKE2sp does. The reference has no salt or
    /// personalization for BLAKE2sp (they're zero there): only hashes without them match it.
    ///
    /// - Parameters:
    ///   - key: The key, 0 to 32 bytes (empty for no key). A keyed hash is a MAC.
    ///   - digestByteCount: The digest's length, 1 through 32.
    ///   - salt: Up to 8 bytes, zero-padded to 8.
    ///   - personalization: Up to 8 bytes, zero-padded to 8.
    /// - Precondition: `key` is at most 32 bytes, `digestByteCount` 1 through 32, `salt` and `personalization` at most
    ///   8 bytes each.
    public init(key: RawSpan = RawSpan(), digestByteCount: Int = 32, salt: RawSpan = RawSpan(), personalization: RawSpan = RawSpan()) {
        precondition(digestByteCount >= 1 && digestByteCount <= 32, "BLAKE2sp digests are 1 to 32 bytes")
        self.init(digestByteCount: digestByteCount, keyByteCount: key.byteCount,
                  saltAndPersonalization: BLAKE2sNode.saltAndPersonalization(salt, personalization))
        if key.byteCount > 0 {
            keyBlock = BLAKE2sNode.keyBlock(key)
            keyPending = true
        }
    }

    /// The leaves' and root's parameter blocks folded into their chains: fanout 8, depth 2, inner length 32; leaf i at
    /// node offset i and depth 0, the root at depth 1.
    init(digestByteCount: Int, keyByteCount: Int, saltAndPersonalization extra: InlineArray<4, UInt32>) {
        self.digestByteCount = digestByteCount
        let leaf = BLAKE2sNode.parameters(digestByteCount: digestByteCount, keyByteCount: keyByteCount, fanout: 8, depth: 2,
                                          innerByteCount: 32, saltAndPersonalization: extra)
        rootParameters = BLAKE2sNode.parameters(digestByteCount: digestByteCount, keyByteCount: keyByteCount, fanout: 8,
                                                depth: 2, nodeDepth: 1, innerByteCount: 32, saltAndPersonalization: extra)
        var lows = InlineArray<8, SIMD4<UInt32>>(repeating: .zero), highs = lows
        let iv = BLAKE2sNode.iv
        for word in 0..<8 {
            lows[word] = SIMD4(repeating: iv[word] ^ leaf[word])
            highs[word] = lows[word]
        }
        // Word 2, the node offset: the leaf's index.
        lows[2] ^= SIMD4(0, 1, 2, 3)
        highs[2] ^= SIMD4(4, 5, 6, 7)
        low = lows
        high = highs
    }

    /// Clears the hash, its key and the states made with it among it, with a store the optimizer keeps: for a keyed hash that's done, or that's given up (a
    /// short message's key is there until the end). It can't be used afterwards; copies of it aren't reached.
    public mutating func wipe() { secureZero(&self) }

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    public mutating func update(_ bytes: RawSpan) {
        var rest = bytes
        while rest.byteCount > 0 {
            if pendingCount == 1024 {
                if rest.byteCount >= 513 {
                    // Both pending stripes are followed by at least 513 bytes: neither holds a leaf's last block, so
                    // both go, and the rest goes straight from the message below.
                    compressPending(stripes: 2)
                    pendingCount = 0
                } else {
                    // Only the first is safe to compress.
                    compressPending(stripes: 1)
                    var span = pending.mutableSpan
                    span.copyBytes(within: 512..<1024, toByteOffset: 0)
                    pendingCount = 512
                }
            }
            // With nothing pending, whole stripes straight from the message while two more stripes' worth follow, so
            // 513 to 1,024 bytes are still pending afterwards.
            if pendingCount == 0, rest.byteCount > 1024 {
                let whole = (rest.byteCount &- 513) / 512 * 512
                if keyPending { compressKey() }
                Self.compressStripes(&low, &high, rest.extracting(first: whole), counter: leafCounter)
                leafCounter &+= UInt64(whole / 8)
                rest = rest.extracting(droppingFirst: whole)
                continue
            }
            let take = min(1024 &- pendingCount, rest.byteCount)
            var span = pending.mutableSpan
            span.copyBytes(from: rest.extracting(first: take), toByteOffset: pendingCount)
            pendingCount &+= take
            rest = rest.extracting(droppingFirst: take)
        }
    }

    /// Compresses the first one or two pending stripes (more of the message follows them).
    private mutating func compressPending(stripes: Int) {
        if keyPending { compressKey() }
        Self.compressStripes(&low, &high, pending.span.bytes.extracting(first: stripes &* 512), counter: leafCounter)
        leafCounter &+= UInt64(stripes &* 64)
    }

    /// Compresses the key block into every leaf, before the first stripe (so it isn't any leaf's last block), and
    /// clears it.
    @inline(never)
    private mutating func compressKey() {
        Self.compressFour(&low, keyBlock, keyBlock, keyBlock, keyBlock, counter: 64)
        Self.compressFour(&high, keyBlock, keyBlock, keyBlock, keyBlock, counter: 64)
        leafCounter = 64
        keyPending = false
        secureZero(&keyBlock)
    }

    /// Finishes the message and writes its digest, ``digestByteCount-swift.property`` bytes, to the start of `digest`.
    /// The hash is spent afterwards.
    ///
    /// - Parameter digest: Room for at least ``digestByteCount-swift.property`` bytes.
    public mutating func finalize(into digest: inout MutableRawSpan) {
        BLAKE2sNode.write(finish(), count: digestByteCount, into: &digest)
    }

    /// Finishes the message and returns its 32-byte digest. The hash is spent afterwards.
    ///
    /// - Returns: The 32-byte digest.
    /// - Precondition: The hash's ``digestByteCount-swift.property`` is 32 (use ``finalize(into:)`` for others).
    public mutating func finalize() -> InlineArray<32, UInt8> {
        precondition(digestByteCount == 32, "finalize() returns 32-byte digests: use finalize(into:)")
        return BLAKE2sNode.digest(finish())
    }

    /// The root's chain value after the leaves' digests.
    private mutating func finish() -> InlineArray<8, UInt32> {
        var root = BLAKE2sNode(parameters: rootParameters, isLastNode: true)
        let tail = pending.span.bytes.extracting(first: pendingCount)
        let keyed = keyPending
        for leaf in 0..<8 {
            var chain = InlineArray<8, UInt32>(repeating: 0)
            for word in 0..<8 {
                chain[word] = leaf < 4 ? low[word][leaf] : high[word][leaf &- 4]
            }
            var node = BLAKE2sNode(chain: chain, counter: leafCounter, isLastNode: leaf == 7)
            if keyed {
                node.update(keyBlock.span.bytes)
            }
            // The leaf's blocks among the pending bytes: at offsets leaf × 64 and 512 + leaf × 64.
            for start in [leaf &* 64, 512 &+ leaf &* 64] where start < pendingCount {
                node.update(tail.extracting(start..<min(start &+ 64, pendingCount)))
            }
            let leafDigest = BLAKE2sNode.digest(node.finish())
            if keyed {
                // The leaf's kept block may be the key.
                secureZero(&node.block)
            }
            root.update(leafDigest.span.bytes)
        }
        if keyed {
            keyPending = false
            secureZero(&keyBlock)
        }
        return root.finish()
    }

    /// The unkeyed 32-byte digest of `bytes`.
    ///
    /// - Parameter bytes: The whole message.
    /// - Returns: The 32-byte digest.
    public static func hash(_ bytes: RawSpan) -> InlineArray<32, UInt8> {
        var hash = BLAKE2sp()
        hash.update(bytes)
        return hash.finalize()
    }

    // MARK: Four leaves a vector

    /// Compresses whole stripes into both halves' leaves, none of them last. `counter` is the bytes each leaf compressed
    /// before these stripes.
    static func compressStripes(_ low: inout InlineArray<8, SIMD4<UInt32>>, _ high: inout InlineArray<8, SIMD4<UInt32>>,
                                _ stripes: RawSpan, counter: UInt64) {
        let blocks = stripes.chunks(of: InlineArray<64, UInt8>.self)
        var counter = counter
        var index = 0
        while index &+ 8 <= blocks.count {
            counter &+= 64
            compressFour(&low, blocks[index], blocks[index &+ 1], blocks[index &+ 2], blocks[index &+ 3], counter: counter)
            compressFour(&high, blocks[index &+ 4], blocks[index &+ 5], blocks[index &+ 6], blocks[index &+ 7], counter: counter)
            index &+= 8
        }
    }

    /// The four 4-word quarters of a 64-byte block, little-endian words.
    @inline(__always)
    static func quarters(_ block: InlineArray<64, UInt8>) -> InlineArray<4, SIMD4<UInt32>> {
        let words = bitCast(block, to: InlineArray<4, SIMD4<UInt32>>.self)
        #if _endian(big)
        return InlineArray { index in words[index].byteSwapped }
        #else
        return words
        #endif
    }

    /// Transposes four lanes' quarters into four vectors of one word each: vector j holds word j of each lane.
    @inline(__always)
    static func transpose(_ a: SIMD4<UInt32>, _ b: SIMD4<UInt32>, _ c: SIMD4<UInt32>, _ d: SIMD4<UInt32>)
        -> (SIMD4<UInt32>, SIMD4<UInt32>, SIMD4<UInt32>, SIMD4<UInt32>) {
        (SIMD4(a[0], b[0], c[0], d[0]), SIMD4(a[1], b[1], c[1], d[1]), SIMD4(a[2], b[2], c[2], d[2]), SIMD4(a[3], b[3], c[3], d[3]))
    }

    /// Compresses one block into each of four leaves, leaf k's block in lane k.
    @inline(__always)
    static func compressFour(_ chain: inout InlineArray<8, SIMD4<UInt32>>, _ b0: InlineArray<64, UInt8>, _ b1: InlineArray<64, UInt8>,
                             _ b2: InlineArray<64, UInt8>, _ b3: InlineArray<64, UInt8>, counter: UInt64) {
        let q0 = quarters(b0), q1 = quarters(b1), q2 = quarters(b2), q3 = quarters(b3)
        let (m0, m1, m2, m3) = transpose(q0[0], q1[0], q2[0], q3[0])
        let (m4, m5, m6, m7) = transpose(q0[1], q1[1], q2[1], q3[1])
        let (m8, m9, m10, m11) = transpose(q0[2], q1[2], q2[2], q3[2])
        let (m12, m13, m14, m15) = transpose(q0[3], q1[3], q2[3], q3[3])
        let m: InlineArray<16, SIMD4<UInt32>> = [m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15]
        let iv = BLAKE2sNode.iv
        var v: InlineArray<16, SIMD4<UInt32>> = [
            chain[0], chain[1], chain[2], chain[3], chain[4], chain[5], chain[6], chain[7],
            SIMD4(repeating: iv[0]), SIMD4(repeating: iv[1]), SIMD4(repeating: iv[2]), SIMD4(repeating: iv[3]),
            SIMD4(repeating: iv[4] ^ UInt32(truncatingIfNeeded: counter)),
            SIMD4(repeating: iv[5] ^ UInt32(truncatingIfNeeded: counter &>> 32)),
            SIMD4(repeating: iv[6]), SIMD4(repeating: iv[7]),
        ]
        BLAKE2Rounds.all(&v, m)
        for index in 0..<8 {
            chain[index] ^= v[index] ^ v[index &+ 8]
        }
    }
}

// MARK: - The rounds, for one lane or four

/// What the rounds need of a word: UInt32 for one node, `SIMD4<UInt32>` for four leaves.
/// (Named methods, not operator requirements: an internal protocol's `&+` took over overload resolution in the module's
/// inlinable code.)
protocol BLAKE2Word: BitwiseCopyable {
    func plus(_ other: Self) -> Self
    func xor(_ other: Self) -> Self
    func rotatedRight(_ count: UInt32) -> Self
}

extension UInt32: BLAKE2Word {
    @inline(__always) func plus(_ other: UInt32) -> UInt32 { self &+ other }
    @inline(__always) func xor(_ other: UInt32) -> UInt32 { self ^ other }
    @inline(__always)
    func rotatedRight(_ count: UInt32) -> UInt32 { rotatedRight(by: Int(count)) }
}

extension SIMD4<UInt32>: BLAKE2Word {
    @inline(__always) func plus(_ other: SIMD4<UInt32>) -> SIMD4<UInt32> { self &+ other }
    @inline(__always) func xor(_ other: SIMD4<UInt32>) -> SIMD4<UInt32> { self ^ other }
    @inline(__always)
    func rotatedRight(_ count: UInt32) -> SIMD4<UInt32> {
        // Splatted shift counts: the vector forms (`shl`/`usra`, `rev32` for 16).
        (self &>> SIMD4(repeating: count)) | (self &<< SIMD4(repeating: 32 &- count))
    }
}

/// BLAKE2s's ten rounds, written out so every word index is a constant: as a loop over the schedule table, each word
/// was a checked index and a table load (230 instructions a round in the four-lane form, 16 of them compares).
enum BLAKE2Rounds {
    @inline(__always)
    static func g<W: BLAKE2Word>(_ v: inout InlineArray<16, W>, _ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: W, _ y: W) {
        var va = v[a], vb = v[b], vc = v[c], vd = v[d]
        va = va.plus(vb).plus(x)
        vd = vd.xor(va).rotatedRight(16)
        vc = vc.plus(vd)
        vb = vb.xor(vc).rotatedRight(12)
        va = va.plus(vb).plus(y)
        vd = vd.xor(va).rotatedRight(8)
        vc = vc.plus(vd)
        vb = vb.xor(vc).rotatedRight(7)
        v[a] = va
        v[b] = vb
        v[c] = vc
        v[d] = vd
    }

    @inline(__always)
    static func round<W: BLAKE2Word>(_ v: inout InlineArray<16, W>, _ m: InlineArray<16, W>, _ s: InlineArray<16, Int>) {
        g(&v, 0, 4, 8, 12, m[s[0]], m[s[1]])
        g(&v, 1, 5, 9, 13, m[s[2]], m[s[3]])
        g(&v, 2, 6, 10, 14, m[s[4]], m[s[5]])
        g(&v, 3, 7, 11, 15, m[s[6]], m[s[7]])
        g(&v, 0, 5, 10, 15, m[s[8]], m[s[9]])
        g(&v, 1, 6, 11, 12, m[s[10]], m[s[11]])
        g(&v, 2, 7, 8, 13, m[s[12]], m[s[13]])
        g(&v, 3, 4, 9, 14, m[s[14]], m[s[15]])
    }

    @inline(__always)
    static func all<W: BLAKE2Word>(_ v: inout InlineArray<16, W>, _ m: InlineArray<16, W>) {
        round(&v, m, [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15])
        round(&v, m, [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3])
        round(&v, m, [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4])
        round(&v, m, [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8])
        round(&v, m, [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13])
        round(&v, m, [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9])
        round(&v, m, [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11])
        round(&v, m, [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10])
        round(&v, m, [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5])
        round(&v, m, [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0])
    }
}
