public import Bytes
internal import Dispatch
#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#endif

// Multi-core forms of the stream ciphers and AEADs, for long messages: the message is cut into one chunk per lane
// (whole multiples of the cipher's batch, the last one the remainder), each lane encrypts its chunk with the counter
// advanced to where the chunk starts and MACs it from a zero state, and the partial MACs are combined in order:
// GHASH as y ← y·Hᴸ ⊕ g (L the chunk's blocks), Poly1305 as h ← h·rᴸ + g mod 2¹³⁰ − 5. Each chunk's work is the serial
// code's own, stitched where that is. The splitting depends only on lengths, which are public; the combining runs once
// per chunk. Below `minimumChunk` per lane a message takes the serial path: waking lanes costs more than it saves.
// The calls block their thread until every lane is done (`DispatchQueue.concurrentPerform`): from Swift concurrency,
// that holds a cooperative-pool thread for the message's time (milliseconds a megabyte on one lane, much less on 8);
// call them from a dedicated thread or offload them (`BytesAsync`'s `offloaded(to:)`) in async code.
//
// The caller's stack is cleared of the keys copied to it for the lanes (`erasingDeadStack`: nothing beside 128 KiB of message). What the other lanes'
// threads, Dispatch's, keep on theirs isn't: it's there until they do something else.

/// How a message of `count` bytes splits across up to `lanes` lanes: chunks of `chunkSize` bytes (a multiple of
/// `unit`, at least `minimum`), the last one shorter.
@inline(__always)
func parallelChunks(_ count: Int, lanes: Int, unit: Int, minimum: Int) -> (chunks: Int, chunkSize: Int) {
    let lanes = min(max(lanes, 1), ParallelCiphers.maximumLanes, count / minimum)
    guard lanes > 1 else { return (1, count) }
    let share = (count &+ lanes &- 1) / lanes
    let chunkSize = (share &+ unit &- 1) / unit &* unit
    return ((count &+ chunkSize &- 1) / chunkSize, chunkSize)
}

/// The parallel forms' limits.
public enum ParallelCiphers {
    /// The most lanes a message is split across.
    package static var maximumLanes: Int { 32 }
    /// The smallest chunk a lane takes (64 KiB): a lane's wake-up and the combining cost a few microseconds, a few
    /// percent of a 64 KiB chunk's time on one core.
    package static var minimumChunk: Int { 64 * 1024 }
    /// The performance cores, or every core where the system doesn't say.
    public static var defaultLanes: Int {
        #if canImport(Darwin)
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        // Unsafe: `sysctlbyname` writes at most `size` bytes, an Int32, into `count`.
        if unsafe sysctlbyname("hw.perflevel0.logicalcpu", &count, &size, nil, 0) == 0, count > 0 { return Int(count) }
        #endif
        return max(1, Int(sysconf(Int32(_SC_NPROCESSORS_ONLN))))
    }
}

// MARK: - AES-CTR

public extension AES {
    /// Encrypts or decrypts `bytes` in place with the keystream from `counter`, as
    /// ``counterMode(_:counter:)``, split across up to `lanes` cores for long inputs.
    ///
    /// - Parameters:
    ///   - bytes: The bytes, replaced by the result.
    ///   - counter: The counter, advanced past the blocks used (as the serial form leaves it).
    ///   - lanes: How many cores at most; ``ParallelCiphers/defaultLanes`` is the performance cores. Inputs shorter
    ///     than two `ParallelCiphers.minimumChunk` (64 KiB) chunks run on the caller's thread.
    func counterMode(_ bytes: inout MutableRawSpan, counter: inout Counter, lanes: Int) {
        let count = bytes.byteCount
        let (chunks, chunkSize) = parallelChunks(count, lanes: lanes, unit: 192, minimum: ParallelCiphers.minimumChunk)
        guard chunks > 1, counter.pendingCount == 0 else {
            counterMode(&bytes, counter: &counter)
            return
        }
        let start = counter
        erasingDeadStack {
            let aes = self
            // Unsafe: the bytes lent to the lanes. Safe: lane `c` reads and writes only its own chunk (disjoint, within
            // `count`), and `concurrentPerform` returns once every lane is done, inside the closure that lends them.
            unsafe bytes.withLentBytes { lent in
                DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                    let offset = chunk &* chunkSize
                    var piece = unsafe MutableRawSpan(_unsafeStart: lent.buffer.baseAddress! + offset, byteCount: min(chunkSize, count &- offset))
                    var laneCounter = start
                    laneCounter.advance(by: UInt64(offset &>> 4))
                    aes.counterMode(&piece, counter: &laneCounter)
                }
            }
        }
        // Where the serial form leaves it: past every whole block, with the last partial block's keystream pending.
        counter.advance(by: UInt64(count &>> 4))
        if count & 15 != 0 {
            let stream = encrypt(counter.next())
            counter.pending = stream
            counter.pendingCount = 16 &- (count & 15)
        }
    }
}

