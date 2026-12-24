import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Crypto
import Dispatch
import Foundation
import Testing

// ML-KEM: C2SP/CCTV's accumulated vectors (as Go's crypto/mlkem has them for the final FIPS 203), whose inputs and digest come from a SHAKE128 written out here;
// NIST's ACVP vectors and Wycheproof's where they've been fetched; CryptoKit both ways; and the compressions against their definition for every
// coefficient they may be given.

/// SHAKE128 as FIPS 202 describes it, a bit's position at a time: slow, and nothing of BytesCrypto's.
struct ReferenceSHAKE128 {
    private var state = [UInt64](repeating: 0, count: 25)
    private var position = 0
    private var isSqueezing = false

    private mutating func permute() {
        var register: UInt8 = 1
        for _ in 0..<24 {
            let parity = (0..<5).map { x in (0..<5).reduce(0) { $0 ^ state[x + 5 * $1] } }
            for x in 0..<5 {
                for y in 0..<5 {
                    state[x + 5 * y] ^= parity[(x + 4) % 5] ^ rotated(parity[(x + 1) % 5], 1)
                }
            }
            var x = 1, y = 0, current = state[1]
            for step in 0..<24 {
                (x, y) = (y, (2 * x + 3 * y) % 5)
                (current, state[x + 5 * y]) = (state[x + 5 * y], rotated(current, (step + 1) * (step + 2) / 2 % 64))
            }
            for y in 0..<5 {
                let row = (0..<5).map { state[$0 + 5 * y] }
                for x in 0..<5 {
                    state[x + 5 * y] = row[x] ^ (~row[(x + 1) % 5] & row[(x + 2) % 5])
                }
            }
            for bit in 0..<7 {
                if register & 1 == 1 { state[0] ^= 1 << UInt64((1 << bit) - 1) }
                register = register << 1 ^ (register >> 7) * 0x71
            }
        }
    }

    private func rotated(_ word: UInt64, _ count: Int) -> UInt64 { count == 0 ? word : word << UInt64(count) | word >> UInt64(64 - count) }

    mutating func write(_ bytes: some Sequence<UInt8>) {
        for byte in bytes {
            state[position / 8] ^= UInt64(byte) << UInt64(8 * (position % 8))
            position += 1
            if position == 168 { (position, _) = (0, permute()) }
        }
    }

    mutating func read(_ count: Int) -> [UInt8] {
        if !isSqueezing {
            state[position / 8] ^= 0x1F << UInt64(8 * (position % 8))
            state[20] ^= 1 << 63
            permute()
            (position, isSqueezing) = (0, true)
        }
        return (0..<count).map { _ in
            if position == 168 { (position, _) = (0, permute()) }
            defer { position += 1 }
            return UInt8(truncatingIfNeeded: state[position / 8] >> UInt64(8 * (position % 8)))
        }
    }
}

private func words(_ bytes: [UInt8]) -> SIMD4<UInt64> { bytes.withUnsafeBytes { $0.loadUnaligned(as: SIMD4<UInt64>.self) } }
private func key(seed: [UInt8]) throws(BytesError) -> BytesCrypto.MLKEM768.PrivateKey { try BytesCrypto.MLKEM768.PrivateKey(seedRepresentation: seed.span.bytes) }
private func key(expanded: [UInt8]) throws(BytesError) -> BytesCrypto.MLKEM768.PrivateKey { try BytesCrypto.MLKEM768.PrivateKey(expandedRepresentation: expanded.span.bytes) }
private func publicKey(_ bytes: [UInt8]) throws(BytesError) -> BytesCrypto.MLKEM768.PublicKey { try BytesCrypto.MLKEM768.PublicKey(rawRepresentation: bytes.span.bytes) }
private func expanded(_ key: BytesCrypto.MLKEM768.PrivateKey) -> [UInt8] { key.withExpandedRepresentation { [UInt8](copying: $0) } }

@Suite struct MLKEMTests {
    /// CCTV's accumulated test: keys, ciphertexts, secrets, and the secrets of random ciphertexts, hashed together.
    static func accumulated(_ count: Int) throws -> [UInt8] {
        var source = ReferenceSHAKE128(), sink = ReferenceSHAKE128()
        for _ in 0..<count {
            let privateKey = try key(seed: source.read(64))
            sink.write(privateKey.publicKey.rawRepresentation)
            let (ciphertext, secret) = privateKey.publicKey.encapsulate(message: words(source.read(32)))
            sink.write(ciphertext.array)
            sink.write(secret.array)
            #expect(try privateKey.decapsulate(ciphertext.span.bytes).array == secret.array)
            try sink.write(privateKey.decapsulate(source.read(1088).span.bytes).array)
        }
        return sink.read(32)
    }

