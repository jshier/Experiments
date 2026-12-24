import Bytes

// ML-KEM's hashing (FIPS 203, 4.1) and what it samples from it: the public matrix by rejection from SHAKE128 (algorithm 7), and small
// noise by counting bits of SHAKE256 (algorithm 8).
//
// Most of ML-KEM's time is Keccak's, so everything here is laid out in pairs of states, permuted together on ARM's SHA-3
// instructions in the time of one (Keccak.swift). The matrix is public: its sampling branches and looks up tables. The noise
// is secret: straight lines.

/// Two Keccak states side by side.
struct MLKEMHashPair {
    var words = InlineArray<25, SIMD2<UInt64>>(repeating: SIMD2())

    init() {}

    /// Two short messages that share their first 32 bytes, each a `seed` and then what's in `ends` (with the domain's padding byte),
    /// in blocks of `rate` 64-bit words.
    @inline(__always)
    init(seed: SIMD4<UInt64>, ends: SIMD2<UInt64>, rate: Int) {
        for index in 0..<4 {
            words[index] = SIMD2(repeating: seed[index])
        }
        words[4] = ends
        words[rate &- 1] ^= SIMD2(repeating: 1 &<< 63)
    }

    /// The same with the seed read from two vectors: a secret one, which stays in memory that's cleared.
    @inline(__always)
    init(secretSeed seed: MLKEMVectors, ends: SIMD2<UInt64>, rate: Int) {
        for index in 0..<2 {
            let vector = bitCast(seed[index], to: SIMD2<UInt64>.self)
            words[2 &* index] = SIMD2(repeating: vector[0])
            words[2 &* index &+ 1] = SIMD2(repeating: vector[1])
        }
        words[4] = ends
        words[rate &- 1] ^= SIMD2(repeating: 1 &<< 63)
    }

    /// Keccak-f[1600] on both.
    @inline(__always)
    mutating func permute() { Keccak.permute(&words) }

    /// Calls `body` with a view of the words: a copy of them all was made for each one read otherwise.
    @inline(__always)
    mutating func withMemory(_ body: (MLKEMMemory) -> Void) {
        var span = words.mutableSpan
        // Unsafe: the view covers the 25 words, vectors of 16 bytes, and is used only within the closure.
        span.withUnsafeMutableBytes { unsafe body(MLKEMMemory(base: $0.baseAddress!, count: 25)) }
    }

    /// The first four words of one side.
    @inline(__always)
    func digest(_ side: Int) -> SIMD4<UInt64> { SIMD4(words[0][side], words[1][side], words[2][side], words[3][side]) }

    /// The same, written as two vectors.
    @inline(__always)
    func digest(_ side: Int, into output: MLKEMMemory) {
        for index in 0..<4 {
            output.setWord(index, words[index][side])
        }
    }

    mutating func clear() {
        var span = words.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        secureZero(&raw)
    }
}

/// A message on its way into one side of a pair of states: SHA3-256's and SHAKE256's 136-byte blocks.
struct MLKEMAbsorber {
    let side: Int
    var offset = 0
    /// Whether the padding is in.
    var isDone = false

    init(side: Int) {
        self.side = side
    }

    /// Adds the next whole block of `message` to `pair`, for the permutation to come; or its last, padded after `domain`.
    @inline(__always)
    mutating func absorb(_ message: RawSpan, domain: UInt64, into pair: inout MLKEMHashPair) {
        let rest = (message.byteCount &- offset) / 8
        let count = min(rest, 17)
        for index in 0..<count {
            pair.words[index][side] ^= UInt64(littleEndian: message.load(fromByteOffset: offset &+ 8 &* index, as: UInt64.self))
        }
        offset &+= 8 &* count
        guard rest < 17 else { return }
        pair.words[rest][side] ^= domain
        pair.words[16][side] ^= 1 &<< 63
        isDone = true
    }
}

extension MLKEMAbsorber {
    /// Hashes the rest of `message`, side 0 idle or whatever it was, and leaves the digest.
    mutating func finish(_ message: RawSpan, domain: UInt64, into pair: inout MLKEMHashPair) {
        while !isDone {
            absorb(message, domain: domain, into: &pair)
            pair.permute()
        }
    }
}

