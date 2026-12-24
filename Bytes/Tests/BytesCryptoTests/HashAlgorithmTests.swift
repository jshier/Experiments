import Bytes
import BytesCrypto
import BytesTestSupport
import Testing

/// A hash function chosen at run time does what its type does.
@Suite struct HashAlgorithmTests {
    static func check<H: HashFunction>(_ algorithm: HashAlgorithm, _: H.Type) {
        var rng = SplitMix64(seed: 7)
        #expect(algorithm.digestByteCount == H.digestByteCount)
        for count in [0, 1, 55, 64, 111, 128, 300] {
            let message = rng.bytes(count), key = rng.bytes(count / 2)
            func output(_ byteCount: Int = H.digestByteCount, _ body: (inout MutableRawSpan) -> Void) -> [UInt8] {
                var bytes = [UInt8](repeating: 0, count: byteCount)
                var span = bytes.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                body(&raw)
                return bytes
            }
            let digest = output {
                var hash = H()
                hash.update(message.span.bytes)
                hash.finalize(into: &$0)
            }
            let whole = algorithm.hash(message.span.bytes)
            #expect([UInt8](copying: whole.bytes) == digest)

            var hasher = HashAlgorithm.Hasher(algorithm)
            hasher.update(message.span.bytes.extracting(first: count / 3))
            hasher.update(message.span.bytes.extracting(droppingFirst: count / 3))
            let parts = hasher.finalize()
            #expect([UInt8](copying: parts.bytes) == digest)

            let code = algorithm.authenticationCode(for: message.span.bytes, key: key.span.bytes)
            let expected = output {
                var hmac = HMAC<H>(key: key.span.bytes)
                hmac.update(message.span.bytes)
                hmac.finalize(into: &$0)
            }
            #expect([UInt8](copying: code.bytes) == expected)

            let derived = output(77) { algorithm.deriveKey(password: key.span.bytes, salt: message.span.bytes, iterations: 3, into: &$0) }
            #expect(derived == output(77) { PBKDF2.deriveKey(H.self, password: key.span.bytes, salt: message.span.bytes, iterations: 3, into: &$0) })
        }
    }

    @Test func matchesItsType() {
        Self.check(.md5, MD5.self)
        Self.check(.sha1, SHA1.self)
        Self.check(.sha224, SHA224.self)
        Self.check(.sha256, SHA256.self)
        Self.check(.sha384, SHA384.self)
        Self.check(.sha512, SHA512.self)
        Self.check(.sha512_256, SHA512_256.self)
    }
}
