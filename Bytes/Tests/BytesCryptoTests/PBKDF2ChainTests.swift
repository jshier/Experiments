import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Testing
#if canImport(CommonCrypto)
import CommonCrypto
#endif

// `PBKDF2.Chain`: read at every iteration count, reached in steps of any size, against `deriveKey` and CommonCrypto,
// and RFC 7914's PBKDF2-HMAC-SHA256 vectors through both.

@Suite struct PBKDF2ChainTests {
    static func derive<H: HashFunction>(_ hash: H.Type, _ password: [UInt8], _ salt: [UInt8], _ iterations: Int, _ count: Int) -> [UInt8] {
        var key = [UInt8](repeating: 0, count: count)
        var span = key.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        PBKDF2.deriveKey(H.self, password: password.span.bytes, salt: salt.span.bytes, iterations: iterations, into: &raw)
        return key
    }

    static func value<H: HashFunction>(_ chain: PBKDF2.Chain<H>, count: Int = H.digestByteCount) -> [UInt8] {
        var bytes = [UInt8](repeating: 0xEE, count: count)
        var span = bytes.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        chain.value(into: &raw)
        return bytes
    }

    /// CommonCrypto's PBKDF2-HMAC-SHA256. Where there's no CommonCrypto (Linux), `deriveKey` (RFC 7914's vectors check
    /// it), so the chain is still compared with the one-shot derivation.
    static func reference(_ password: [UInt8], _ salt: [UInt8], _ iterations: Int, _ count: Int) -> [UInt8] {
        #if !canImport(CommonCrypto)
        return derive(SHA256.self, password, salt, iterations, count)
        #else
        var key = [UInt8](repeating: 0, count: count)
        // Unsafe: CommonCrypto's pointers and lengths, each describing an array valid for the call.
        let status = password.withUnsafeBytes { p in salt.withUnsafeBytes { s in key.withUnsafeMutableBytes { k in
            unsafe CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), p.baseAddress?.assumingMemoryBound(to: CChar.self), p.count,
                                        s.baseAddress?.assumingMemoryBound(to: UInt8.self), s.count,
                                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations),
                                        k.baseAddress?.assumingMemoryBound(to: UInt8.self), k.count)
        } } }
        precondition(status == kCCSuccess)
        return key
        #endif
    }

    /// One iteration at a time from 1 to 40, each count's value `deriveKey`'s at that count, SHA-1 and SHA-256.
    @Test func everyCountMatchesDeriveKey() {
        let password = Array("pass phrase".utf8), salt = Array("salty".utf8)
        var sha1 = PBKDF2.Chain<SHA1>(password: password.span.bytes, salt: salt.span.bytes)
        var sha256 = PBKDF2.Chain<SHA256>(password: password.span.bytes, salt: salt.span.bytes)
        for count in 1...40 {
            #expect(sha1.iterationCount == count && sha256.iterationCount == count)
            #expect(Self.value(sha1) == Self.derive(SHA1.self, password, salt, count, 20), "SHA-1, \(count)")
            #expect(Self.value(sha256) == Self.derive(SHA256.self, password, salt, count, 32), "SHA-256, \(count)")
            sha1.iterate(1)
            sha256.iterate(1)
        }
    }

    /// Counts 1, 2, 17, and 1,000 reached in different steps (zero steps among them), and a value's prefix.
    @Test func stepPatterns() {
        let password = Array("password".utf8), salt = Array("salt".utf8)
        let expected = [1, 2, 17, 1000].map { (count: $0, value: Self.derive(SHA256.self, password, salt, $0, 32)) }
        for steps in [[0, 1, 15, 983], [1, 0, 0, 15, 500, 483], [1, 1, 14, 1, 982], [1, 15, 983, 0]] {
            var chain = PBKDF2.Chain<SHA256>(password: password.span.bytes, salt: salt.span.bytes)
            for step in steps {
                chain.iterate(step)
                if let match = expected.first(where: { $0.count == chain.iterationCount }) {
                    #expect(Self.value(chain) == match.value, "\(match.count) by \(steps)")
                    #expect(Self.value(chain, count: 7) == Array(match.value.prefix(7)), "prefix at \(match.count)")
                }
            }
            #expect(chain.iterationCount == 1000)
        }
    }

    /// RAR5's pattern against CommonCrypto: one chain read at N, N + 16, and N + 32; and a key three blocks long, block by
    /// block (indices 1–3), against one call for 96 bytes.
    @Test(arguments: [1, 2, 1000, 4096])
    func matchesCommonCrypto(n: Int) {
        var rng = SplitMix64(seed: UInt64(n))
        let password = rng.bytes(11), salt = rng.bytes(16)
        var chain = PBKDF2.Chain<SHA256>(password: password.span.bytes, salt: salt.span.bytes)
        chain.iterate(n - 1)
        #expect(Self.value(chain) == Self.reference(password, salt, n, 32), "N")
        chain.iterate(16)
        #expect(Self.value(chain) == Self.reference(password, salt, n + 16, 32), "N + 16")
        chain.iterate(16)
        #expect(Self.value(chain) == Self.reference(password, salt, n + 32, 32), "N + 32")

        let long = Self.reference(password, salt, n, 96)
        for block in 1...3 {
            var chain = PBKDF2.Chain<SHA256>(password: password.span.bytes, salt: salt.span.bytes, blockIndex: UInt32(block))
            chain.iterate(n - 1)
            #expect(Self.value(chain) == Array(long[(32 * (block - 1))..<(32 * block)]), "block \(block)")
        }
        #expect(Self.derive(SHA256.self, password, salt, n, 96) == long)
    }

    /// RFC 7914, 11: PBKDF2-HMAC-SHA256, 64 bytes (two blocks), through `deriveKey` and through two chains.
    static func checkRFC7914(_ password: String, _ salt: String, _ iterations: Int, _ expected: String) {
        let password = Array(password.utf8), salt = Array(salt.utf8)
        #expect(derive(SHA256.self, password, salt, iterations, 64) == hex(expected), "deriveKey, \(iterations)")
        let blocks = (1...2).flatMap { block in
            var chain = PBKDF2.Chain<SHA256>(password: password.span.bytes, salt: salt.span.bytes, blockIndex: UInt32(block))
            chain.iterate(iterations - 1)
            return value(chain)
        }
        #expect(blocks == hex(expected), "chains, \(iterations)")
    }

    /// RFC 7914's first vector (its second, 80,000 iterations, is in the bulk run).
    @Test func rfc7914Vector() {
        Self.checkRFC7914("passwd", "salt", 1,
                          "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783")
    }

    /// The chain as RFC 8018 defines it, an HMAC an iteration through the public HMAC API: the reference for SHA-1's and
    /// SHA-256's word loops (and what `iterate` did for every hash before them). Returns T at every count from 1 to
    /// `iterations`.
    static func referenceValues<H: HashFunction>(_: H.Type, _ password: [UInt8], _ salt: [UInt8], blockIndex: UInt32 = 1,
                                                 iterations: Int) -> [[UInt8]] {
        var mac = HMAC<H>(key: password.span.bytes)
        mac.update(salt.span.bytes)
        let index: [UInt8] = [UInt8(blockIndex >> 24), UInt8(truncatingIfNeeded: blockIndex >> 16),
                              UInt8(truncatingIfNeeded: blockIndex >> 8), UInt8(truncatingIfNeeded: blockIndex)]
        mac.update(index.span.bytes)
        var u = mac.finalize()
        var t = u
        var values = [t]
        for _ in 1..<max(iterations, 1) {
            var next = HMAC<H>(key: password.span.bytes)
            next.update(u.span.bytes)
            u = next.finalize()
            for byte in t.indices {
                t[byte] ^= u[byte]
            }
            values.append(t)
        }
        return values
    }

    /// SHA-1's and SHA-256's word loops against the HMAC chain, one iteration at a time from 1 to 65 then to 1,000, for
    /// passwords around a block's length (hashed first past 64 bytes) and salts around the padding's boundaries; SHA-512
    /// (the HMAC path) alongside. `iterate(0)` changes nothing.
    @Test(arguments: [0, 1, 20, 32, 63, 64, 65, 129, 200])
    func wordLoopMatchesHMACChain(passwordLength: Int) {
        var rng = SplitMix64(seed: UInt64(passwordLength) &+ 100)
        let password = rng.bytes(passwordLength)
        for saltLength in [0, 1, 16, 51, 52, 55, 56, 63, 64, 65, 119, 120, 200] {
            let salt = rng.bytes(saltLength)
            Self.checkSteps(SHA1.self, password, salt)
            Self.checkSteps(SHA256.self, password, salt)
        }
        Self.checkSteps(SHA512.self, password, rng.bytes(16))
    }

    /// One chain stepped from 1 to 65 iterations, each count's value and `iterate(0)` checked, then (for the salts of 0 and
    /// 16 bytes, to keep the debug run short) taken to 1,000.
    static func checkSteps<H: HashFunction>(_: H.Type, _ password: [UInt8], _ salt: [UInt8]) {
        let last = salt.count == 0 || salt.count == 16 ? 1000 : 65
        let reference = referenceValues(H.self, password, salt, iterations: last)
        var chain = PBKDF2.Chain<H>(password: password.span.bytes, salt: salt.span.bytes)
        let context = "\(H.self), password \(password.count) B, salt \(salt.count) B"
        for count in 1...65 {
            #expect(value(chain) == reference[count - 1], "\(context), \(count)")
            chain.iterate(0)
            #expect(chain.iterationCount == count && value(chain) == reference[count - 1], "\(context), iterate(0) at \(count)")
            chain.iterate(1)
        }
        guard last > 66 else { return }
        chain.iterate(last - chain.iterationCount)
        #expect(value(chain) == reference[last - 1], "\(context), \(last)")
    }

    /// Every salt length from 0 to 200, at 1, 2, and 3 iterations (the word loop's first and second steps), SHA-1 and
    /// SHA-256, against the HMAC chain; and later blocks of a key (index 2 and 2³² − 1).
    @Test func everySaltLength() {
        var rng = SplitMix64(seed: 77)
        let password = rng.bytes(24), salts = rng.bytes(200)
        for saltLength in 0...200 {
            let salt = Array(salts.prefix(saltLength))
            for blockIndex: UInt32 in saltLength % 50 == 0 ? [1, 2, .max] : [1] {
                let sha1 = Self.referenceValues(SHA1.self, password, salt, blockIndex: blockIndex, iterations: 3)
                let sha256 = Self.referenceValues(SHA256.self, password, salt, blockIndex: blockIndex, iterations: 3)
                var chain1 = PBKDF2.Chain<SHA1>(password: password.span.bytes, salt: salt.span.bytes, blockIndex: blockIndex)
                var chain256 = PBKDF2.Chain<SHA256>(password: password.span.bytes, salt: salt.span.bytes, blockIndex: blockIndex)
                for count in 1...3 {
                    #expect(Self.value(chain1) == sha1[count - 1], "SHA-1, salt \(saltLength) B, block \(blockIndex), \(count)")
                    #expect(Self.value(chain256) == sha256[count - 1], "SHA-256, salt \(saltLength) B, block \(blockIndex), \(count)")
                    chain1.iterate(1)
                    chain256.iterate(1)
                }
            }
        }
    }

    /// RAR5's pattern for SHA-1 too: one chain read at N, N + 16, and N + 32 against the HMAC chain at each count.
    @Test(arguments: [1, 2, 17, 1000])
    func resumedSHA1MatchesHMACChain(n: Int) {
        var rng = SplitMix64(seed: UInt64(n) &+ 9)
        let password = rng.bytes(13), salt = rng.bytes(16)
        let reference = Self.referenceValues(SHA1.self, password, salt, iterations: n + 32)
        var chain = PBKDF2.Chain<SHA1>(password: password.span.bytes, salt: salt.span.bytes)
        for (step, at) in [(n - 1, n), (16, n + 16), (16, n + 32)] {
            chain.iterate(step)
            #expect(chain.iterationCount == at && Self.value(chain) == reference[at - 1], "SHA-1 at \(at)")
        }
    }

    /// `wipe()` clears the chain's value (and its keyed HMAC, which the value no longer reveals).
    @Test func wipeClears() {
        var chain = PBKDF2.Chain<SHA256>(password: Array("secret".utf8).span.bytes, salt: Array("salt".utf8).span.bytes)
        chain.iterate(5)
        #expect(Self.value(chain) != [UInt8](repeating: 0, count: 32))
        chain.wipe()
        #expect(Self.value(chain) == [UInt8](repeating: 0, count: 32))
    }

    /// Whether every byte of a plain value is zero, looked at in place: a copy's padding could be anything.
    static func isZero<Value: BitwiseCopyable>(_ value: inout Value) -> Bool {
        withUnsafeBytes(of: &value) { bytes in bytes.allSatisfy { $0 == 0 } }
    }

    /// `wipe()` leaves nothing in the value: a keyed HMAC, an expander, a chain, AES's key schedule, and a CBC decryptor.
    @Test func wipedValuesAreZero() {
        let key = [UInt8](repeating: 0xA5, count: 32), iv = SIMD16<UInt8>(repeating: 7)
        func check<Value: BitwiseCopyable>(_ value: Value, _ wipe: (inout Value) -> Void) -> Bool {
            var value = value
            guard !Self.isZero(&value) else { return false }
            wipe(&value)
            return Self.isZero(&value)
        }
        #expect(check(HMAC<SHA256>(key: key.span.bytes)) { $0.wipe() })
        #expect(check(HMAC<SHA3_256>(key: key.span.bytes)) { $0.wipe() })
        #expect(check(HKDF<SHA384>.Expander(pseudorandomKey: key.span.bytes)) { $0.wipe() })
        #expect(check(AES(key: key.span.bytes)) { $0.wipe() })
        #expect(check(AES.CBCDecryptor(key: key.span.bytes, iv: iv)) { $0.wipe() })
        var hash = SHA3_512()
        hash.update(key.span.bytes)
        #expect(check(hash) { secureZero(&$0) })
        #expect(check(TLSRecordProtection(secret: TLSSecret(key.span.bytes, suite: .chaCha20Poly1305SHA256))) { $0.clear() })
        #expect(check(TLSRecordProtection(secret: TLSSecret(key.span.bytes, suite: .aes128GCMSHA256))) { $0.clear() })
        var shake = SHAKE256()
        shake.update(key.span.bytes)
        #expect(check(shake) { secureZero(&$0) })
    }

    /// Block 0, a negative step, and a value longer than a digest stop the process.
    @Test func preconditions() async {
        await #expect(processExitsWith: .failure) {
            _ = PBKDF2.Chain<SHA256>(password: [UInt8]([1]).span.bytes, salt: RawSpan(), blockIndex: 0)
        }
        await #expect(processExitsWith: .failure) {
            var chain = PBKDF2.Chain<SHA256>(password: [UInt8]([1]).span.bytes, salt: RawSpan())
            chain.iterate(-1)
        }
        await #expect(processExitsWith: .failure) {
            let chain = PBKDF2.Chain<SHA1>(password: [UInt8]([1]).span.bytes, salt: RawSpan())
            _ = PBKDF2ChainTests.value(chain, count: 21)
        }
    }
}

@Suite(.bulk) struct PBKDF2ChainBulkTests {
    /// RFC 7914, 11's second vector: 80,000 iterations.
    @Test func rfc7914LongVector() {
        PBKDF2ChainTests.checkRFC7914("Password", "NaCl", 80000,
                                      "4ddcd8f60b98be21830cee5ef22701f9641a4418d04c0414aeff08876b34ab56a1d425a1225833549adb841b51c9b3176a272bdebba1d078478f62b397f33c8d")
    }
}
