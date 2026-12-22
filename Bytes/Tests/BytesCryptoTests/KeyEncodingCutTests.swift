import Bytes
import BytesCrypto
import BytesTestSupport
import Crypto
import Testing

// Keys cut at every byte: DER (RSA's PKCS #1 and SubjectPublicKeyInfo, P-256's and P-384's SubjectPublicKeyInfo,
// SEC 1 and PKCS #8 private keys) throws `insufficientData` for every proper prefix, and PEM throws until its end line
// is whole (`insufficientData` before the begin line's "-----BEGIN ", `invalidValue` after it), then decodes as the
// whole. Nothing traps.

@Suite struct KeyEncodingCutTests {
    /// RFC 6979's P-256 and P-384 example keys.
    static let p256Key = hex("C9AFA9D845BA75166B5C215767B1D6934E50C3DB36E89B127B8A622B120F6721")
    static let p384Key = hex("6B9D3DAD2E1B8C1C05B19875B6659F4DE23C3B667BF297BA9AA47740787137D896D5724E4C70A825F872C9EA60D2EDF5")

    /// A 2048-bit RSA key (a fixed odd modulus with its top bit set; parsing needs no factors), e = 65537.
    static func rsaKey() throws -> RSA.PublicKey {
        var rng = SplitMix64(seed: 2048)
        var modulus = rng.bytes(256)
        modulus[0] |= 0x80
        modulus[255] |= 1
        return try RSA.PublicKey(derRepresentation: RSATests.pkcs1(modulus, [1, 0, 1]).span.bytes)
    }

