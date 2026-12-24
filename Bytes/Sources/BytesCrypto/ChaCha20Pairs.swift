internal import Bytes
#if HardwareCrypto && arch(arm64) && !Portable
internal import CBytesCrypto

// ChaCha20 four blocks at a time with `xar`, which XORs two vectors and rotates the result in one operation, but only in 64-bit
// lanes. So each 32-bit word is kept twice in a 64-bit lane: rotating two equal halves together rotates each of them, and a
// 32-bit add works on both. A quarter round is then eight operations, one after the other, where four blocks a vector take 14:
// `eor`, then `rev32`, `tbl`, or `shl` and `sri` for each rotation.
//
// A vector holds a word of two blocks instead of four, so the work a block is a little more (64 operations a double round for two
// blocks, against 112 for four), but the chain is 16 operations a double round instead of 28. Four blocks this way fill the
// four vector pipes exactly as long as their chains last (128 operations, 32 cycles) and the 32 registers with nothing to spare
// or spill; as one word of four blocks a vector, their chains take 56 cycles whatever else could run.

extension ChaCha20Poly1305 {
    /// `seal` for a message that isn't empty. The first pass makes the Poly1305 key (block 0) and the first 192 or 256 bytes of keystream.
    @inline(never)
    func sealPairs(_ message: inout MutableRawSpan, nonce: (UInt32, UInt32, UInt32), authenticating aad: RawSpan) -> InlineArray<16, UInt8> {
        let rows = ChaCha20.Rows(key: key, nonce: nonce)
        let count = message.byteCount
        let pass = ChaCha20.firstPass(key, nonce, rows, count: count)
        let start = pass.byteCount, counter = pass.nextCounter
        var mac = pass.mac
        mac.blocks(aad)
        ChaCha20.xorChunks(&message, from: 0, count: min(count, start), pass.blocks, first: pass.first)
        if count <= start {
            mac.blocks(message.bytes)
        } else {
            ChaCha20.pairs(&message, from: start, authenticated: 0, rows, counter: counter, mac: &mac, sealing: true)
        }
        mac.lengths(aad: aad.byteCount, ciphertext: count)
        return mac.tag()
    }

    /// `open` for a message that isn't empty: up to 512 bytes (two passes) decrypted once checked, longer ones while they're authenticated, and
    /// encrypted back if the tag doesn't match.
    @inline(never)
    func openPairs(
        _ message: inout MutableRawSpan, nonce: (UInt32, UInt32, UInt32), authenticating aad: RawSpan, tag: RawSpan
    ) throws(BytesError) {
        let rows = ChaCha20.Rows(key: key, nonce: nonce)
        let count = message.byteCount
        let pass = ChaCha20.firstPass(key, nonce, rows, count: count)
        let start = pass.byteCount, counter = pass.nextCounter
        var mac = pass.mac
        mac.blocks(aad)
        if count <= start {
            mac.blocks(message.bytes)
            try check(&mac, aad: aad, count: count, tag: tag)
            ChaCha20.xorChunks(&message, from: 0, count: count, pass.blocks, first: pass.first)
        } else if count <= start &+ 256 {
            var authenticated = 0
            let (p, q) = ChaCha20.rounds(
                rows, counter: counter, authenticating: message.bytes, from: &authenticated, to: count, mac: &mac
            )
            mac.blocks(message.bytes.extracting(authenticated...))
            try check(&mac, aad: aad, count: count, tag: tag)
            ChaCha20.xorChunks(&message, from: 0, count: start, pass.blocks, first: pass.first)
            ChaCha20.xor(&message, at: start, p, q, rows, counter: counter)
        } else {
            mac.blocks(message.bytes.extracting(first: start))
            ChaCha20.xorChunks(&message, from: 0, count: start, pass.blocks, first: pass.first)
            ChaCha20.pairs(&message, from: start, authenticated: start, rows, counter: counter, mac: &mac, sealing: false)
            do {
                try check(&mac, aad: aad, count: count, tag: tag)
            } catch {
                // XOR again with the same keystream: the ciphertext, as it was.
                ChaCha20.xor(&message, key: key, counter: 1, nonce: nonce)
                throw error
            }
        }
    }

