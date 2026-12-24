import Bytes

// ML-KEM-768's algorithms (FIPS 203, 5 to 7) over memory their callers own.
//
// Secrets stay in that memory (`work`, a private key's own vectors), which is cleared after use, and are passed as views of it: the seeds, the
// message, both secrets, and the coins never are values a compiler keeps on the stack. (It may still put one in a register, or spill
// it, for a few instructions: Swift has no way to say otherwise.)

enum MLKEMScheme {
    /// k: the rows and columns of the matrix (FIPS 203, table 2). (dᵤ and dᵥ, 10 and 4, are the packing's.)
    static var rank: Int { 3 }
    /// The public key's packed vector; ρ follows it.
    static var vectorByteCount: Int { 384 &* rank }
    /// A ciphertext's vector, and with its last polynomial the whole.
    static var largeByteCount: Int { 320 &* rank }
    static var ciphertextByteCount: Int { largeByteCount &+ 128 }

    // MARK: - 32 bytes as words

    @inline(__always)
    static func words(_ bytes: RawSpan, at offset: Int) -> SIMD4<UInt64> {
        SIMD4(
            UInt64(littleEndian: bytes.load(fromByteOffset: offset, as: UInt64.self)), UInt64(littleEndian: bytes.load(fromByteOffset: offset &+ 8, as: UInt64.self)),
            UInt64(littleEndian: bytes.load(fromByteOffset: offset &+ 16, as: UInt64.self)), UInt64(littleEndian: bytes.load(fromByteOffset: offset &+ 24, as: UInt64.self))
        )
    }

    @inline(__always)
    static func store(_ words: SIMD4<UInt64>, into bytes: inout MutableRawSpan, at offset: Int) {
        for index in 0..<4 {
            bytes.storeBytes(of: words[index].littleEndian, toByteOffset: offset &+ 8 &* index, as: UInt64.self)
        }
    }

    @inline(__always)
    static func bytes(_ words: SIMD4<UInt64>) -> InlineArray<32, UInt8> { inlineBytes { store(words, into: &$0, at: 0) } }

    /// Fills two vectors from the system's secure generator.
    static func random(into output: MLKEMMemory) {
        var generator = SystemRandomNumberGenerator()
        for index in 0..<4 {
            output.setWord(index, generator.next())
        }
    }

    /// 32 bytes as two vectors.
    static func load(_ bytes: RawSpan, at offset: Int, into output: MLKEMMemory) {
        for index in 0..<4 {
            output.setWord(index, UInt64(littleEndian: bytes.load(fromByteOffset: offset &+ 8 &* index, as: UInt64.self)))
        }
    }

    /// Two vectors as 32 bytes.
    static func store(_ vectors: MLKEMVectors, into bytes: inout MutableRawSpan, at offset: Int) {
        for index in 0..<4 {
            bytes.storeBytes(of: vectors.word(index).littleEndian, toByteOffset: offset &+ 8 &* index, as: UInt64.self)
        }
    }

    static func clear<let count: Int>(_ bytes: inout InlineArray<count, UInt8>) {
        var span = bytes.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        secureZero(&raw)
    }

    // MARK: - Keys

    /// FIPS 203, 7.2: every number of a public key's vector below q.
    static func isValidPublicKey(_ key: RawSpan) -> Bool {
        var scratch = InlineArray<32, MLKEMLanes>(repeating: MLKEMLanes())
        return withMLKEMMemory(&scratch) { scratch in
            var isValid = true
            for index in 0..<rank {
                isValid = MLKEMRing.unpack12(key, at: 384 &* index, into: scratch) && isValid
            }
            return isValid
        }
    }