    @Test func referenceHash() {
        // FIPS 202's empty message, as CCTV quotes it.
        var hash = ReferenceSHAKE128()
        #expect(hash.read(16) == hex("7f9c2ba4e88f827d616045507605853e"))
    }

    @Test func accumulatedVectors() throws {
        #expect(try Self.accumulated(100) == hex("1114b1b6699ed191734fa339376afa7e285c9e6acf6ff0177d346696ce564415"))
    }

    /// A key's two forms are the same key, and what they came from.
    @Test func representations() throws {
        let seed = [UInt8](0..<64)
        let made = try key(seed: seed)
        #expect(made.withSeedRepresentation { [UInt8](copying: $0) } == seed)
        let long = expanded(made)
        let read = try key(expanded: long)
        #expect(read.withSeedRepresentation { $0.byteCount } == nil)
        #expect(expanded(read) == long)
        #expect(read.publicKey == made.publicKey)
        let (ciphertext, secret) = made.publicKey.encapsulate()
        #expect(try read.decapsulate(ciphertext.span.bytes).array == secret.array)
        #expect(try publicKey(made.publicKey.rawRepresentation) == made.publicKey)
    }

    @Test func randomKeysAndSecretsDiffer() throws {
        let a = BytesCrypto.MLKEM768.PrivateKey(), b = BytesCrypto.MLKEM768.PrivateKey()
        #expect(a.publicKey != b.publicKey)
        let first = a.publicKey.encapsulate(), second = a.publicKey.encapsulate()
        #expect(first.sharedSecret.array != second.sharedSecret.array)
        #expect(try a.decapsulate(first.ciphertext.span.bytes).array == first.sharedSecret.array)
    }

    @Test func wrongLengths() throws {
        let privateKey = try key(seed: [UInt8](0..<64))
        for count in [0, 1, 32, 63, 65, 1087, 1089, 1183, 1185, 2399, 2401] {
            let bytes = [UInt8](repeating: 0, count: count)
            #expect(throws: BytesError.invalidValue) { _ = try key(seed: bytes) }
            #expect(throws: BytesError.invalidValue) { _ = try key(expanded: bytes) }
            #expect(throws: BytesError.invalidValue) { _ = try publicKey(bytes) }
            #expect(throws: BytesError.invalidValue) { _ = try privateKey.decapsulate(bytes.span.bytes) }
        }
    }

    /// Every coefficient of a public key and of a private one at q − 1, q, and 4095.
    @Test func coefficientsPastTheModulus() throws {
        let long = try expanded(key(seed: [UInt8](0..<64)))
        let short = Array(long[1152..<2336])
        /// `bytes` with coefficient `index` of the vector at its start replaced.
        func replacing(_ index: Int, in bytes: [UInt8], by value: Int) -> [UInt8] {
            var bytes = bytes
            let at = index / 2 * 3
            if index % 2 == 0 {
                bytes[at] = UInt8(value & 0xFF)
                bytes[at + 1] = bytes[at + 1] & 0xF0 | UInt8(value >> 8)
            } else {
                bytes[at + 1] = bytes[at + 1] & 0x0F | UInt8(value & 0xF) << 4
                bytes[at + 2] = UInt8(value >> 4)
            }
            return bytes
        }
        for index in 0..<768 {
            #expect(throws: Never.self) { _ = try publicKey(replacing(index, in: short, by: 3328)) }
            for value in [3329, 4095] {
                #expect(throws: BytesError.invalidValue) { _ = try publicKey(replacing(index, in: short, by: value)) }
            }
        }
        for index in stride(from: 0, to: 768, by: 5) {
            #expect(throws: Never.self) { _ = try key(expanded: replacing(index, in: long, by: 3328)) }
            #expect(throws: BytesError.invalidValue) { _ = try key(expanded: replacing(index, in: long, by: 3329)) }
        }
        // The hash of the public key, and the public key under it.
        for index in [1152, 2335, 2336, 2367] {
            var damaged = long
            damaged[index] ^= 1
            #expect(throws: BytesError.invalidValue) { _ = try key(expanded: damaged) }
        }
    }