    /// Ends `mac` with the lengths and compares it with `tag` in constant time.
    @inline(__always)
    private func check(_ mac: inout Poly1305, aad: RawSpan, count: Int, tag: RawSpan) throws(BytesError) {
        mac.lengths(aad: aad.byteCount, ciphertext: count)
        let expected = mac.tag()
        guard constantTimeEquals(expected.span.bytes, tag) else { throw .mismatch }
    }
}

extension ChaCha20 {
    /// Whether this build has `xar`: a constant, so the test folds away.
    @inline(__always)
    static var hasXAR: Bool { BYTES_CRYPTO_HAS_EOR3 != 0 }

    /// The 16 state words of two blocks: `xN` is word N of the first block twice, then of the second twice.
    struct Pair {
        var x0: SIMD4<UInt32>, x1: SIMD4<UInt32>, x2: SIMD4<UInt32>, x3: SIMD4<UInt32>
        var x4: SIMD4<UInt32>, x5: SIMD4<UInt32>, x6: SIMD4<UInt32>, x7: SIMD4<UInt32>
        var x8: SIMD4<UInt32>, x9: SIMD4<UInt32>, x10: SIMD4<UInt32>, x11: SIMD4<UInt32>
        var x12: SIMD4<UInt32>, x13: SIMD4<UInt32>, x14: SIMD4<UInt32>, x15: SIMD4<UInt32>

        /// Blocks `counter` and `counter` + 1 before their rounds.
        @inline(__always)
        init(_ rows: Rows, counter: UInt32) {
            x0 = SIMD4(repeating: rows.constants[0]); x1 = SIMD4(repeating: rows.constants[1])
            x2 = SIMD4(repeating: rows.constants[2]); x3 = SIMD4(repeating: rows.constants[3])
            x4 = SIMD4(repeating: rows.keyLow[0]); x5 = SIMD4(repeating: rows.keyLow[1])
            x6 = SIMD4(repeating: rows.keyLow[2]); x7 = SIMD4(repeating: rows.keyLow[3])
            x8 = SIMD4(repeating: rows.keyHigh[0]); x9 = SIMD4(repeating: rows.keyHigh[1])
            x10 = SIMD4(repeating: rows.keyHigh[2]); x11 = SIMD4(repeating: rows.keyHigh[3])
            x12 = SIMD4(repeating: counter) &+ SIMD4(0, 0, 1, 1)
            x13 = SIMD4(repeating: rows.nonce[1]); x14 = SIMD4(repeating: rows.nonce[2]); x15 = SIMD4(repeating: rows.nonce[3])
        }
    }

    /// A block's state before the rounds as its four rows; `nonce` has the block counter's place first, zero.
    struct Rows {
        var constants: SIMD4<UInt32>, keyLow: SIMD4<UInt32>, keyHigh: SIMD4<UInt32>, nonce: SIMD4<UInt32>

        @inline(__always)
        init(key: InlineArray<8, UInt32>, nonce: (UInt32, UInt32, UInt32)) {
            let c = ChaCha20.constants
            constants = SIMD4(c.0, c.1, c.2, c.3)
            keyLow = SIMD4(key[0], key[1], key[2], key[3])
            keyHigh = SIMD4(key[4], key[5], key[6], key[7])
            self.nonce = SIMD4(0, nonce.0, nonce.1, nonce.2)
        }
    }