    /// K-PKE.KeyGen (FIPS 203, algorithm 13) from ρ and σ; returns H of the public key. `work` has room for 2k polynomials and four
    /// vectors, the last of which begin with ρ and σ.
    @inline(__always)
    static func generate<let keyCount: Int>(
        secret: MLKEMMemory, matrix: MLKEMMemory, row: MLKEMMemory, publicKey: inout InlineArray<keyCount, UInt8>, work: MLKEMMemory
    ) -> SIMD4<UInt64> {
        var keySpan = publicKey.mutableSpan
        var key = MutableRawSpan(mutating: &keySpan)
        let seeds = work.vectors.part(64 &* rank, 4), noiseSeed = seeds.part(2, 2)
        let matrixSeed = SIMD4(seeds.word(0), seeds.word(1), seeds.word(2), seeds.word(3))
        // s, then e.
        for index in 0..<rank {
            MLKEMSampling.noisePair(noiseSeed, UInt64(2 &* index), into: work.part(64 &* index, 64))
        }
        for index in 0..<(2 &* rank) {
            MLKEMRing.transform(work.polynomial(index))
        }
        for index in 0..<rank {
            MLKEMRing.prepare(work.polynomial(index), into: secret.part(48 &* index, 48))
        }
        let entries = rank &* rank
        for index in stride(from: 0, to: entries &- 1, by: 2) {
            MLKEMSampling.matrixPair(
                matrixSeed, SIMD2(end(index), end(index &+ 1)), into: matrix.polynomial(index), matrix.polynomial(index &+ 1)
            )
        }
        var pair = MLKEMHashPair()
        var absorber = MLKEMAbsorber(side: 1)
        for index in 0..<rank {
            if index == rank &- 1, entries % 2 == 1 {
                // The last entry has nothing to pair with but the hash of the rows there are.
                MLKEMSampling.matrixEntry(
                    matrixSeed, end(entries &- 1), into: matrix.polynomial(entries &- 1),
                    beside: &pair, hashing: key.bytes, available: 384 &* index, &absorber
                )
            }
            MLKEMRing.product(matrix.vectors.part(32 &* rank &* index, 32 &* rank), stride: 1, secret.vectors, into: row.polynomial(index))
            MLKEMRing.finishRow(row.polynomial(index), adding: work.polynomial(rank &+ index))
            // Four bytes past it are the next row's, or ρ's first.
            MLKEMRing.pack12(row.polynomial(index), into: &key, at: 384 &* index)
        }
        store(matrixSeed, into: &key, at: vectorByteCount)
        absorber.finish(key.bytes, domain: 0x06, into: &pair)
        return pair.digest(1)
    }

    /// What SHAKE128 absorbs after ρ for Â[i, j], entry ki + j: j, then i.
    @inline(__always)
    private static func end(_ entry: Int) -> UInt64 { UInt64(entry % rank | (entry / rank) &<< 8) }

    /// Reads a public key: its vector, its matrix, and its hash.
    @inline(__always)
    private static func expand(_ key: RawSpan, matrix: MLKEMMemory, row: MLKEMMemory) -> SIMD4<UInt64> {
        let entries = rank &* rank
        for index in 0..<rank {
            _ = MLKEMRing.unpack12(key, at: 384 &* index, into: row.polynomial(index)) // Checked when the key was made.
        }
        let seed = words(key, at: vectorByteCount)
        var pair = MLKEMHashPair()
        var absorber = MLKEMAbsorber(side: 1)
        // The hash takes as many permutations as three or four entries: those go beside it, the rest in pairs.
        let first = entries % 2 == 1 ? 3 : 4
        for index in 0..<first {
            MLKEMSampling.matrixEntry(
                seed, end(index), into: matrix.polynomial(index), beside: &pair, hashing: key, available: key.byteCount, &absorber
            )
        }
        for index in stride(from: first, to: entries, by: 2) {
            MLKEMSampling.matrixPair(seed, SIMD2(end(index), end(index &+ 1)), into: matrix.polynomial(index), matrix.polynomial(index &+ 1))
        }
        absorber.finish(key, domain: 0x06, into: &pair)
        return pair.digest(1)
    }

    /// A private key from its packed form (`secretBytes` begins with the secret's vector), if it's one. `work` has room for k polynomials.
    @inline(__always)
    static func load(
        secretBytes: RawSpan, publicKey: RawSpan, hash: SIMD4<UInt64>, secret: MLKEMMemory, matrix: MLKEMMemory, row: MLKEMMemory, work: MLKEMMemory
    ) -> Bool {
        var isValid = isValidPublicKey(publicKey)
        for index in 0..<rank {
            isValid = MLKEMRing.unpack12(secretBytes, at: 384 &* index, into: work.polynomial(index)) && isValid
            MLKEMRing.prepare(work.polynomial(index), into: secret.part(48 &* index, 48))
        }
        return expand(publicKey, matrix: matrix, row: row) == hash && isValid
    }