    /// Every proper prefix of `der` throws `insufficientData` from `parse`; the whole parses.
    static func checkCuts(_ der: [UInt8], _ name: String, _ parse: (RawSpan) throws(BytesError) -> Void) {
        #expect(throws: Never.self, "\(name): whole") { try parse(der.span.bytes) }
        for length in 0..<der.count {
            #expect(throws: BytesError.insufficientData, "\(name): cut at \(length) of \(der.count)") {
                try parse(der.span.bytes.extracting(0..<length))
            }
        }
    }

    /// Every prefix of `pem` (one block) throws from `parse` until the end line's last dash, `insufficientData` while
    /// the begin line's "-----BEGIN " is incomplete and `invalidValue` after; from there on, `parse` gives `whole`'s
    /// result.
    static func checkCuts<T: Equatable>(pem: String, _ name: String, _ parse: (String) throws(BytesError) -> T) throws {
        let whole = try parse(pem)
        let text = Array(pem.utf8)
        func offset(of marker: String, from start: Int) throws -> Int {
            let found = text.span.bytes.firstByteOffset(of: Array(marker.utf8).span.bytes, from: start)
            return try #require(found, "\(name): no \(marker)")
        }
        let beginEnd = try offset(of: "-----BEGIN ", from: 0) + 11
        let endLine = try offset(of: "-----END ", from: 0)
        let endLineEnd = try offset(of: "-----", from: endLine + 9) + 5
        for length in 0..<text.count {
            let cut = String(decoding: text[0..<length], as: UTF8.self)
            if length >= endLineEnd {
                #expect(try parse(cut) == whole, "\(name): cut at \(length) of \(text.count)")
            } else {
                #expect(throws: length < beginEnd ? BytesError.insufficientData : .invalidValue, "\(name): cut at \(length) of \(text.count)") {
                    _ = try parse(cut)
                }
            }
        }
    }

    @Test func rsaDER() throws {
        let key = try Self.rsaKey()
        Self.checkCuts(key.pkcs1DERRepresentation, "PKCS #1") { der throws(BytesError) in _ = try RSA.PublicKey(derRepresentation: der) }
        Self.checkCuts(key.derRepresentation, "SubjectPublicKeyInfo") { der throws(BytesError) in _ = try RSA.PublicKey(derRepresentation: der) }
    }

    @Test func p256DER() throws {
        let key = try P256.PrivateKey(rawRepresentation: Self.p256Key.span.bytes)
        let pkcs8 = try Array(Crypto.P256.Signing.PrivateKey(rawRepresentation: Self.p256Key).derRepresentation)
        Self.checkCuts(key.publicKey.derRepresentation, "P-256 SubjectPublicKeyInfo") { der throws(BytesError) in _ = try P256.PublicKey(derRepresentation: der) }
        Self.checkCuts(key.derRepresentation, "P-256 SEC 1") { der throws(BytesError) in _ = try P256.PrivateKey(derRepresentation: der) }
        Self.checkCuts(pkcs8, "P-256 PKCS #8") { der throws(BytesError) in _ = try P256.PrivateKey(derRepresentation: der) }
    }

    @Test func p384DER() throws {
        let key = try P384.PrivateKey(rawRepresentation: Self.p384Key.span.bytes)
        let pkcs8 = try Array(Crypto.P384.Signing.PrivateKey(rawRepresentation: Self.p384Key).derRepresentation)
        Self.checkCuts(key.publicKey.derRepresentation, "P-384 SubjectPublicKeyInfo") { der throws(BytesError) in _ = try P384.PublicKey(derRepresentation: der) }
        Self.checkCuts(key.derRepresentation, "P-384 SEC 1") { der throws(BytesError) in _ = try P384.PrivateKey(derRepresentation: der) }
        Self.checkCuts(pkcs8, "P-384 PKCS #8") { der throws(BytesError) in _ = try P384.PrivateKey(derRepresentation: der) }
    }

    @Test func pem() throws {
        let rsa = try Self.rsaKey()
        let p256 = try P256.PrivateKey(rawRepresentation: Self.p256Key.span.bytes)
        let p384 = try P384.PrivateKey(rawRepresentation: Self.p384Key.span.bytes)
        let p256PKCS8 = try Crypto.P256.Signing.PrivateKey(rawRepresentation: Self.p256Key).pemRepresentation
        try Self.checkCuts(pem: rsa.pemRepresentation, "RSA SubjectPublicKeyInfo") { text throws(BytesError) in
            try RSA.PublicKey(pemRepresentation: text)
        }
        try Self.checkCuts(pem: PEM.encode(rsa.pkcs1DERRepresentation.span.bytes, label: "RSA PUBLIC KEY"), "RSA PKCS #1") { text throws(BytesError) in
            try RSA.PublicKey(pemRepresentation: text)
        }
        try Self.checkCuts(pem: p256.publicKey.pemRepresentation, "P-256 PUBLIC KEY") { text throws(BytesError) in
            try P256.PublicKey(pemRepresentation: text).x963Representation
        }
        try Self.checkCuts(pem: p256.pemRepresentation, "P-256 EC PRIVATE KEY") { text throws(BytesError) in
            try P256.PrivateKey(pemRepresentation: text).rawRepresentation
        }
        try Self.checkCuts(pem: p256PKCS8, "P-256 PRIVATE KEY") { text throws(BytesError) in
            try P256.PrivateKey(pemRepresentation: text).rawRepresentation
        }
        try Self.checkCuts(pem: p384.publicKey.pemRepresentation, "P-384 PUBLIC KEY") { text throws(BytesError) in
            try P384.PublicKey(pemRepresentation: text).x963Representation
        }
        try Self.checkCuts(pem: p384.pemRepresentation, "P-384 EC PRIVATE KEY") { text throws(BytesError) in
            try P384.PrivateKey(pemRepresentation: text).rawRepresentation
        }
        // `PEM.decode` itself.
        try Self.checkCuts(pem: PEM.encode(rsa.derRepresentation.span.bytes, label: "PUBLIC KEY"), "PEM.decode") { text throws(BytesError) in
            try PEM.decode(text, label: "PUBLIC KEY")
        }
    }
}