    /// One key used by several threads at once, which only read it: `swift test --sanitize=thread` reports any that doesn't.
    @Test(.timeLimit(.minutes(1))) func oneKeyOnManyThreads() throws {
        let privateKey = try key(seed: [UInt8](0..<64))
        let long = expanded(privateKey)
        let (ciphertext, secret) = privateKey.publicKey.encapsulate(message: SIMD4(1, 2, 3, 4))
        let ciphertextBytes = ciphertext.array, secretBytes = secret.array
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<20 {
                #expect((try? privateKey.decapsulate(ciphertextBytes.span.bytes).array) == secretBytes)
                #expect(expanded(privateKey) == long)
                #expect(privateKey.withSeedRepresentation { [UInt8](copying: $0) } == [UInt8](0..<64))
            }
        }
    }

    /// A ciphertext with any byte changed gives another secret, and always the same; CryptoKit's too.
    @Test func implicitRejection() throws {
        let seed = [UInt8](0..<64)
        let privateKey = try key(seed: seed)
        let theirs = try Crypto.MLKEM768.PrivateKey(seedRepresentation: Data(seed), publicKey: nil)
        let (ciphertext, secret) = privateKey.publicKey.encapsulate()
        for index in 0..<1088 {
            var damaged = ciphertext.array
            damaged[index] ^= 1 << UInt8(index % 8)
            let rejected = try privateKey.decapsulate(damaged.span.bytes).array
            #expect(rejected != secret.array)
            if index % 16 == 0 {
                #expect(try theirs.decapsulate(Data(damaged)).withUnsafeBytes { Array($0) } == rejected)
            }
        }
    }

    /// Keys, ciphertexts, and secrets between BytesCrypto and CryptoKit (or BoringSSL), both ways.
    static func compareWithReference(_ count: Int, seed: UInt64) throws {
        var random = SplitMix64(seed: seed)
        for _ in 0..<count {
            let seed = (0..<64).map { _ in UInt8.random(in: 0...255, using: &random) }
            let ours = try key(seed: seed), theirs = try Crypto.MLKEM768.PrivateKey(seedRepresentation: Data(seed), publicKey: nil)
            #expect(Data(ours.publicKey.rawRepresentation) == theirs.publicKey.rawRepresentation)
            let theirResult = try theirs.publicKey.encapsulate()
            #expect(try ours.decapsulate([UInt8](theirResult.encapsulated).span.bytes).array == theirResult.sharedSecret.withUnsafeBytes { Array($0) })
            let (ciphertext, secret) = ours.publicKey.encapsulate()
            #expect(try theirs.decapsulate(Data(ciphertext.array)).withUnsafeBytes { Array($0) } == secret.array)
            // Not a ciphertext at all.
            let noise = (0..<1088).map { _ in UInt8.random(in: 0...255, using: &random) }
            #expect(try theirs.decapsulate(Data(noise)).withUnsafeBytes { Array($0) } == ours.decapsulate(noise.span.bytes).array)
        }
    }

    @Test func agreesWithReference() throws { try Self.compareWithReference(50, seed: 768) }

    /// Compress and what's stored, against round(2ᵈx / q) mod 2ᵈ, for every coefficient the algorithms may give them.
    @Test func compression() {
        func expected(_ x: Int, _ bits: Int) -> UInt16 {
            let canonical = ((x % 3329) + 3329) % 3329
            return UInt16(((canonical << (bits + 1)) + 3329) / 6658 & (1 << bits - 1))
        }
        for x in -3331...3331 {
            #expect(MLKEMRing.compressedLarge(MLKEMLanes(repeating: Int16(x))) == SIMD8(repeating: expected(x, 10)), "\(x), 10 bits")
        }
        for x in -6658...6658 {
            for bits in [1, 4] {
                #expect(MLKEMRing.compressedSmall(MLKEMLanes(repeating: Int16(x)), bits: bits) == SIMD8(repeating: expected(x, bits)), "\(x), \(bits) bits")
            }
        }
    }
}

/// The arithmetic a function at a time, against FIPS 203's definitions summed term by term, with inputs as far from 0 as each says they may be.
@Suite struct MLKEMRingTests {
    static let q = 3329
    /// 17 to each power up to 255 (its order is 256).
    static let powers = (0..<256).reduce(into: [Int]()) { powers, _ in powers.append(powers.last.map { $0 * 17 % q } ?? 1) }
    /// The exponent of 17 that pair `index` of a transform is modulo: X² − 17^e (FIPS 203, 4.3).
    static func exponent(_ index: Int) -> Int { 2 * (0..<7).reduce(0) { $0 | (index >> $1 & 1) << (6 - $1) } + 1 }
    static func modulo(_ x: Int) -> Int { (x % q + q) % q }