// MARK: - AES-GCM

extension AESGCM {
    /// ``seal(_:nonce:authenticating:)`` split across up to `lanes` cores for long messages: the same ciphertext and
    /// tag.
    ///
    /// - Parameters:
    ///   - message: The plaintext, replaced by the ciphertext.
    ///   - nonce: 12 bytes, never reused with this key.
    ///   - aad: Additional data authenticated but not encrypted.
    ///   - lanes: How many cores at most (``ParallelCiphers/defaultLanes``: the performance cores). Messages shorter
    ///     than two `ParallelCiphers.minimumChunk` (64 KiB) chunks are sealed on the caller's thread.
    /// - Returns: The 16-byte tag.
    public func seal(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan, lanes: Int) -> InlineArray<16, UInt8> {
        let count = message.byteCount
        let (chunks, chunkSize) = parallelChunks(count, lanes: lanes, unit: 128, minimum: ParallelCiphers.minimumChunk)
        guard chunks > 1 else { return seal(&message, nonce: nonce, authenticating: aad) }
        precondition(count <= Self.maximumMessageByteCount, "AES-GCM messages are at most 2^36 - 32 bytes")
        return erasingDeadStack {
            let (j0, counter) = Self.counterBlocks(nonce)
            var hash = FieldElement.zero
            absorb(aad, into: &hash)
            let hashes = laneHashes(&message, chunks: chunks, chunkSize: chunkSize, counter: counter, sealing: true)
            let y = combine(hash, hashes, chunks: chunks, chunkSize: chunkSize, count: count)
            return finishTag(y, aadByteCount: aad.byteCount, ciphertextByteCount: count, j0: j0)
        }
    }

    /// ``open(_:nonce:authenticating:tag:)`` split across up to `lanes` cores for long messages. Each lane hashes and
    /// decrypts its chunk in one pass; if the tag doesn't match, the whole message is encrypted back, so `message`
    /// holds the ciphertext it was called with when this throws (don't read it from elsewhere during the call).
    ///
    /// - Throws: ``BytesError/mismatch`` if the tag doesn't match; ``BytesError/invalidValue`` if `tag` isn't 16 bytes
    ///   or the message is too long.
    public func open(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan, tag: RawSpan, lanes: Int) throws(BytesError) {
        let count = message.byteCount
        let (chunks, chunkSize) = parallelChunks(count, lanes: lanes, unit: 128, minimum: ParallelCiphers.minimumChunk)
        guard chunks > 1 else {
            try open(&message, nonce: nonce, authenticating: aad, tag: tag)
            return
        }
        guard tag.byteCount == 16, count <= Self.maximumMessageByteCount else { throw .invalidValue }
        try erasingDeadStack { () throws(BytesError) in
            let (j0, counter) = Self.counterBlocks(nonce)
            var hash = FieldElement.zero
            absorb(aad, into: &hash)
            let hashes = laneHashes(&message, chunks: chunks, chunkSize: chunkSize, counter: counter, sealing: false)
            let y = combine(hash, hashes, chunks: chunks, chunkSize: chunkSize, count: count)
            let expected = finishTag(y, aadByteCount: aad.byteCount, ciphertextByteCount: count, j0: j0)
            guard constantTimeEquals(expected.span.bytes, tag) else {
                // The same keystream again: the ciphertext, as it was.
                var restoring = counter
                aes.counterMode(&message, counter: &restoring, lanes: lanes)
                throw .mismatch
            }
        }
    }