package enum MLKEMSampling {
    /// SHAKE128's rate in 64-bit words, and SHAKE256's.
    static var matrixRate: Int { 21 }
    static var noiseRate: Int { 17 }

    /// SHA3-512 of 64 bytes, G (FIPS 203, 4.5), from four vectors to four. Secrets on both sides: they go from memory to memory, and what the
    /// hash worked in is cleared.
    @inline(never)
    static func expand(_ message: MLKEMVectors, into output: MLKEMMemory) {
        var pair = MLKEMHashPair()
        for index in 0..<8 {
            pair.words[index][0] = message.word(index)
        }
        pair.words[8][0] = 0x06 | 1 &<< 63
        finishExpanding(&pair, into: output)
    }

    /// The same of 32 bytes and one.
    @inline(never)
    static func expand(_ message: MLKEMVectors, _ byte: UInt8, into output: MLKEMMemory) {
        var pair = MLKEMHashPair()
        for index in 0..<4 {
            pair.words[index][0] = message.word(index)
        }
        pair.words[4][0] = 0x0600 | UInt64(byte)
        pair.words[8][0] = 1 &<< 63
        finishExpanding(&pair, into: output)
    }

    @inline(__always)
    private static func finishExpanding(_ pair: inout MLKEMHashPair, into output: MLKEMMemory) {
        pair.permute()
        for index in 0..<8 {
            output.setWord(index, pair.words[index][0])
        }
        pair.clear()
    }

    // MARK: - Noise

    /// The noise of one side's SHAKE256 output, 128 bytes: each four bits' first two counted, less the other two (η = 2).
    @inline(__always)
    private static func noise(_ words: MLKEMMemory, _ side: Int, into output: MLKEMMemory) {
        // −2...2 for each value of four bits: read from a register, whatever they are.
        let differences = bitCast(SIMD16<Int8>(0, 1, 1, 2, -1, 0, 0, 1, -1, 0, 0, 1, -2, -1, -1, 0), to: SIMD16<UInt8>.self)
        for index in 0..<8 {
            let a = words[2 &* index], b = words[2 &* index &+ 1]
            let bytes = bitCast(side == 0 ? a.lowHalves(b) : a.highHalves(b), to: SIMD16<UInt8>.self)
            let low = mlkemLookup(differences, bytes & SIMD16(repeating: 15))
            let high = mlkemLookup(differences, bytes &>> SIMD16(repeating: 4))
            let first = bitCast(mlkemZipLow(low, high), to: SIMD16<Int8>.self), second = bitCast(mlkemZipHigh(low, high), to: SIMD16<Int8>.self)
            output[4 &* index] = MLKEMLanes(truncatingIfNeeded: first.lowHalf)
            output[4 &* index &+ 1] = MLKEMLanes(truncatingIfNeeded: first.highHalf)
            output[4 &* index &+ 2] = MLKEMLanes(truncatingIfNeeded: second.lowHalf)
            output[4 &* index &+ 3] = MLKEMLanes(truncatingIfNeeded: second.highHalf)
        }
    }

    /// Two polynomials of noise: PRF(`seed`, `first`) and PRF(`seed`, `first` + 1), and the centered binomial of each.
    @inline(never)
    static func noisePair(_ seed: MLKEMVectors, _ first: UInt64, into output: MLKEMMemory) {
        var pair = MLKEMHashPair(secretSeed: seed, ends: SIMD2(first, first &+ 1) | SIMD2(repeating: 0x1F00), rate: noiseRate)
        pair.permute()
        pair.withMemory { words in
            noise(words, 0, into: output.polynomial(0))
            noise(words, 1, into: output.polynomial(1))
        }
        pair.clear()
    }

    /// One polynomial of noise, and beside it whatever is on side 1 of `pair` permuted.
    @inline(never)
    static func noise(_ seed: MLKEMVectors, _ number: UInt64, into output: MLKEMMemory, beside pair: inout MLKEMHashPair) {
        for index in 0..<4 {
            pair.words[index][0] = seed.word(index)
        }
        pair.words[4][0] = number | 0x1F00
        for index in 5..<25 {
            pair.words[index][0] = index == noiseRate &- 1 ? 1 &<< 63 : 0
        }
        pair.permute()
        pair.withMemory { noise($0, 0, into: output) }
    }

    // MARK: - The matrix

    /// What's read of the matrix's SHAKE128 output before looking whether it was enough: three blocks give 273 of the 256 coefficients on
    /// average, and too few about once in a hundred.
    private static var firstBlocks: Int { 3 }

    /// Squeezed bytes, and what a vector reads past them.
    private typealias Squeezed = InlineArray<33, MLKEMLanes>

    /// Copies the next 168 bytes of output of side 0 to `first`, and of side 1 to `second`. (Eight more are written over.)
    @inline(__always)
    private static func squeeze(_ pair: inout MLKEMHashPair, into first: MLKEMMemory, _ second: MLKEMMemory?, block: Int) {
        pair.withMemory { words in
            for index in 0..<11 {
                let a = words[2 &* index], b = words[2 &* index &+ 1]
                first.storeUnaligned(a.lowHalves(b), atLane: 84 &* block &+ 8 &* index)
                second?.storeUnaligned(a.highHalves(b), atLane: 84 &* block &+ 8 &* index)
            }
        }
    }

    /// The next eight 12-bit numbers of `bytes`, those below q first, and how many they are.
    @inline(__always)
    private static func candidates(_ bytes: MLKEMMemory, at offset: Int, _ compaction: UnsafeBufferPointer<UInt64>) -> (kept: MLKEMLanes, count: Int) {
        let values = MLKEMRing.unpacked12(bitCast(bytes.loadUnaligned(atLane: offset &>> 1), to: SIMD16<UInt8>.self))
        // −1 in the lanes below q: their numbers' bits, and how many.
        let lanes = MLKEMLanes(truncatingIfNeeded: values)
        let isKept = MLKEMLanes.modulus.isGreater(than: lanes)
        // Unsafe: a sum of eight different bits indexes a table of 256 elements.
        let places = unsafe compaction[Int((isKept & MLKEMLanes(1, 2, 4, 8, 16, 32, 64, 128)).sum)]
        // Each place is a lane's first byte: its second beside it.
        let low = bitCast(SIMD2(repeating: places), to: SIMD16<UInt8>.self)
        let indices = mlkemZipLow(low, low &+ SIMD16(repeating: 1))
        let packed = bitCast(mlkemLookup(bitCast(lanes, to: SIMD16<UInt8>.self), indices), to: MLKEMLanes.self)
        return (packed, 0 &- Int(Int16(bitPattern: isKept.sum)))
    }

    /// Appends the 12-bit numbers below q among `byteCount` bytes (a multiple of 12, with 4 more behind them) to a polynomial that has
    /// `count` coefficients, up to 256, and returns how many it has then.
    @inline(never)
    static func reject(_ bytes: MLKEMMemory, byteCount: Int, into output: MLKEMMemory, count: Int) -> Int {
        var count = count, offset = 0
        // Unsafe: the table's elements are read only within the closure.
        return mlkemCompaction.withUnsafeBufferPointer { compaction in
            while offset < byteCount, count <= 248 {
                let next = unsafe candidates(bytes, at: offset, compaction)
                // (Past the kept ones, zeros the next round writes over.)
                output.storeUnaligned(next.kept, atLane: count)
                count &+= next.count
                offset &+= 12
            }
            while offset < byteCount, count < 256 {
                let next = unsafe candidates(bytes, at: offset, compaction)
                for lane in 0..<min(next.count, 256 &- count) {
                    output.setLane(count &+ lane, next.kept[lane])
                }
                count &+= next.count
                offset &+= 12
            }
            return min(count, 256)
        }
    }

    /// Two entries of the matrix (FIPS 203, algorithm 7): SHAKE128 of `seed` and each of `ends`' two bytes, by rejection.
    @inline(never)
    package static func matrixPair(_ seed: SIMD4<UInt64>, _ ends: SIMD2<UInt64>, into first: MLKEMMemory, _ second: MLKEMMemory) {
        var pair = MLKEMHashPair(seed: seed, ends: ends | SIMD2(repeating: 0x1F0000), rate: matrixRate)
        var a = Squeezed(repeating: MLKEMLanes()), b = Squeezed(repeating: MLKEMLanes())
        withMLKEMMemory(&a) { a in
            withMLKEMMemory(&b) { b in
                for block in 0..<firstBlocks {
                    pair.permute()
                    squeeze(&pair, into: a, b, block: block)
                }
                var aCount = reject(a, byteCount: 168 &* firstBlocks, into: first, count: 0)
                var bCount = reject(b, byteCount: 168 &* firstBlocks, into: second, count: 0)
                while aCount < 256 || bCount < 256 {
                    pair.permute()
                    squeeze(&pair, into: a, b, block: 0)
                    aCount = reject(a, byteCount: 168, into: first, count: aCount)
                    bCount = reject(b, byteCount: 168, into: second, count: bCount)
                }
            }
        }
    }

    /// One entry of the matrix, on side 0 of `pair`, while side 1 hashes `message` (SHA3-256), a block a permutation, as far as its
    /// first `available` bytes go. (`byteCount` when they're all there: then `absorber.isDone` may be true, and the digest on side 1.)
    @inline(never)
    static func matrixEntry(
        _ seed: SIMD4<UInt64>, _ end: UInt64, into output: MLKEMMemory,
        beside pair: inout MLKEMHashPair, hashing message: RawSpan, available: Int, _ absorber: inout MLKEMAbsorber
    ) {
        for index in 0..<25 {
            pair.words[index][0] = index < 4 ? seed[index] : index == 4 ? end | 0x1F0000 : index == matrixRate &- 1 ? 1 &<< 63 : 0
        }
        var squeezed = Squeezed(repeating: MLKEMLanes())
        var count = 0, blocks = 0
        while count < 256 {
            // With nothing to hash, side 1 has to stay as it is: the entry goes on alone.
            if absorber.isDone || (available < message.byteCount && absorber.offset &+ 136 > available) {
                var alone = pair
                alone.permute()
                for index in 0..<25 {
                    pair.words[index][0] = alone.words[index][0]
                }
            } else {
                absorber.absorb(message, domain: 0x06, into: &pair)
                pair.permute()
            }
            withMLKEMMemory(&squeezed) { bytes in
                squeeze(&pair, into: bytes, nil, block: blocks < firstBlocks ? blocks : 0)
                blocks &+= 1
                if blocks == firstBlocks {
                    count = reject(bytes, byteCount: 168 &* firstBlocks, into: output, count: 0)
                } else if blocks > firstBlocks {
                    count = reject(bytes, byteCount: 168, into: output, count: count)
                }
            }
        }
    }
}