    /// The transform by its definition: each pair is the polynomial modulo X² − 17^e.
    static func transformed(_ p: [Int]) -> [Int] {
        (0..<256).map { place in
            let step = exponent(place / 2)
            return modulo((0..<128).reduce(0) { $0 + p[2 * $1 + place % 2] * powers[step * $1 % 256] })
        }
    }

    /// Polynomials with every coefficient at `bound` or −`bound`, in patterns that add up in different places, and random ones up to it.
    static func extremes(_ bound: Int) -> [[Int]] {
        var random = SplitMix64(seed: UInt64(bound))
        var all = [[Int](repeating: bound, count: 256), [Int](repeating: -bound, count: 256)]
        for period in [1, 2, 4, 8, 16, 32, 64, 128] {
            all.append((0..<256).map { $0 / period % 2 == 0 ? bound : -bound })
        }
        for _ in 0..<20 {
            all.append((0..<256).map { _ in Bool.random(using: &random) ? bound : -bound })
            all.append((0..<256).map { _ in Int.random(in: -bound...bound, using: &random) })
        }
        // Each pair's terms with the signs that take it furthest.
        for place in stride(from: 0, to: 128, by: 9) {
            all.append((0..<256).map { powers[exponent(place) * ($0 / 2) % 256] > q / 2 ? -bound : bound })
        }
        return all
    }

    static func vectors<let count: Int>(_ polynomials: [[Int]]) -> InlineArray<count, MLKEMLanes> {
        let all = polynomials.flatMap(\.self)
        return InlineArray { index in MLKEMLanes((0..<8).map { Int16(all[8 * index + $0]) }) }
    }

    static func numbers(_ p: InlineArray<32, MLKEMLanes>) -> [Int] { (0..<256).map { Int(p[$0 / 8][$0 % 8]) } }

    @Test func transform() {
        for input in Self.extremes(2 * Self.q) {
            var p: InlineArray<32, MLKEMLanes> = Self.vectors([input])
            withMLKEMMemory(&p) { MLKEMRing.transform($0) }
            let output = Self.numbers(p)
            #expect(output.map(Self.modulo) == Self.transformed(input))
            #expect(output.allSatisfy { abs($0) <= 7 * Self.q / 10 })
        }
    }

    @Test func inverseTransform() {
        for input in Self.extremes(8 * Self.q / 10) {
            var p: InlineArray<32, MLKEMLanes> = Self.vectors([input])
            withMLKEMMemory(&p) { MLKEMRing.inverseTransform($0) }
            let output = Self.numbers(p)
            #expect(Self.transformed(output) == input.map { Self.modulo($0 << 16) })
            #expect(output.allSatisfy { abs($0) < Self.q })
        }
    }

    /// Three products summed, the first factors one after the other as a matrix's row and `stride` apart as its column.
    @Test func product() {
        let lefts = Self.extremes(Self.q), rights = Self.extremes(7 * Self.q / 10)
        for index in lefts.indices {
            // The first is three alike: the furthest from 0 a sum gets.
            let a = index == 0 ? [lefts[0], lefts[0], lefts[0]] : (0..<3).map { lefts[(index + 5 * $0) % lefts.count] }
            let b = index == 0 ? [rights[0], rights[0], rights[0]] : (0..<3).map { rights[(index + 7 * $0) % rights.count] }
            let expected = (0..<256).map { place in
                let zeta = Self.powers[Self.exponent(place / 2) % 256], even = place & ~1, odd = place | 1
                return Self.modulo((0..<3).reduce(0) { sum, term in
                    let a = a[term], b = b[term]
                    return sum + (place == even ? a[even] * b[even] + a[odd] * b[odd] % Self.q * zeta : a[even] * b[odd] + a[odd] * b[even])
                })
            }
            var factors: InlineArray<96, MLKEMLanes> = Self.vectors(b)
            var prepared = InlineArray<144, MLKEMLanes>(repeating: MLKEMLanes())
            withMLKEMMemory(&factors) { factors in
                withMLKEMMemory(&prepared) { prepared in
                    for term in 0..<3 {
                        MLKEMRing.prepare(factors.polynomial(term), into: prepared.part(48 * term, 48))
                    }
                }
            }
            let nothing = [Int](repeating: 0, count: 256)
            for stride in [1, 3] {
                var matrix: InlineArray<224, MLKEMLanes> = Self.vectors((0..<7).map { $0 % stride == 0 && $0 / stride < 3 ? a[$0 / stride] : nothing })
                var sum = InlineArray<32, MLKEMLanes>(repeating: MLKEMLanes())
                withMLKEMMemory(&matrix) { matrix in
                    withMLKEMMemory(&prepared) { prepared in
                        withMLKEMMemory(&sum) { MLKEMRing.product(matrix.vectors, stride: stride, prepared.vectors, into: $0) }
                    }
                }
                let output = Self.numbers(sum)
                #expect(output.map { Self.modulo($0 << 16) } == expected, "\(index), \(stride) apart")
                #expect(output.allSatisfy { abs($0) <= 8 * Self.q / 10 })
            }
        }
    }

