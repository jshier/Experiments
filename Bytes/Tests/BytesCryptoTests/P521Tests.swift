import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Crypto
import Foundation
import Testing

// P-521: the field against an independent reference (schoolbook products of 64-bit words, Mersenne reduction), the
// curve's constants (G on the curve, (n − 1)G = −G), RFC 6979's P-521/SHA-512 example (A.2.7), and differential tests
// against CryptoKit (swift-crypto's `P521`): shared secrets, signatures both ways, every key encoding, hostile input.

typealias P521 = BytesCrypto.P521

@Suite struct P521Tests {
    // MARK: Reference arithmetic

    /// a·b mod p for values below 2⁵²¹ in nine words: the 18-word product, then low + high (2⁵²¹ ≡ 1), reduced.
    static func referenceProduct(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var t = [UInt64](repeating: 0, count: 18)
        for i in 0..<9 {
            var carry: UInt64 = 0
            for j in 0..<9 {
                let (high, low) = a[i].multipliedFullWidth(by: b[j])
                let (s1, o1) = t[i + j].addingReportingOverflow(low)
                let (s2, o2) = s1.addingReportingOverflow(carry)
                t[i + j] = s2
                carry = high &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0)
            }
            t[i + 9] = carry
        }
        // Low 521 bits and the rest shifted down by 521.
        var low = Array(t[0..<9])
        low[8] &= 0x1FF
        var high = [UInt64](repeating: 0, count: 9)
        for index in 0..<9 {
            let bit = 521 + 64 * index
            let word = bit / 64, shift = bit % 64
            var v = word < 18 ? t[word] >> UInt64(shift) : 0
            if shift != 0, word + 1 < 18 { v |= t[word + 1] << UInt64(64 - shift) }
            high[index] = v
        }
        var sum = add(low, high)
        // Below 2p + small: fold the bits above 521 again, then subtract p if needed.
        while sum[8] > 0x1FF {
            let carry = sum[8] >> 9
            sum[8] &= 0x1FF
            sum = add(sum, [carry, 0, 0, 0, 0, 0, 0, 0, 0])
        }
        if isP(sum) { sum = [UInt64](repeating: 0, count: 9) }
        return sum
    }

    static func field(_ bytes: [UInt8]) -> P521Field? { P521Field(bigEndian: bytes.span.bytes) }

    static func verifies(_ key: P521.PublicKey, _ signature: P521.Signature, _ message: [UInt8]) -> Bool { key.isValidSignature(signature, for: message.span.bytes) }
    static func verifies(_ key: P521.PublicKey, _ signature: P521.Signature, digest: [UInt8]) -> Bool { key.isValidSignature(signature, digest: digest.span.bytes) }
    static func publicKey(x963: [UInt8]) throws(BytesError) -> P521.PublicKey { try P521.PublicKey(x963Representation: x963.span.bytes) }
    static func publicKey(der: [UInt8]) throws(BytesError) -> P521.PublicKey { try P521.PublicKey(derRepresentation: der.span.bytes) }
    static func privateKey(der: [UInt8]) throws(BytesError) -> P521.PrivateKey { try P521.PrivateKey(derRepresentation: der.span.bytes) }
    static func privateKey(x963: [UInt8]) throws(BytesError) -> P521.PrivateKey { try P521.PrivateKey(x963Representation: x963.span.bytes) }

    static func isP(_ x: [UInt64]) -> Bool { x[8] == 0x1FF && x[0..<8].allSatisfy { $0 == .max } }

    static func add(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var r = [UInt64](repeating: 0, count: 9)
        var carry: UInt64 = 0
        for index in 0..<9 {
            let (s1, o1) = a[index].addingReportingOverflow(b[index])
            let (s2, o2) = s1.addingReportingOverflow(carry)
            r[index] = s2
            carry = (o1 ? 1 : 0) + (o2 ? 1 : 0)
        }
        return r
    }

    static func words(_ bytes: [UInt8]) -> [UInt64] {
        (0..<9).map { index in
            var v: UInt64 = 0
            for byte in 0..<8 {
                let position = 65 - (8 * index + byte)
                if position >= 0 { v |= UInt64(bytes[position]) << UInt64(8 * byte) }
            }
            return v
        }
    }

    static func bytes(_ field: P521Field) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 66)
        var raw = output.mutableBytes
        field.write(bigEndianTo: &raw, at: 0)
        return output
    }

    /// Random field elements: random below p, and the edges (0, 1, p − 1, p − 2, 2⁵²⁰, all-ones limbs).
    static var elements: [[UInt8]] {
        var generator = SplitMix64(seed: 0x521)
        var values: [[UInt8]] = []
        var pMinus1 = [UInt8](repeating: 0xFF, count: 66)
        pMinus1[0] = 0x01
        pMinus1[65] = 0xFE
        var pMinus2 = pMinus1
        pMinus2[65] = 0xFD
        var top = [UInt8](repeating: 0, count: 66)
        top[0] = 0x01
        var one = [UInt8](repeating: 0, count: 66)
        one[65] = 1
        values += [[UInt8](repeating: 0, count: 66), one, pMinus1, pMinus2, top]
        for _ in 0..<40 {
            var bytes = (0..<66).map { _ in UInt8.random(in: 0...255, using: &generator) }
            bytes[0] &= 1
            if bytes == [UInt8](repeating: 0xFF, count: 66).enumerated().map({ $0.offset == 0 ? 1 : $0.element }) { continue }
            values.append(bytes)
        }
        return values
    }

    @Test func fieldAgainstReference() throws {
        let values = Self.elements
        for (i, a) in values.enumerated() {
            let x = try #require(Self.field(a))
            #expect(Self.bytes(x) == a)
            for b in values.prefix(12) {
                let y = try #require(Self.field(b))
                let expected = Self.referenceProduct(Self.words(a), Self.words(b))
                #expect(Self.words(Self.bytes(x * y)) == expected, "product \(i)")
                // Sums and differences, then a product of them (limbs past one carry).
                #expect(((x + y) - y).equalMask(x) != 0)
                #expect(((x - y) + y).equalMask(x) != 0)
                #expect(((x + y) * (x - y)).equalMask(x.squared - y.squared) != 0)
            }
            #expect(Self.words(Self.bytes(x.squared)) == Self.referenceProduct(Self.words(a), Self.words(a)), "square \(i)")
            if x.zeroMask == 0 {
                #expect((x * x.inverted).equalMask(.one) != 0, "inverse \(i)")
            } else {
                #expect(x.inverted.zeroMask != 0)
            }
            // Doubled many times without a product between: the carries keep the limbs bounded.
            var d = x
            for _ in 0..<20 {
                d = d.doubled
            }
            var shifted = x
            for _ in 0..<20 {
                shifted = shifted * (P521Field.one + .one)
            }
            #expect(d.equalMask(shifted) != 0)
        }
        // p and above are rejected.
        var p = [UInt8](repeating: 0xFF, count: 66)
        p[0] = 0x01
        #expect(Self.field(p) == nil)
        p[0] = 0x02
        p[1] = 0
        #expect(Self.field(p) == nil)
    }

    // MARK: Curve

    @Test func generatorAndOrder() throws {
        // (n − 1)·G = −G, through the public-key path.
        let nMinus1 = hex("01fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffa51868783bf2f966b7fcc0148f709a5d03bb5c9b8899c47aebb6fb71e91386408")
        let key = try P521.PrivateKey(rawRepresentation: nMinus1.span.bytes)
        let one = try P521.PrivateKey(rawRepresentation: hex(String(repeating: "0", count: 130) + "01").span.bytes)
        let g = one.publicKey.x963Representation
        #expect(hex(Array(g[1..<67])) == "00c6858e06b70404e9cd9e3ecb662395b4429c648139053fb521f828af606b4d3dbaa14b5e77efe75928fe1dc127a2ffa8de3348b3c1856a429bf97e7e31c2e5bd66")
        let negated = key.publicKey.x963Representation
        #expect(Array(negated[1..<67]) == Array(g[1..<67]))
        #expect(Array(negated[67...]) != Array(g[67...]))
        // n is rejected, and 0.
        #expect(throws: BytesError.self) { _ = try P521.PrivateKey(rawRepresentation: hex("01fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffa51868783bf2f966b7fcc0148f709a5d03bb5c9b8899c47aebb6fb71e91386409").span.bytes) }
        #expect(throws: BytesError.self) { _ = try P521.PrivateKey(rawRepresentation: [UInt8](repeating: 0, count: 66).span.bytes) }
    }

    // MARK: Inversions

    /// The safegcd inversions against Fermat's, on the field's and the scalars' edge values (0, 1, what's just below the modulus, every `bitStep`th single bit,
    /// and values not fully reduced) and `random` random ones.
    static func checkInversions(random: Int, bitStep: Int = 1, seed: UInt64) {
        var generator = SplitMix64(seed: seed)
        var values = elements
        for bit in stride(from: 0, to: 521, by: bitStep) {
            var single = [UInt8](repeating: 0, count: 66)
            single[65 - bit / 8] = 1 << UInt8(bit % 8)
            values.append(single)
        }
        for _ in 0..<random {
            var bytes = (0..<66).map { _ in UInt8.random(in: 0...255, using: &generator) }
            bytes[0] &= 1
            values.append(bytes)
        }
        for value in values {
            if let x = field(value) {
                let fermat = x.invertedByFermat
                #expect(x.inverted.equalMask(fermat) != 0, "\(value)⁻¹")
                #expect(x.invertedVariableTime.equalMask(fermat) != 0, "\(value)⁻¹, variable time")
                #expect(x.negated.inverted.equalMask(fermat.negated) != 0, "(−\(value))⁻¹")
            }
            if let x = P521Scalar(bigEndian: value.span.bytes) {
                let fermat = x.invertedByFermat
                #expect(x.inverted.equalMask(fermat) != 0, "\(value)⁻¹ mod n")
                #expect(x.invertedVariableTime.equalMask(fermat) != 0, "\(value)⁻¹ mod n, variable time")
            }
        }
    }

    @Test func inversions() { Self.checkInversions(random: 20, bitStep: 13, seed: 0x521_1) }

    // MARK: The comb

    static let order = hex("01fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffa51868783bf2f966b7fcc0148f709a5d03bb5c9b8899c47aebb6fb71e91386409")

    /// k·G by the comb against the ladder's, and that no addition in it met equal points.
    static func checkComb(_ scalars: [[UInt8]]) {
        for scalar in scalars {
            let check = P521Point.checkComb(scalar: scalar.span.bytes)
            #expect(check.comb == check.ladder, "\(ECCombTests.hex(scalar))")
            #expect(!check.metEqualPoints, "\(ECCombTests.hex(scalar))")
        }
    }

    @Test func combMatchesLadder() {
        let zero = P521Point.checkComb(scalar: [UInt8](repeating: 0, count: 66).span.bytes)
        #expect(zero.comb == nil && zero.ladder == nil && !zero.metEqualPoints)
        // 1, 2, the two around where k turns into n − k, 9 (the ladder's doubling is at n − 18), the top bit, and what's near n.
        let small = [1, 2, 9].map { ECCombTests.bigEndian($0, size: 66) }
        let middle = [ECCombTests.half(Self.order), ECCombTests.half(Self.order, plus: 1)]
        let near = [1, 2, 18].map { ECCombTests.subtract(Self.order, $0) }
        var top = [UInt8](repeating: 0, count: 66)
        top[0] = 1
        Self.checkComb(small + middle + near + [top, Self.elements[Self.elements.count - 1]])
    }

    /// RFC 6979, A.2.7: P-521, SHA-512, "sample" and "test".
    @Test func rfc6979() throws {
        let x = hex("00FAD06DAA62BA3B25D2FB40133DA757205DE67F5BB0018FEE8C86E1B68C7E75CAA896EB32F1F47C70855836A6D16FCC1466F6D8FBEC67DB89EC0C08B0E996B83538")
        let key = try P521.PrivateKey(rawRepresentation: x.span.bytes)
        let point = key.publicKey.x963Representation
        #expect(hex(Array(point[1..<67])).uppercased() == "01894550D0785932E00EAA23B694F213F8C3121F86DC97A04E5A7167DB4E5BCD371123D46E45DB6B5D5370A7F20FB633155D38FFA16D2BD761DCAC474B9A2F5023A4")
        let signature = key.signature(for: Array("sample".utf8).span.bytes, additionalData: RawSpan())
        let raw = signature.rawRepresentation
        #expect(hex(Array(raw[0..<66])).uppercased() == "00C328FAFCBD79DD77850370C46325D987CB525569FB63C5D3BC53950E6D4C5F174E25A1EE9017B5D450606ADD152B534931D7D4E8455CC91F9B15BF05EC36E377FA")
        #expect(hex(Array(raw[66...])).uppercased() == "00617CCE7CF5064806C467F678D3B4080D6F1CC50AF26CA209417308281B68AF282623EAA63E5B5C0723D8B8C37FF0777B1A20F8CCB1DCCC43997F1EE0E44DA4A67A")
        #expect(Self.verifies(key.publicKey, signature, Array("sample".utf8)))
    }

    // MARK: Against CryptoKit

    @Test func againstCryptoKit() throws {
        for round in 0..<6 {
            let theirs = Crypto.P521.KeyAgreement.PrivateKey()
            let ours = try P521.PrivateKey(rawRepresentation: [UInt8](theirs.rawRepresentation).span.bytes)
            #expect(ours.publicKey.x963Representation == [UInt8](theirs.publicKey.x963Representation), "round \(round)")
            #expect(ours.publicKey.derRepresentation == [UInt8](theirs.publicKey.derRepresentation))
            #expect(ours.publicKey.compressedRepresentation == [UInt8](theirs.publicKey.compressedRepresentation))
            #expect(ours.rawRepresentation == [UInt8](theirs.rawRepresentation))
            // Every parse path.
            #expect(try Self.publicKey(x963: [UInt8](theirs.publicKey.x963Representation)) == ours.publicKey)
            #expect(try Self.publicKey(x963: [UInt8](theirs.publicKey.compressedRepresentation)) == ours.publicKey)
            #expect(try Self.publicKey(der: [UInt8](theirs.publicKey.derRepresentation)) == ours.publicKey)
            #expect(try P521.PublicKey(pemRepresentation: theirs.publicKey.pemRepresentation) == ours.publicKey)
            #expect(try Self.privateKey(der: [UInt8](theirs.derRepresentation)).rawRepresentation == ours.rawRepresentation)
            #expect(try P521.PrivateKey(pemRepresentation: theirs.pemRepresentation).rawRepresentation == ours.rawRepresentation)
            #expect(try Self.privateKey(x963: [UInt8](theirs.x963Representation)).rawRepresentation == ours.rawRepresentation)
            #expect(try Self.privateKey(der: ours.derRepresentation).rawRepresentation == ours.rawRepresentation)
            let cryptoKitFromOurs = try Crypto.P521.KeyAgreement.PrivateKey(derRepresentation: ours.derRepresentation)
            #expect(cryptoKitFromOurs.rawRepresentation == theirs.rawRepresentation)

            // ECDH both ways.
            let peer = Crypto.P521.KeyAgreement.PrivateKey()
            let ourPeer = try Self.publicKey(x963: [UInt8](peer.publicKey.x963Representation))
            let secret = ours.sharedSecret(with: ourPeer)
            let expected = try theirs.sharedSecretFromKeyAgreement(with: peer.publicKey).withUnsafeBytes { [UInt8]($0) }
            #expect((0..<66).map { secret[$0] } == expected, "ECDH round \(round)")

            // Signatures both ways.
            let message = [UInt8](repeating: UInt8(round), count: 100 + round)
            let signing = try Crypto.P521.Signing.PrivateKey(rawRepresentation: theirs.rawRepresentation)
            let ourSignature = ours.signature(for: message.span.bytes)
            let theirSignature = try Crypto.P521.Signing.ECDSASignature(rawRepresentation: ourSignature.rawRepresentation)
            #expect(signing.publicKey.isValidSignature(theirSignature, for: message), "CryptoKit verifies ours, round \(round)")
            let der = try Crypto.P521.Signing.ECDSASignature(derRepresentation: ourSignature.derRepresentation)
            #expect(signing.publicKey.isValidSignature(der, for: message))
            let cryptoKitSignature = try signing.signature(for: message)
            let parsed = try P521.Signature(derRepresentation: [UInt8](cryptoKitSignature.derRepresentation).span.bytes)
            #expect(Self.verifies(ours.publicKey, parsed, message), "ours verifies CryptoKit's, round \(round)")
            let raw = try P521.Signature(rawRepresentation: [UInt8](cryptoKitSignature.rawRepresentation).span.bytes)
            #expect(raw == parsed)
            // A changed message, and a changed signature, fail.
            var other = message
            other[0] ^= 1
            #expect(!Self.verifies(ours.publicKey, parsed, other))
            var tampered = [UInt8](cryptoKitSignature.rawRepresentation)
            tampered[131] ^= 1
            if let bad = try? P521.Signature(rawRepresentation: tampered.span.bytes) {
                #expect(!Self.verifies(ours.publicKey, bad, message))
            }
            // A digest of another hash (SHA-256), as certificates may sign.
            let digest = [UInt8](Crypto.SHA256.hash(data: message))
            let digestSignature = ours.signature(digest: digest.span.bytes, hashedWith: SHA256.self)
            let ck = try Crypto.P521.Signing.ECDSASignature(rawRepresentation: digestSignature.rawRepresentation)
            #expect(signing.publicKey.isValidSignature(ck, for: Crypto.SHA256.hash(data: message)))
            #expect(Self.verifies(ours.publicKey, digestSignature, digest: digest))
        }
    }

    // MARK: Hostile input

    @Test func hostileEncodings() {
        let key = P521.PrivateKey()
        let point = key.publicKey.x963Representation
        // Every truncation of each form, and a point off the curve.
        for cut in 0..<point.count {
            #expect(throws: BytesError.self) { _ = try P521.PublicKey(x963Representation: Array(point[0..<cut]).span.bytes) }
        }
        var off = point
        off[132] ^= 1
        #expect(throws: BytesError.self) { _ = try P521.PublicKey(x963Representation: off.span.bytes) }
        var big = point
        big[1] = 0x02 // x ≥ 2⁵²¹
        #expect(throws: BytesError.self) { _ = try P521.PublicKey(x963Representation: big.span.bytes) }
        let der = key.publicKey.derRepresentation
        for cut in 0..<der.count {
            #expect(throws: BytesError.self) { _ = try P521.PublicKey(derRepresentation: Array(der[0..<cut]).span.bytes) }
        }
        let privateDER = key.derRepresentation
        for cut in 0..<privateDER.count {
            #expect(throws: BytesError.self) { _ = try P521.PrivateKey(derRepresentation: Array(privateDER[0..<cut]).span.bytes) }
        }
        // A P-384 key isn't a P-521 one.
        let p384 = Crypto.P384.Signing.PrivateKey()
        #expect(throws: BytesError.self) { _ = try Self.publicKey(der: [UInt8](p384.publicKey.derRepresentation)) }
        // Signatures: r or s of 0 or n, and a 67-byte integer.
        let zero = [UInt8](repeating: 0, count: 132)
        #expect(throws: BytesError.self) { _ = try P521.Signature(rawRepresentation: zero.span.bytes) }
        let n = hex("01fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffa51868783bf2f966b7fcc0148f709a5d03bb5c9b8899c47aebb6fb71e91386409")
        #expect(throws: BytesError.self) { _ = try P521.Signature(rawRepresentation: (n + n).span.bytes) }
    }
}