    /// Eight quarter rounds at once, `a0`, `b0`, `c0`, `d0` the first. Each step is eight operations that wait for nothing but the step before; the
    /// ordering statement after it (no instruction) keeps LLVM from putting one quarter round's steps in a row.
    @inline(__always)
    static func quarterRounds(
        _ a0: inout SIMD4<UInt32>, _ a1: inout SIMD4<UInt32>, _ a2: inout SIMD4<UInt32>, _ a3: inout SIMD4<UInt32>,
        _ a4: inout SIMD4<UInt32>, _ a5: inout SIMD4<UInt32>, _ a6: inout SIMD4<UInt32>, _ a7: inout SIMD4<UInt32>,
        _ b0: inout SIMD4<UInt32>, _ b1: inout SIMD4<UInt32>, _ b2: inout SIMD4<UInt32>, _ b3: inout SIMD4<UInt32>,
        _ b4: inout SIMD4<UInt32>, _ b5: inout SIMD4<UInt32>, _ b6: inout SIMD4<UInt32>, _ b7: inout SIMD4<UInt32>,
        _ c0: inout SIMD4<UInt32>, _ c1: inout SIMD4<UInt32>, _ c2: inout SIMD4<UInt32>, _ c3: inout SIMD4<UInt32>,
        _ c4: inout SIMD4<UInt32>, _ c5: inout SIMD4<UInt32>, _ c6: inout SIMD4<UInt32>, _ c7: inout SIMD4<UInt32>,
        _ d0: inout SIMD4<UInt32>, _ d1: inout SIMD4<UInt32>, _ d2: inout SIMD4<UInt32>, _ d3: inout SIMD4<UInt32>,
        _ d4: inout SIMD4<UInt32>, _ d5: inout SIMD4<UInt32>, _ d6: inout SIMD4<UInt32>, _ d7: inout SIMD4<UInt32>
    ) {
        // Unsafe (each `bytes_in_order8_words`): pointers to the eight parameters. Safe: it only names them as an empty assembly statement's
        // operands, during the call.
        a0 = bytes_add_into(a0, b0); a1 = bytes_add_into(a1, b1); a2 = bytes_add_into(a2, b2); a3 = bytes_add_into(a3, b3)
        a4 = bytes_add_into(a4, b4); a5 = bytes_add_into(a5, b5); a6 = bytes_add_into(a6, b6); a7 = bytes_add_into(a7, b7)
        unsafe bytes_in_order8_words(&a0, &a1, &a2, &a3, &a4, &a5, &a6, &a7)
        d0 = bytes_xar_left16_into(d0, a0); d1 = bytes_xar_left16_into(d1, a1); d2 = bytes_xar_left16_into(d2, a2); d3 = bytes_xar_left16_into(d3, a3)
        d4 = bytes_xar_left16_into(d4, a4); d5 = bytes_xar_left16_into(d5, a5); d6 = bytes_xar_left16_into(d6, a6); d7 = bytes_xar_left16_into(d7, a7)
        unsafe bytes_in_order8_words(&d0, &d1, &d2, &d3, &d4, &d5, &d6, &d7)
        c0 = bytes_add_into(c0, d0); c1 = bytes_add_into(c1, d1); c2 = bytes_add_into(c2, d2); c3 = bytes_add_into(c3, d3)
        c4 = bytes_add_into(c4, d4); c5 = bytes_add_into(c5, d5); c6 = bytes_add_into(c6, d6); c7 = bytes_add_into(c7, d7)
        unsafe bytes_in_order8_words(&c0, &c1, &c2, &c3, &c4, &c5, &c6, &c7)
        b0 = bytes_xar_left12_into(b0, c0); b1 = bytes_xar_left12_into(b1, c1); b2 = bytes_xar_left12_into(b2, c2); b3 = bytes_xar_left12_into(b3, c3)
        b4 = bytes_xar_left12_into(b4, c4); b5 = bytes_xar_left12_into(b5, c5); b6 = bytes_xar_left12_into(b6, c6); b7 = bytes_xar_left12_into(b7, c7)
        unsafe bytes_in_order8_words(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7)
        a0 = bytes_add_into(a0, b0); a1 = bytes_add_into(a1, b1); a2 = bytes_add_into(a2, b2); a3 = bytes_add_into(a3, b3)
        a4 = bytes_add_into(a4, b4); a5 = bytes_add_into(a5, b5); a6 = bytes_add_into(a6, b6); a7 = bytes_add_into(a7, b7)
        unsafe bytes_in_order8_words(&a0, &a1, &a2, &a3, &a4, &a5, &a6, &a7)
        d0 = bytes_xar_left8_into(d0, a0); d1 = bytes_xar_left8_into(d1, a1); d2 = bytes_xar_left8_into(d2, a2); d3 = bytes_xar_left8_into(d3, a3)
        d4 = bytes_xar_left8_into(d4, a4); d5 = bytes_xar_left8_into(d5, a5); d6 = bytes_xar_left8_into(d6, a6); d7 = bytes_xar_left8_into(d7, a7)
        unsafe bytes_in_order8_words(&d0, &d1, &d2, &d3, &d4, &d5, &d6, &d7)
        c0 = bytes_add_into(c0, d0); c1 = bytes_add_into(c1, d1); c2 = bytes_add_into(c2, d2); c3 = bytes_add_into(c3, d3)
        c4 = bytes_add_into(c4, d4); c5 = bytes_add_into(c5, d5); c6 = bytes_add_into(c6, d6); c7 = bytes_add_into(c7, d7)
        unsafe bytes_in_order8_words(&c0, &c1, &c2, &c3, &c4, &c5, &c6, &c7)
        b0 = bytes_xar_left7_into(b0, c0); b1 = bytes_xar_left7_into(b1, c1); b2 = bytes_xar_left7_into(b2, c2); b3 = bytes_xar_left7_into(b3, c3)
        b4 = bytes_xar_left7_into(b4, c4); b5 = bytes_xar_left7_into(b5, c5); b6 = bytes_xar_left7_into(b6, c6); b7 = bytes_xar_left7_into(b7, c7)
        unsafe bytes_in_order8_words(&b0, &b1, &b2, &b3, &b4, &b5, &b6, &b7)
    }