    /// The secret's vector as FIPS 203 packs it. (Four more bytes are written over.)
    static func packSecret(_ secret: MLKEMVectors, into output: inout MutableRawSpan) {
        var scratch = InlineArray<32, MLKEMLanes>(repeating: MLKEMLanes())
        withMLKEMMemory(&scratch) { scratch in
            for index in 0..<rank {
                MLKEMRing.restore(secret.part(48 &* index, 48), into: scratch)
                for vector in 0..<32 {
                    scratch[vector] = scratch[vector].reduced.nonnegative
                }
                MLKEMRing.pack12(scratch, into: &output, at: 384 &* index)
            }
        }
        secureZero(&scratch)
    }

    // MARK: - Encapsulating and decapsulating

    /// Where `work` has what passes through both algorithms, after the polynomials `encrypt` uses: m and H, which G takes; K and the coins,
    /// which it gives; and what J gives.
    private static var secretsOffset: Int { 432 }

    /// ML-KEM.Encaps (FIPS 203, algorithm 17): the shared secret, and its ciphertext. `work` has room for 5k polynomials; `fill` writes the
    /// message, two vectors.
    @inline(__always)
    static func encapsulate<let cipherCount: Int, let matrixCount: Int, let rowCount: Int, let workCount: Int>(
        _ key: RawSpan, into ciphertext: inout InlineArray<cipherCount, UInt8>, _ sharedSecret: inout MutableRawSpan,
        matrix: inout InlineArray<matrixCount, MLKEMLanes>, row: inout InlineArray<rowCount, MLKEMLanes>, work: inout InlineArray<workCount, MLKEMLanes>,
        message fill: (MLKEMMemory) -> Void
    ) {
        var cipherSpan = ciphertext.mutableSpan
        var output = MutableRawSpan(mutating: &cipherSpan)
        withMLKEMMemory(&matrix) { matrix in
            withMLKEMMemory(&row) { row in
                withMLKEMMemory(&work) { work in
                    let secrets = work.part(secretsOffset, 8), coins = secrets.vectors.part(6, 2)
                    fill(secrets.part(0, 2))
                    secrets.store(expand(key, matrix: matrix, row: row), at: 2)
                    MLKEMSampling.expand(secrets.vectors.part(0, 4), into: secrets.part(4, 4))
                    // Pairs of y, e₁, and e₂, and one more nobody needs.
                    for index in 0...rank {
                        MLKEMSampling.noisePair(coins, UInt64(2 &* index), into: work.part(64 &* index, 64))
                    }
                    encrypt(secrets.vectors.part(0, 2), matrix: matrix.vectors, row: row.vectors, into: &output, work)
                    store(secrets.vectors.part(4, 2), into: &sharedSecret, at: 0)
                }
            }
        }
        secureZero(&work)
    }

    /// K-PKE.Encrypt (FIPS 203, algorithm 14) with y, e₁, and e₂ in `work`'s first 2k + 1 polynomials.
    @inline(__always)
    private static func encrypt(_ message: MLKEMVectors, matrix: MLKEMVectors, row: MLKEMVectors, into output: inout MutableRawSpan, _ work: MLKEMMemory) {
        let noise = work.part(32 &* rank, 32 &* (rank &+ 1))
        let prepared = work.part(64 &* (rank &+ 1), 48 &* rank), sum = work.part(64 &* (rank &+ 1) &+ 48 &* rank, 32)
        for index in 0..<rank {
            MLKEMRing.transform(work.polynomial(index))
            MLKEMRing.prepare(work.polynomial(index), into: prepared.part(48 &* index, 48))
        }
        for index in 0...rank {
            if index < rank {
                // A column: the transposed matrix's row.
                MLKEMRing.product(matrix.part(32 &* index, matrix.count &- 32 &* index), stride: rank, prepared.vectors, into: sum)
            } else {
                MLKEMRing.product(row, stride: 1, prepared.vectors, into: sum)
            }
            MLKEMRing.inverseTransform(sum)
            let error = noise.polynomial(index)
            for vector in 0..<32 {
                sum[vector] = sum[vector] &+ error[vector]
            }
            if index < rank {
                MLKEMRing.packLarge(sum.vectors, into: &output, at: 320 &* index)
            } else {
                MLKEMRing.addMessage(message, to: sum)
                MLKEMRing.packSmall(sum.vectors, into: &output, at: largeByteCount)
            }
        }
    }