/// A certificate signed with P-521 and SHA-512 (OpenSSL 4.1: `openssl ecparam -name secp521r1 -genkey`, then `openssl
/// req -new -x509 -sha512`), self-signed.
@Suite struct P521CertificateTests {
    static let pem = """
    MIIB5TCCAUegAwIBAgIUN85Galru//J9kDPH/4Gpu6kBVdswCgYIKoZIzj0EAwQw
    FTETMBEGA1UEAwwKUC01MjEgdGVzdDAeFw0yNjEyMjQwNTAxMDNaFw0zNjEyMjEw
    NTAxMDNaMBUxEzARBgNVBAMMClAtNTIxIHRlc3QwgZswEAYHKoZIzj0CAQYFK4EE
    ACMDgYYABABqMg4ZZK9RAoJWCE7+mznW1owawYdWE8cFvMJcFEz9jHkbqovcebP4
    Tmws6YMly3jaZZLNaB0th93qYz7yo9e/rQBzJtJxG53zfy8D8ci9QanUqPW1CKBn
    o07SAnWWfOlsW5JWMy0nWDyxRDO49a0HH93gMqNScat8v2VujIWGmFw8+KMyMDAw
    HQYDVR0OBBYEFKj9uOyzmZeXf7ZWu+AmaI6/IrlKMA8GA1UdEwEB/wQFMAMBAf8w
    CgYIKoZIzj0EAwQDgYsAMIGHAkIBms9vvBN5nn4fT093KnBUItQvE6VZ0+yrN+N2
    Yq2MicRskvxysMQlKElWNi7Fl7MTO8t5ZCMafUz5tjcVtMZFum4CQXeH9nmRy83l
    7ffDHN3qm4PGrSLUxFgAVLTMu5bC2cvRa5dvlmYGTAeTVNl2MRvor5lxU//LEYi4
    XhjGbZDC3W36
    """