    /// The first half of a double round for both pairs: the columns.
    @inline(__always)
    static func columns(_ p: inout Pair, _ q: inout Pair) {
        quarterRounds(
            &p.x0, &p.x1, &p.x2, &p.x3, &q.x0, &q.x1, &q.x2, &q.x3, &p.x4, &p.x5, &p.x6, &p.x7, &q.x4, &q.x5, &q.x6, &q.x7,
            &p.x8, &p.x9, &p.x10, &p.x11, &q.x8, &q.x9, &q.x10, &q.x11, &p.x12, &p.x13, &p.x14, &p.x15, &q.x12, &q.x13, &q.x14, &q.x15
        )
    }

    /// The second half: the diagonals.
    @inline(__always)
    static func diagonals(_ p: inout Pair, _ q: inout Pair) {
        quarterRounds(
            &p.x0, &p.x1, &p.x2, &p.x3, &q.x0, &q.x1, &q.x2, &q.x3, &p.x5, &p.x6, &p.x7, &p.x4, &q.x5, &q.x6, &q.x7, &q.x4,
            &p.x10, &p.x11, &p.x8, &p.x9, &q.x10, &q.x11, &q.x8, &q.x9, &p.x15, &p.x12, &p.x13, &p.x14, &q.x15, &q.x12, &q.x13, &q.x14
        )
    }

    /// Four words of the two blocks as a vector each, plus their `row` from before the rounds: 16 bytes of each block's keystream.
    @inline(__always)
    static func keystream(
        _ a: SIMD4<UInt32>, _ b: SIMD4<UInt32>, _ c: SIMD4<UInt32>, _ d: SIMD4<UInt32>, _ row: SIMD4<UInt32>, _ otherRow: SIMD4<UInt32>
    ) -> (SIMD4<UInt32>, SIMD4<UInt32>) {
        let ab = bytes_trn1_words(a, b), cd = bytes_trn1_words(c, d)
        return (bytes_low_halves(ab, cd) &+ row, bytes_high_halves(ab, cd) &+ otherRow)
    }

    /// Calls `body` with each 16 bytes of a pair's keystream and their place, in 16s, from its first block's start.
    @inline(__always)
    static func eachChunk(of p: Pair, _ rows: Rows, counter: UInt32, _ body: (Int, SIMD4<UInt32>) -> Void) {
        let row0 = keystream(p.x0, p.x1, p.x2, p.x3, rows.constants, rows.constants)
        body(0, row0.0); body(4, row0.1)
        let row1 = keystream(p.x4, p.x5, p.x6, p.x7, rows.keyLow, rows.keyLow)
        body(1, row1.0); body(5, row1.1)
        let row2 = keystream(p.x8, p.x9, p.x10, p.x11, rows.keyHigh, rows.keyHigh)
        body(2, row2.0); body(6, row2.1)
        let row3 = keystream(
            p.x12, p.x13, p.x14, p.x15, rows.nonce &+ SIMD4(counter, 0, 0, 0), rows.nonce &+ SIMD4(counter &+ 1, 0, 0, 0)
        )
        body(3, row3.0); body(7, row3.1)
    }