    /// The matrix's entries two at a time against FIPS 203's algorithm 7 a number at a time, among them pairs of which only the first, and only
    /// the second, needs more output than is read at once.
    @Test func matrixRefills() {
        /// The entry, and whether 504 bytes were enough for it.
        func sampled(_ seed: [UInt8], _ end: Int) -> (coefficients: [Int], isShort: Bool) {
            var hash = ReferenceSHAKE128()
            hash.write(seed + [UInt8(end & 0xFF), UInt8(end >> 8)])
            var coefficients: [Int] = [], blocks = 0
            while coefficients.count < 256 {
                let bytes = hash.read(168).map(Int.init)
                blocks += 1
                for at in stride(from: 0, to: 168, by: 3) {
                    coefficients += [bytes[at] | (bytes[at + 1] & 0xF) << 8, bytes[at + 1] >> 4 | bytes[at + 2] << 4].filter { $0 < Self.q }
                }
            }
            return (Array(coefficients[..<256]), blocks > 3)
        }
        var firstOnly = 0, secondOnly = 0
        for number in [0, 13, 52, 117, 147, 15165] {
            let seed = [UInt8(number & 0xFF), UInt8(number >> 8)] + [UInt8](repeating: 0, count: 30)
            let first = sampled(seed, 0x0001), second = sampled(seed, 0x0100)
            firstOnly += first.isShort && !second.isShort ? 1 : 0
            secondOnly += !first.isShort && second.isShort ? 1 : 0
            var a = InlineArray<32, MLKEMLanes>(repeating: MLKEMLanes()), b = a
            withMLKEMMemory(&a) { a in withMLKEMMemory(&b) { MLKEMSampling.matrixPair(words(seed), SIMD2(0x0001, 0x0100), into: a, $0) } }
            #expect(Self.numbers(a) == first.coefficients, "\(number)")
            #expect(Self.numbers(b) == second.coefficients, "\(number)")
        }
        #expect(firstOnly > 0 && secondOnly > 0, "\(firstOnly), \(secondOnly)")
    }
}

@Suite(.bulk) struct MLKEMBulkTests {
    @Test func accumulatedVectors() throws {
        #expect(try MLKEMTests.accumulated(10000) == hex("8a518cc63da366322a8e7a818c7a0d63483cb3528d34a4cf42f35d5ad73f22fc"))
    }

    @Test func agreesWithReference() throws { try MLKEMTests.compareWithReference(5000, seed: 1088) }
}

// MARK: - NIST's and Wycheproof's files

/// Whether `Tools/test-data fetch` has made these files.
private func has(_ set: String, _ name: String) -> Bool { (try? TestData.file(set: set, name: name)) != nil }

/// NIST's ACVP sample vectors (usnistgov/ACVP-Server, gen-val/json-files).
@Suite(.enabled(if: has("acvp-ml-kem", "ML-KEM-keyGen-FIPS203-prompt.json"), "needs Tools/test-data fetch acvp-ml-kem"))
struct MLKEMACVPTests {
    struct File: Decodable {
        struct Group: Decodable {
            let tgId: Int
            let parameterSet: String?
            let function: String?
            let tests: [Test]
        }

        struct Test: Decodable {
            let tcId: Int
            let d, z, ek, dk, m, c, k: String?
            let testPassed: Bool?
        }

        let testGroups: [Group]
    }