    static var der: [UInt8] { [UInt8](Data(base64Encoded: pem.filter { !$0.isWhitespace })!) }

    static func selfSigned(_ der: [UInt8]) -> Bool? {
        guard let certificate = try? X509Certificate(derEncoded: der.span.bytes) else { return nil }
        return certificate.isSigned(by: certificate)
    }

    @Test func selfSignature() throws {
        let der = Self.der
        let certificate = try X509Certificate(derEncoded: der.span.bytes)
        #expect(certificate.namedCurve == .secp521r1)
        #expect(certificate.signatureAlgorithm == .ecdsaWithSHA512)
        let key = try P521.PublicKey(x963Representation: certificate.publicKey)
        let fromInfo = try P521.PublicKey(derRepresentation: certificate.subjectPublicKeyInfo)
        #expect(key == fromInfo)
        #expect(Self.selfSigned(der) == true)
        // The subject's common name changed (inside the signed bytes): the signature fails.
        var tampered = der
        let name = Array("P-521 test".utf8)
        let at = try #require((0..<(tampered.count - name.count)).last { Array(tampered[$0..<($0 + name.count)]) == name })
        tampered[at] ^= 0x20
        #expect(Self.selfSigned(tampered) == false)
    }
}

/// ``P521Tests``' inversions on 100,000 random values, and its comb on every edge scalar: near 0, near n, near n / 2, every bit, the recoding's extremes.
@Suite(.bulk) struct P521BulkTests {
    @Test func inversions() { P521Tests.checkInversions(random: 100_000, seed: 0x521_2) }

    @Test func combMatchesLadder() {
        let scalars = ECCombTests.edgeScalars(order: P521Tests.order).map { scalar in
            // The patterns and random scalars fill all 66 bytes: 521 bits of them.
            [scalar[0] & 1] + scalar[1...]
        }
        // (A few of the patterns are n or more with that: the comb takes what's below n.)
        P521Tests.checkComb(scalars.filter { $0.lexicographicallyPrecedes(P521Tests.order) })
    }
}