    /// Four keystream blocks from `counter` on, in the order of their bytes.
    @inline(__always)
    static func fourBlocks(_ rows: Rows, counter: UInt32) -> InlineArray<16, SIMD4<UInt32>> {
        var p = Pair(rows, counter: counter), q = Pair(rows, counter: counter &+ 2)
        for _ in 0..<10 {
            columns(&p, &q)
            diagonals(&p, &q)
        }
        return InlineArray(p, q, rows, counter: counter)
    }

    /// Four keystream blocks from `counter` on, and beside them, in scalar code on the core's other units, block 0's first 32 bytes: the Poly1305
    /// key, r then s. A message whose keystream just doesn't fit beside its key's block in one pass saves the pass.
    @inline(__always)
    static func keyAndFourBlocks(
        _ key: InlineArray<8, UInt32>, _ nonce: (UInt32, UInt32, UInt32), _ rows: Rows, counter: UInt32
    ) -> (r: SIMD4<UInt32>, s: SIMD4<UInt32>, blocks: InlineArray<16, SIMD4<UInt32>>) {
        var p = Pair(rows, counter: counter), q = Pair(rows, counter: counter &+ 2)
        let c = constants
        var x0 = c.0, x1 = c.1, x2 = c.2, x3 = c.3, x4 = key[0], x5 = key[1], x6 = key[2], x7 = key[3]
        var x8 = key[4], x9 = key[5], x10 = key[6], x11 = key[7], x12: UInt32 = 0, x13 = nonce.0, x14 = nonce.1, x15 = nonce.2
        for _ in 0..<10 {
            columns(&p, &q)
            quarterRounds(&x0, &x1, &x2, &x3, &x4, &x5, &x6, &x7, &x8, &x9, &x10, &x11, &x12, &x13, &x14, &x15)
            diagonals(&p, &q)
            quarterRounds(&x0, &x1, &x2, &x3, &x5, &x6, &x7, &x4, &x10, &x11, &x8, &x9, &x15, &x12, &x13, &x14)
        }
        return (
            SIMD4(x0, x1, x2, x3) &+ rows.constants, SIMD4(x4, x5, x6, x7) &+ rows.keyLow, InlineArray(p, q, rows, counter: counter)
        )
    }

    /// The first pass of a message of `count` bytes: the Poly1305 key, the keystream's start as the bytes of `blocks` from chunk `first` on, `start`
    /// of them, and the counter of the next block.
    @inline(__always)
    static func firstPass(_ key: InlineArray<8, UInt32>, _ nonce: (UInt32, UInt32, UInt32), _ rows: Rows, count: Int) -> FirstPass {
        // 193 to 256 bytes past a multiple of 256: one pass fewer with the key's block apart.
        if (count &- 1) & 255 >= 192 {
            let (r, s, blocks) = keyAndFourBlocks(key, nonce, rows, counter: 1)
            return FirstPass(mac: Poly1305(r: r, s: s), blocks: blocks, first: 0)
        }
        let blocks = fourBlocks(rows, counter: 0)
        return FirstPass(mac: Poly1305(r: blocks[0], s: blocks[1]), blocks: blocks, first: 4)
    }

    /// What ``firstPass(_:_:_:count:)`` made.
    struct FirstPass {
        var mac: Poly1305
        var blocks: InlineArray<16, SIMD4<UInt32>>
        /// The first chunk of `blocks` that's the message's: 4 where block 0 is among them.
        var first: Int

        /// The message's bytes these blocks are for: 192 or 256.
        var byteCount: Int { 256 &- 16 &* first }
        /// The block after them.
        var nextCounter: UInt32 { first == 0 ? 5 : 4 }
    }