    /// Each lane's chunk encrypted (or decrypted) in place and its ciphertext's GHASH from zero: words 2c (low) and
    /// 2c + 1 (high) for lane c.
    func laneHashes(_ message: inout MutableRawSpan, chunks: Int, chunkSize: Int, counter: AES.Counter, sealing: Bool)
        -> InlineArray<64, UInt64> {
        // Two words a lane: the stores below are unchecked in optimized builds, so the lane count is checked here.
        precondition(chunks <= ParallelCiphers.maximumLanes && ParallelCiphers.maximumLanes <= 32, "More lanes than result slots")
        var hashes = InlineArray<64, UInt64>(repeating: 0)
        let count = message.byteCount, aead = self
        var hashSpan = hashes.mutableSpan
        var hashBytes = MutableRawSpan(mutating: &hashSpan)
        // Unsafe: the message and the hashes lent to the lanes. Safe: lane `c` reads and writes only its own chunk
        // (disjoint, within `count`) and words 2c and 2c + 1 (chunks ≤ 32), and `concurrentPerform` returns once every
        // lane is done, inside the closures that lend them.
        unsafe hashBytes.withLentBytes { results in
            unsafe message.withLentBytes { lent in
                DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                    let offset = chunk &* chunkSize
                    var piece = unsafe MutableRawSpan(_unsafeStart: lent.buffer.baseAddress! + offset, byteCount: min(chunkSize, count &- offset))
                    var laneCounter = counter
                    laneCounter.advance(by: UInt64(offset &>> 4))
                    let hash = sealing ? aead.sealChunk(&piece, counter: &laneCounter) : aead.openChunk(&piece, counter: &laneCounter)
                    unsafe results.buffer.storeBytes(of: hash.low, toByteOffset: chunk &* 16, as: UInt64.self)
                    unsafe results.buffer.storeBytes(of: hash.high, toByteOffset: chunk &* 16 &+ 8, as: UInt64.self)
                }
            }
        }
        return hashes
    }

    /// A chunk encrypted in place, and its ciphertext's GHASH from zero (the last block padded, for the last chunk).
    func sealChunk(_ chunk: inout MutableRawSpan, counter: inout AES.Counter) -> FieldElement {
        var hash = FieldElement.zero
        var done = 0
        #if HardwareCrypto && arch(arm64) && !Portable
        // Unsafe: the chunk's memory for the stitched loop. Safe: within its `byteCount`, not kept.
        done = chunk.byteCount < 128 ? 0 : chunk.withUnsafeMutableBytes { buffer in
            unsafe sealBatches(buffer.baseAddress, to: buffer.baseAddress, count: buffer.count, counter: &counter, hash: &hash)
        }
        #endif
        var rest = chunk._mutatingExtracting(done...)
        aes.counterMode(&rest, counter: &counter)
        absorb(rest.bytes, into: &hash)
        return hash
    }

    /// A chunk's ciphertext hashed from zero, and the chunk decrypted in place.
    func openChunk(_ chunk: inout MutableRawSpan, counter: inout AES.Counter) -> FieldElement {
        var hash = FieldElement.zero
        var done = 0
        #if HardwareCrypto && arch(arm64) && !Portable
        // Unsafe: the chunk's memory for the stitched loop. Safe: within its `byteCount`, not kept.
        done = chunk.byteCount < 128 ? 0 : chunk.withUnsafeMutableBytes { buffer in
            unsafe openBatches(buffer.baseAddress, to: buffer.baseAddress, count: buffer.count, counter: &counter, hash: &hash)
        }
        #endif
        absorb(chunk.bytes.extracting(done...), into: &hash)
        var rest = chunk._mutatingExtracting(done...)
        aes.counterMode(&rest, counter: &counter)
        return hash
    }

    /// The running hash after the AAD, then each chunk's: y ← y·Hᴸ ⊕ g, L the chunk's blocks.
    func combine(_ start: FieldElement, _ hashes: borrowing InlineArray<64, UInt64>, chunks: Int, chunkSize: Int, count: Int) -> FieldElement {
        let full = Self.power(hashKey, chunkSize &>> 4)
        var y = start
        for chunk in 0..<chunks {
            let length = min(chunkSize, count &- chunk &* chunkSize)
            let factor = length == chunkSize ? full : Self.power(hashKey, (length &+ 15) &>> 4)
            let product = multiply(y, factor)
            y = FieldElement(low: product.low ^ hashes[2 &* chunk], high: product.high ^ hashes[2 &* chunk &+ 1])
        }
        return y
    }

    /// Hᵏ (k ≥ 1) by squaring and multiplying.
    static func power(_ h: FieldElement, _ k: Int) -> FieldElement {
        var result = h, square = h
        var remaining = k &- 1
        // result = h·h^(remaining), square-and-multiply over remaining's bits.
        while remaining > 0 {
            if remaining & 1 == 1 { result = multiply(result, square) }
            square = multiply(square, square)
            remaining &>>= 1
        }
        return result
    }
}

