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

    /// `wipe()` clears the chain's value (and its keyed HMAC, which the value no longer reveals).
    @Test func wipeClears() {
        var chain = PBKDF2.Chain<SHA256>(password: Array("secret".utf8).span.bytes, salt: Array("salt".utf8).span.bytes)
        chain.iterate(5)
        #expect(Self.value(chain) != [UInt8](repeating: 0, count: 32))
        chain.wipe()
        #expect(Self.value(chain) == [UInt8](repeating: 0, count: 32))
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