    /// ML-KEM.Decaps (FIPS 203, algorithm 18), the shared secret written to `output`. `message` is as long as z and a ciphertext, `again` as a
    /// ciphertext, and `work` has room for 5k polynomials. The key's own vectors, `rejection` (z) among them, are only read.
    @inline(__always)
    static func decapsulate<let messageCount: Int, let cipherCount: Int, let workCount: Int>(
        _ ciphertext: RawSpan, secret: MLKEMVectors, matrix: MLKEMVectors, row: MLKEMVectors, hash: SIMD4<UInt64>, rejection: MLKEMVectors,
        message: inout InlineArray<messageCount, UInt8>, again: inout InlineArray<cipherCount, UInt8>, work: inout InlineArray<workCount, MLKEMLanes>,
        into sharedSecret: inout MutableRawSpan
    ) {
        do {
            var span = message.mutableSpan
            var bytes = MutableRawSpan(mutating: &span)
            store(rejection, into: &bytes, at: 0)
            bytes.copyBytes(from: ciphertext, toByteOffset: 32)
        }
        let hashed = message.span.bytes
        var againSpan = again.mutableSpan
        var output = MutableRawSpan(mutating: &againSpan)
        withMLKEMMemory(&work) { work in
            let secrets = work.part(secretsOffset, 10), coins = secrets.vectors.part(6, 2)
            // K-PKE.Decrypt (algorithm 15): v − sᵀu.
            for index in 0..<rank {
                MLKEMRing.unpackLarge(ciphertext, at: 320 &* index, into: work.polynomial(index))
                MLKEMRing.transform(work.polynomial(index))
            }
            let sum = work.polynomial(rank), last = work.polynomial(rank &+ 1)
            MLKEMRing.product(work.vectors, stride: 1, secret, into: sum)
            MLKEMRing.inverseTransform(sum)
            MLKEMRing.unpackSmall(ciphertext, at: largeByteCount, into: last)
            for vector in 0..<32 {
                sum[vector] = last[vector] &- sum[vector]
            }
            MLKEMRing.readMessage(sum.vectors, into: secrets.part(0, 2))
            secrets.store(hash, at: 2)
            MLKEMSampling.expand(secrets.vectors.part(0, 4), into: secrets.part(4, 4))
            // Encrypted again, its noise sampled beside J's hash of z and the ciphertext, which has more blocks.
            var pair = MLKEMHashPair()
            var absorber = MLKEMAbsorber(side: 1)
            for index in 0...(2 &* rank) {
                absorber.absorb(hashed, domain: 0x1F, into: &pair)
                MLKEMSampling.noise(coins, UInt64(index), into: work.polynomial(index), beside: &pair)
            }
            absorber.finish(hashed, domain: 0x1F, into: &pair)
            pair.digest(1, into: secrets.part(8, 2))
            pair.clear()
            encrypt(secrets.vectors.part(0, 2), matrix: matrix, row: row, into: &output, work)
            select(differenceMask(ciphertext, output.bytes), secrets.vectors.part(8, 2), else: secrets.vectors.part(4, 2), into: &sharedSecret)
        }
    }

    /// All ones if `a` and `b`, two ciphertexts, differ anywhere, else 0: all of both is compared.
    @inline(never)
    private static func differenceMask(_ a: RawSpan, _ b: RawSpan) -> UInt64 {
        precondition(a.byteCount == ciphertextByteCount && b.byteCount == ciphertextByteCount)
        var difference = SIMD4<UInt64>()
        for index in 0..<(ciphertextByteCount / 32) {
            difference |= words(a, at: 32 &* index) ^ words(b, at: 32 &* index)
        }
        return ~zeroMask(difference[0] | difference[1] | difference[2] | difference[3])
    }

    /// Writes `a`'s 32 bytes where `mask` is all ones, `b`'s where it's 0: no branch on which.
    @inline(never)
    private static func select(_ mask: UInt64, _ a: MLKEMVectors, else b: MLKEMVectors, into output: inout MutableRawSpan) {
        for index in 0..<4 {
            let other = b.word(index)
            output.storeBytes(of: (other ^ ((other ^ a.word(index)) & mask)).littleEndian, toByteOffset: 8 &* index, as: UInt64.self)
        }
    }
}