// MARK: - ChaCha20-Poly1305

extension ChaCha20Poly1305 {
    /// ``seal(_:nonce:authenticating:)`` split across up to `lanes` cores for long messages: the same ciphertext and
    /// tag.
    ///
    /// - Parameters:
    ///   - message: The plaintext, replaced by the ciphertext.
    ///   - nonce: 12 bytes, never reused with this key.
    ///   - aad: Additional data authenticated but not encrypted.
    ///   - lanes: How many cores at most (``ParallelCiphers/defaultLanes``: the performance cores). Messages shorter
    ///     than two `ParallelCiphers.minimumChunk` (64 KiB) chunks are sealed on the caller's thread.
    /// - Returns: The 16-byte tag.
    public func seal(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan, lanes: Int) -> InlineArray<16, UInt8> {
        let count = message.byteCount
        let (chunks, chunkSize) = parallelChunks(count, lanes: lanes, unit: 512, minimum: ParallelCiphers.minimumChunk)
        guard chunks > 1 else { return seal(&message, nonce: nonce, authenticating: aad) }
        precondition(count <= Self.maximumMessageByteCount, "ChaCha20-Poly1305 messages are at most 2^32 - 1 blocks")
        let nonceWords = Self.nonceWords(nonce)
        return erasingDeadStack {
            let (r, s) = ChaCha20.keyBlock(key: key, counter: 0, nonce: nonceWords)
            var mac = Poly1305(r: r, s: s)
            mac.blocks(aad)
            let partials = laneMACs(&message, chunks: chunks, chunkSize: chunkSize, nonce: nonceWords, mac: mac, sealing: true)
            mac.combine(partials, chunks: chunks, chunkSize: chunkSize, count: count)
            mac.lengths(aad: aad.byteCount, ciphertext: count)
            return mac.tag()
        }
    }

    /// ``open(_:nonce:authenticating:tag:)`` split across up to `lanes` cores for long messages. Each lane
    /// authenticates and decrypts its chunk in one pass; if the tag doesn't match, the whole message is encrypted
    /// back, so `message` holds the ciphertext it was called with when this throws.
    ///
    /// - Throws: ``BytesError/mismatch`` if the tag doesn't match; ``BytesError/invalidValue`` if `tag` isn't 16 bytes
    ///   or the message is too long.
    public func open(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan, tag: RawSpan, lanes: Int) throws(BytesError) {
        let count = message.byteCount
        let (chunks, chunkSize) = parallelChunks(count, lanes: lanes, unit: 512, minimum: ParallelCiphers.minimumChunk)
        guard chunks > 1 else {
            try open(&message, nonce: nonce, authenticating: aad, tag: tag)
            return
        }
        guard tag.byteCount == 16, count <= Self.maximumMessageByteCount else { throw .invalidValue }
        let nonceWords = Self.nonceWords(nonce)
        try erasingDeadStack { () throws(BytesError) in
            let (r, s) = ChaCha20.keyBlock(key: key, counter: 0, nonce: nonceWords)
            var mac = Poly1305(r: r, s: s)
            mac.blocks(aad)
            let partials = laneMACs(&message, chunks: chunks, chunkSize: chunkSize, nonce: nonceWords, mac: mac, sealing: false)
            mac.combine(partials, chunks: chunks, chunkSize: chunkSize, count: count)
            mac.lengths(aad: aad.byteCount, ciphertext: count)
            let expected = mac.tag()
            guard constantTimeEquals(expected.span.bytes, tag) else {
                // XOR again with the same keystream, on the lanes: the ciphertext, as it was.
                restore(&message, chunks: chunks, chunkSize: chunkSize, nonce: nonceWords)
                throw .mismatch
            }
        }
    }