    /// The questions of a parameter set, each with its answer.
    static func vectors(_ name: String, _ function: String?) throws -> [(prompt: File.Test, answer: File.Test)] {
        func read(_ part: String) throws -> File {
            try JSONDecoder().decode(File.self, from: Data(contentsOf: TestData.file(set: "acvp-ml-kem", name: "ML-KEM-\(name)-FIPS203-\(part).json")))
        }
        let answers = try Dictionary(uniqueKeysWithValues: read("expectedResults").testGroups.flatMap(\.tests).map { ($0.tcId, $0) })
        let groups = try read("prompt").testGroups.filter { $0.parameterSet == "ML-KEM-768" && $0.function == function }
        return try groups.flatMap(\.tests).map { try (prompt: $0, answer: #require(answers[$0.tcId])) }
    }

    @Test func keyGeneration() throws {
        let vectors = try Self.vectors("keyGen", nil)
        #expect(vectors.count == 25)
        for (prompt, answer) in vectors {
            let privateKey = try key(seed: hex(#require(prompt.d)) + hex(#require(prompt.z)))
            #expect(try privateKey.publicKey.rawRepresentation == hex(#require(answer.ek)))
            #expect(try expanded(privateKey) == hex(#require(answer.dk)))
        }
    }

    @Test func encapsulation() throws {
        let vectors = try Self.vectors("encapDecap", "encapsulation")
        #expect(vectors.count == 25)
        for (prompt, answer) in vectors {
            let (ciphertext, secret) = try publicKey(hex(#require(prompt.ek))).encapsulate(message: words(hex(#require(prompt.m))))
            #expect(try ciphertext.array == hex(#require(answer.c)))
            #expect(try secret.array == hex(#require(answer.k)))
        }
    }

    @Test func decapsulation() throws {
        let vectors = try Self.vectors("encapDecap", "decapsulation")
        #expect(vectors.count == 10)
        for (prompt, answer) in vectors {
            #expect(try key(expanded: hex(#require(prompt.dk))).decapsulate(hex(#require(prompt.c)).span.bytes).array == hex(#require(answer.k)))
        }
    }

    @Test func keyChecks() throws {
        let long = try Self.vectors("encapDecap", "decapsulationKeyCheck"), short = try Self.vectors("encapDecap", "encapsulationKeyCheck")
        #expect(long.count == 10 && short.count == 10)
        for (prompt, answer) in long {
            let bytes = try hex(#require(prompt.dk))
            let isValid = (try? key(expanded: bytes)) != nil
            #expect(isValid == answer.testPassed, "\(prompt.tcId)")
        }
        for (prompt, answer) in short {
            let bytes = try hex(#require(prompt.ek))
            let isValid = (try? publicKey(bytes)) != nil
            #expect(isValid == answer.testPassed, "\(prompt.tcId)")
        }
    }
}

@Suite(.enabled(if: has("wycheproof", "mlkem_768_test.json"), "needs mlkem_768_*.json in Tools/test-data's wycheproof"))
struct MLKEMWycheproofTests {
    struct File: Decodable {
        struct Group: Decodable {
            let tests: [Test]
        }

        struct Test: Decodable {
            let tcId: Int
            let seed, ek, dk, m, c, K: String?
            let result: String
        }

        let numberOfTests: Int
        let testGroups: [Group]
    }

    static func tests(_ name: String) throws -> [File.Test] {
        let file = try wycheproof(name, as: File.self)
        let tests = file.testGroups.flatMap(\.tests)
        #expect(tests.count == file.numberOfTests)
        return tests
    }

    /// Runs `body`, which gives false for a wrong answer and throws for what isn't valid, on each test.
    private func check(_ name: String, _ body: (File.Test) throws -> Bool) throws {
        for test in try Self.tests(name) {
            let isRight = (try? body(test)) ?? false
            #expect(isRight == (test.result == "valid"), "\(name) \(test.tcId)")
        }
    }

    @Test func keyGeneration() throws {
        try check("mlkem_768_keygen_seed_test.json") { test in
            let privateKey = try key(seed: hex(test.seed!))
            return privateKey.publicKey.rawRepresentation == hex(test.ek!) && expanded(privateKey) == hex(test.dk!)
        }
    }

    @Test func encapsulation() throws {
        try check("mlkem_768_encaps_test.json") { test in
            let message = hex(test.m!)
            guard message.count == 32 else { throw BytesError.invalidValue }
            let (ciphertext, secret) = try publicKey(hex(test.ek!)).encapsulate(message: words(message))
            return ciphertext.array == hex(test.c!) && secret.array == hex(test.K!)
        }
    }

    @Test func decapsulation() throws {
        try check("mlkem_768_test.json") { try key(seed: hex($0.seed!)).decapsulate(hex($0.c!).span.bytes).array == hex($0.K!) }
        try check("mlkem_768_semi_expanded_decaps_test.json") { try key(expanded: hex($0.dk!)).decapsulate(hex($0.c!).span.bytes).array == hex($0.K!) }
    }
}