    /// ``fourBlocks(_:counter:)`` with `mac` beside its rounds: up to 20 whole blocks of `data`, from `position` on, which is moved past them.
    /// Poly1305 is scalar, ChaCha20 vector: they need different units of the core.
    @inline(__always)
    static func rounds(
        _ rows: Rows, counter: UInt32, authenticating data: RawSpan, from position: inout Int, to end: Int, mac: inout Poly1305
    ) -> (Pair, Pair) {
        precondition(position >= 0 && position <= end && end <= data.byteCount, "Poly1305 past the message")
        var p = Pair(rows, counter: counter), q = Pair(rows, counter: counter &+ 2)
        var h0 = mac.h0, h1 = mac.h1, h2 = mac.h2
        let r0 = mac.r0, r1 = mac.r1, s1 = mac.s1
        var place = position
        // Two loops without a test inside: with one, LLVM entered the loop in its middle and moved most of the state to other
        // registers every time around.
        let stitched = min((end &- place) &>> 5, 10)
        for _ in 0..<stitched {
            columns(&p, &q)
            // Unsafe (both blocks): unchecked loads. Safe: the loop's 32 bytes a turn from `position` are before `end`, which is within
            // `data`.
            Poly1305.absorb(unsafe data.word(at: place), unsafe data.word(at: place &+ 8), into: &h0, &h1, &h2, r0: r0, r1: r1, s1: s1)
            diagonals(&p, &q)
            Poly1305.absorb(unsafe data.word(at: place &+ 16), unsafe data.word(at: place &+ 24), into: &h0, &h1, &h2, r0: r0, r1: r1, s1: s1)
            place &+= 32
        }
        for _ in stitched..<10 {
            columns(&p, &q)
            diagonals(&p, &q)
        }
        position = place
        mac.h0 = h0
        mac.h1 = h1
        mac.h2 = h2
        return (p, q)
    }

    /// XORs `message` from `offset` on with four blocks' keystream, or as many bytes as are left.
    @inline(__always)
    static func xor(_ message: inout MutableRawSpan, at offset: Int, _ p: Pair, _ q: Pair, _ rows: Rows, counter: UInt32) {
        if message.byteCount &- offset >= 256 {
            eachChunk(of: p, rows, counter: counter) { index, keystream in xor16(&message, offset &+ 16 &* index, keystream) }
            eachChunk(of: q, rows, counter: counter &+ 2) { index, keystream in xor16(&message, offset &+ 128 &+ 16 &* index, keystream) }
        } else {
            xorChunks(&message, from: offset, count: message.byteCount &- offset, InlineArray(p, q, rows, counter: counter), first: 0)
        }
    }

    /// Encrypts or decrypts `message` from `offset` on, with the keystream from block `counter`, and adds the ciphertext from `authenticated`
    /// (at most `offset`) on to `mac`, its last partial block padded.
    ///
    /// Sealing authenticates what earlier batches encrypted; opening what later ones will decrypt, and at least what this one does.
    /// - Parameter sealing: A constant at each call.
    @inline(__always)
    static func pairs(
        _ message: inout MutableRawSpan, from start: Int, authenticated from: Int, _ rows: Rows, counter first: UInt32, mac: inout Poly1305,
        sealing: Bool
    ) {
        let count = message.byteCount
        var offset = start, authenticated = from, counter = first
        while offset < count {
            let (p, q) = rounds(
                rows, counter: counter, authenticating: message.bytes, from: &authenticated, to: sealing ? offset : count, mac: &mac
            )
            if !sealing {
                let end = min(offset &+ 256, count)
                if authenticated < end {
                    mac.blocks(message.bytes.extracting(authenticated..<end))
                    authenticated = end
                }
            }
            xor(&message, at: offset, p, q, rows, counter: counter)
            offset &+= 256
            counter &+= 4
        }
        if authenticated < count { mac.blocks(message.bytes.extracting(authenticated...)) }
    }
}

extension InlineArray where Element == SIMD4<UInt32>, count == 16 {
    /// Two pairs' keystream, in the order of its bytes.
    @inline(__always)
    init(_ p: ChaCha20.Pair, _ q: ChaCha20.Pair, _ rows: ChaCha20.Rows, counter: UInt32) {
        var blocks = InlineArray(repeating: .zero)
        ChaCha20.eachChunk(of: p, rows, counter: counter) { index, keystream in blocks[index] = keystream }
        ChaCha20.eachChunk(of: q, rows, counter: counter &+ 2) { index, keystream in blocks[8 &+ index] = keystream }
        self = blocks
    }
}

extension RawSpan {
    /// The little-endian word at `offset`, unchecked.
    @unsafe @inline(__always)
    func word(at offset: Int) -> UInt64 {
        UInt64(littleEndian: unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt64.self))
    }
}
#endif