    /// Each lane's chunk encrypted (or decrypted) in place and its ciphertext's Poly1305 accumulator from zero (h0,
    /// h1, h2 per lane).
    func laneMACs(_ message: inout MutableRawSpan, chunks: Int, chunkSize: Int, nonce: (UInt32, UInt32, UInt32), mac: Poly1305,
                  sealing: Bool) -> InlineArray<96, UInt64> {
        // Three words a lane: the stores below are unchecked in optimized builds, so the lane count is checked here.
        precondition(chunks <= ParallelCiphers.maximumLanes && ParallelCiphers.maximumLanes <= 32, "More lanes than result slots")
        var partials = InlineArray<96, UInt64>(repeating: 0)
        let count = message.byteCount, key = key
        var start = mac
        (start.h0, start.h1, start.h2) = (0, 0, 0)
        let zero = start
        var partialSpan = partials.mutableSpan
        var partialBytes = MutableRawSpan(mutating: &partialSpan)
        // Unsafe: the message and the accumulators lent to the lanes. Safe: lane `c` reads and writes only its own
        // chunk (disjoint, within `count`) and words 3c…3c + 2 (chunks ≤ 32), and `concurrentPerform` returns once
        // every lane is done, inside the closures that lend them.
        unsafe partialBytes.withLentBytes { results in
            unsafe message.withLentBytes { lent in
                DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                    let offset = chunk &* chunkSize
                    var piece = unsafe MutableRawSpan(_unsafeStart: lent.buffer.baseAddress! + offset, byteCount: min(chunkSize, count &- offset))
                    var laneMAC = zero
                    // Block 0 made the Poly1305 key; the message starts at block 1.
                    let counter = UInt32(truncatingIfNeeded: 1 &+ offset &>> 6)
                    ChaCha20.lane(&piece, key: key, counter: counter, nonce: nonce, mac: &laneMAC, sealing: sealing)
                    let base = chunk &* 24
                    unsafe results.buffer.storeBytes(of: laneMAC.h0, toByteOffset: base, as: UInt64.self)
                    unsafe results.buffer.storeBytes(of: laneMAC.h1, toByteOffset: base &+ 8, as: UInt64.self)
                    unsafe results.buffer.storeBytes(of: laneMAC.h2, toByteOffset: base &+ 16, as: UInt64.self)
                }
            }
        }
        return partials
    }

    /// The keystream XORed again over every chunk, on the lanes.
    func restore(_ message: inout MutableRawSpan, chunks: Int, chunkSize: Int, nonce: (UInt32, UInt32, UInt32)) {
        let count = message.byteCount, key = key
        // Unsafe: the message lent to the lanes. Safe: lane `c` touches only its own chunk, and `concurrentPerform`
        // returns once every lane is done.
        unsafe message.withLentBytes { lent in
            DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                let offset = chunk &* chunkSize
                var piece = unsafe MutableRawSpan(_unsafeStart: lent.buffer.baseAddress! + offset, byteCount: min(chunkSize, count &- offset))
                ChaCha20.xor(&piece, key: key, counter: UInt32(truncatingIfNeeded: 1 &+ offset &>> 6), nonce: nonce)
            }
        }
    }
}

extension Poly1305 {
    /// The accumulator after the AAD, then each lane's: h ← h·rᴸ + g mod 2¹³⁰ − 5, L the chunk's 16-byte blocks (the
    /// last one's padded).
    mutating func combine(_ partials: borrowing InlineArray<96, UInt64>, chunks: Int, chunkSize: Int, count: Int) {
        let r = (r0, r1, UInt64(0))
        let full = Self.power(r, chunkSize &>> 4)
        var h = (h0, h1, h2)
        for chunk in 0..<chunks {
            let length = min(chunkSize, count &- chunk &* chunkSize)
            let factor = length == chunkSize ? full : Self.power(r, (length &+ 15) &>> 4)
            h = Self.add(Self.multiply(h, factor), (partials[3 &* chunk], partials[3 &* chunk &+ 1], partials[3 &* chunk &+ 2]))
        }
        (h0, h1, h2) = h
    }

    /// a + b, each h0 + h1·2⁶⁴ + h2·2¹²⁸.
    @inline(__always)
    static func add(_ a: (UInt64, UInt64, UInt64), _ b: (UInt64, UInt64, UInt64)) -> (UInt64, UInt64, UInt64) {
        let (s0, c0) = a.0.addingReportingOverflow(b.0)
        let (s1a, c1) = a.1.addingReportingOverflow(b.1)
        let (s1, c2) = s1a.addingReportingOverflow(c0 ? 1 : 0)
        return (s0, s1, a.2 &+ b.2 &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0))
    }

    /// rᵏ (k ≥ 1) mod 2¹³⁰ − 5, partially reduced, by squaring and multiplying.
    static func power(_ r: (UInt64, UInt64, UInt64), _ k: Int) -> (UInt64, UInt64, UInt64) {
        var result = r, square = r
        var remaining = k &- 1
        while remaining > 0 {
            if remaining & 1 == 1 { result = multiply(result, square) }
            square = multiply(square, square)
            remaining &>>= 1
        }
        return result
    }

    /// a × b mod 2¹³⁰ − 5, for a and b below 2¹³² (each h0 + h1·2⁶⁴ + h2·2¹²⁸), partially reduced (below 2¹³¹):
    /// five 26-bit limbs each (poly1305-donna-32's product), which, unlike ``absorb(_:_:)``'s, needs no clamped factor.
    /// Every column sum stays below 2⁶¹: limbs below 2²⁸, the folded ones times 5.
    package static func multiply(_ a: (UInt64, UInt64, UInt64), _ b: (UInt64, UInt64, UInt64)) -> (UInt64, UInt64, UInt64) {
        let mask: UInt64 = 0x3FF_FFFF
        @inline(__always) func limbs(_ x: (UInt64, UInt64, UInt64)) -> (UInt64, UInt64, UInt64, UInt64, UInt64) {
            (x.0 & mask, (x.0 &>> 26) & mask, (x.0 &>> 52 | x.1 &<< 12) & mask, (x.1 &>> 14) & mask, x.1 &>> 40 | x.2 &<< 24)
        }
        let (a0, a1, a2, a3, a4) = limbs(a), (b0, b1, b2, b3, b4) = limbs(b)
        let s1 = b1 &* 5, s2 = b2 &* 5, s3 = b3 &* 5, s4 = b4 &* 5
        var d0 = a0 &* b0 &+ a1 &* s4 &+ a2 &* s3 &+ a3 &* s2 &+ a4 &* s1
        var d1 = a0 &* b1 &+ a1 &* b0 &+ a2 &* s4 &+ a3 &* s3 &+ a4 &* s2
        var d2 = a0 &* b2 &+ a1 &* b1 &+ a2 &* b0 &+ a3 &* s4 &+ a4 &* s3
        var d3 = a0 &* b3 &+ a1 &* b2 &+ a2 &* b1 &+ a3 &* b0 &+ a4 &* s4
        var d4 = a0 &* b4 &+ a1 &* b3 &+ a2 &* b2 &+ a3 &* b1 &+ a4 &* b0
        var carry = d0 &>> 26; d0 &= mask
        d1 &+= carry; carry = d1 &>> 26; d1 &= mask
        d2 &+= carry; carry = d2 &>> 26; d2 &= mask
        d3 &+= carry; carry = d3 &>> 26; d3 &= mask
        d4 &+= carry; carry = d4 &>> 26; d4 &= mask
        d0 &+= carry &* 5; carry = d0 &>> 26; d0 &= mask
        d1 &+= carry; carry = d1 &>> 26; d1 &= mask
        d2 &+= carry
        // Back to 64-bit words, by additions (d2 can be 2²⁶ exactly, reaching d3's bit): the 128-bit sum of the limbs
        // below bit 128, at most one carry past it, and d4's top bits above.
        let (sum2, overflow2) = (UInt128(d0) | UInt128(d1) &<< 26).addingReportingOverflow(UInt128(d2) &<< 52)
        let (sum3, overflow3) = sum2.addingReportingOverflow(UInt128(d3) &<< 78)
        let (sum, overflow4) = sum3.addingReportingOverflow(UInt128(d4 & 0xFF_FFFF) &<< 104)
        let overflows = UInt64(overflow2 ? 1 : 0) &+ UInt64(overflow3 ? 1 : 0) &+ UInt64(overflow4 ? 1 : 0)
        return (UInt64(truncatingIfNeeded: sum), UInt64(truncatingIfNeeded: sum &>> 64), d4 &>> 24 &+ overflows)
    }
}
