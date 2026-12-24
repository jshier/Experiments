public import Bytes

// PKCS #12 (RFC 7292): certificates and private keys in one file under a password (`.p12`, `.pfx`).
//
// A sequence of "safes", each in the clear or encrypted, of "bags": certificates, and keys as PKCS #8, encrypted again by themselves. A MAC over all of it
// says whether the password is right. Read in DER, as every tool in use writes it, not BER's indefinite lengths.

/// What a PKCS #12 file holds.
///
/// ```swift
/// let file = try PKCS12(contents.span.bytes, password: password.span.bytes)
/// let key = try P256.PrivateKey(derRepresentation: file.privateKeys[0].span.bytes)
/// ```
public struct PKCS12: Sendable {
    /// The certificates' DER, in the file's order: a key's own isn't necessarily the first.
    public private(set) var certificates: [[UInt8]] = []
    /// The private keys, PKCS #8's PrivateKeyInfo: secrets, to be cleared with ``clearPrivateKeys()``.
    public private(set) var privateKeys: [[UInt8]] = []

    /// Reads a file.
    ///
    /// - Parameters:
    ///   - der: The file's contents.
    ///   - password: The password in UTF-8; nil without one, for which a file with an empty one is read too.
    /// - Throws: ``BytesError/mismatch`` if the password is wrong, or the file damaged; ``BytesError/limitExceeded`` for over ten million iterations, all its keys' together;
    ///   ``BytesError/invalidValue`` or ``BytesError/insufficientData`` for what's malformed, or protected in a way this doesn't know (a public key).
    public init(_ der: RawSpan, password: RawSpan?) throws(BytesError) {
        var secret = if let password { PasswordEncryption.Password(password) } else { PasswordEncryption.Password(RawSpan()) }
        defer { secret.clear() }
        do throws(BytesError) {
            try read(der, &secret)
        } catch {
            clearPrivateKeys()
            throw secret.reason(for: error)
        }
    }

    /// Writes over the private keys, and forgets them.
    public mutating func clearPrivateKeys() {
        for index in privateKeys.indices { secureZero(&privateKeys[index]) }
        privateKeys = []
    }

    private mutating func read(_ der: RawSpan, _ secret: inout PasswordEncryption.Password) throws(BytesError) {
        var outer = AlignedBytesReader(der)
        // (Not even one: that isn't the password's fault.)
        guard outer.nextASN1Tag == .sequence else { throw .invalidValue }
        var file = try outer.readASN1(.sequence)
        try outer.expectEnd()
        guard try file.readASN1SmallInteger() == 3 else { throw .invalidValue }
        var info = try file.readASN1(.sequence)
        guard try ASN1ObjectIdentifier.pkcs7Data.matches(info.readASN1Contents(.objectIdentifier)) else { throw .invalidValue }
        var wrapper = try info.readASN1(.contextSpecific(0, constructed: true))
        let safes = try wrapper.readASN1Contents(.octetString)

        if file.nextASN1Tag != nil {
            let mac = try file.readASN1Contents(.sequence)
            if try !Self.isAuthentic(safes, mac, &secret) {
                // No password is no bytes to some tools, and to others two zeros.
                guard secret.bytes.isEmpty else { throw secret.refuse() }
                secret.wide = []
                guard try Self.isAuthentic(safes, mac, &secret) else { throw secret.refuse() }
            }
        }
        try file.expectEnd()

        var list = AlignedBytesReader(safes)
        var contents = try list.readASN1(.sequence)
        while contents.nextASN1Tag != nil {
            var safe = try contents.readASN1(.sequence)
            let kind = try safe.readASN1Contents(.objectIdentifier)
            var content = try safe.readASN1(.contextSpecific(0, constructed: true))
            if ASN1ObjectIdentifier.pkcs7Data.matches(kind) {
                try readBags(content.readASN1Contents(.octetString), &secret)
            } else if ASN1ObjectIdentifier.pkcs7EncryptedData.matches(kind) {
                var data = try content.readASN1(.sequence)
                _ = try data.readASN1SmallInteger()
                var encrypted = try data.readASN1(.sequence)
                guard try ASN1ObjectIdentifier.pkcs7Data.matches(encrypted.readASN1Contents(.objectIdentifier)) else { throw .invalidValue }
                var algorithm = try encrypted.readASN1(.sequence)
                var bags = try PasswordEncryption.decrypt(encrypted.readASN1Contents(.contextSpecific(0, constructed: false)), &algorithm, &secret)
                defer { secureZero(&bags) }
                try readBags(bags.span.bytes, &secret)
            } else {
                throw .invalidValue
            }
        }
    }

    /// Bags may hold bags; nobody nests them deeper than this.
    private static let maximumDepth = 4

    private mutating func readBags(_ contents: RawSpan, _ password: inout PasswordEncryption.Password, depth: Int = 0) throws(BytesError) {
        var outer = AlignedBytesReader(contents)
        var bags = try outer.readASN1(.sequence)
        while bags.nextASN1Tag != nil {
            var bag = try bags.readASN1(.sequence)
            let kind = try bag.readASN1Contents(.objectIdentifier)
            let value = try bag.readASN1Contents(.contextSpecific(0, constructed: true))
            if ASN1ObjectIdentifier.keyBag.matches(kind) {
                privateKeys.append([UInt8](copying: value))
            } else if ASN1ObjectIdentifier.shroudedKeyBag.matches(kind) {
                try privateKeys.append(PasswordEncryption.decryptInfo(value, &password))
            } else if ASN1ObjectIdentifier.safeContentsBag.matches(kind) {
                guard depth < Self.maximumDepth else { throw .limitExceeded }
                try readBags(value, &password, depth: depth &+ 1)
            } else if ASN1ObjectIdentifier.certificateBag.matches(kind) {
                var reader = AlignedBytesReader(value)
                var certificate = try reader.readASN1(.sequence)
                guard try ASN1ObjectIdentifier.x509Certificate.matches(certificate.readASN1Contents(.objectIdentifier)) else { continue }
                var octets = try certificate.readASN1(.contextSpecific(0, constructed: true))
                try certificates.append([UInt8](copying: octets.readASN1Contents(.octetString)))
            }
            // (Of the rest, revocation lists and other secrets, nothing is wanted; nor of the names a bag may have after it.)
        }
    }

    /// Whether the password is the one the file was made with (RFC 7292, 5.1; RFC 9579 for PBMAC1).
    private static func isAuthentic(_ contents: RawSpan, _ data: RawSpan, _ password: inout PasswordEncryption.Password) throws(BytesError) -> Bool {
        var mac = AlignedBytesReader(data)
        var info = try mac.readASN1(.sequence)
        var algorithm = try info.readASN1(.sequence)
        let identifier = try algorithm.readASN1Contents(.objectIdentifier)
        let expected = try info.readASN1Contents(.octetString), salt = try mac.readASN1Contents(.octetString)
        let iterations = try mac.nextASN1Tag == nil ? 1 : mac.readASN1SmallInteger()
        if ASN1ObjectIdentifier.pbmac1.matches(identifier) {
            var parameters = try algorithm.readASN1(.sequence)
            let derivation = try parameters.readASN1Contents(.sequence)
            var scheme = try parameters.readASN1(.sequence)
            let hash = try scheme.readASN1Contents(.objectIdentifier)
            if ASN1ObjectIdentifier.hmacWithSHA256.matches(hash) { return try Self.isValid(SHA256.self, contents, keyFrom: derivation, &password, expected) }
            if ASN1ObjectIdentifier.hmacWithSHA384.matches(hash) { return try Self.isValid(SHA384.self, contents, keyFrom: derivation, &password, expected) }
            if ASN1ObjectIdentifier.hmacWithSHA512.matches(hash) { return try Self.isValid(SHA512.self, contents, keyFrom: derivation, &password, expected) }
            throw .invalidValue
        }
        try password.spend(iterations)
        let wide = password.wide
        func isValid<H: HashFunction>(_: H.Type) -> Bool {
            var key = PasswordEncryption.derive(H.self, .mac, wide, salt: salt, iterations, count: H.digestByteCount)
            defer { secureZero(&key) }
            return Self.isValid(H.self, contents, key: key.span.bytes, expected)
        }
        if ASN1ObjectIdentifier.sha1.matches(identifier) { return isValid(SHA1.self) }
        if ASN1ObjectIdentifier.sha224.matches(identifier) { return isValid(SHA224.self) }
        if ASN1ObjectIdentifier.sha256.matches(identifier) { return isValid(SHA256.self) }
        if ASN1ObjectIdentifier.sha384.matches(identifier) { return isValid(SHA384.self) }
        if ASN1ObjectIdentifier.sha512.matches(identifier) { return isValid(SHA512.self) }
        throw .invalidValue
    }

    /// PBMAC1's, its key as long as the derivation says, as it has to (RFC 9579, 6).
    private static func isValid<H: HashFunction>(
        _: H.Type, _ contents: RawSpan, keyFrom derivation: RawSpan, _ password: inout PasswordEncryption.Password, _ expected: RawSpan
    ) throws(BytesError) -> Bool {
        var algorithm = AlignedBytesReader(derivation)
        _ = try algorithm.readASN1Contents(.objectIdentifier)
        var parameters = try algorithm.readASN1(.sequence)
        _ = try (parameters.readASN1Contents(.octetString), parameters.readASN1SmallInteger())
        let count = try parameters.readASN1SmallInteger()
        guard (16...128).contains(count) else { throw .invalidValue }

        var key = [UInt8](repeating: 0, count: count)
        defer { secureZero(&key) }
        do {
            var derivation = AlignedBytesReader(derivation)
            var span = key.mutableSpan
            var bytes = MutableRawSpan(mutating: &span)
            try PasswordEncryption.deriveKey(&derivation, password: &password, into: &bytes)
        }
        return isValid(H.self, contents, key: key.span.bytes, expected)
    }

    private static func isValid<H: HashFunction>(_: H.Type, _ contents: RawSpan, key: RawSpan, _ expected: RawSpan) -> Bool {
        var hmac = HMAC<H>(key: key), code = InlineArray<64, UInt8>(repeating: 0), span = code.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        hmac.update(contents)
        hmac.finalize(into: &bytes)
        return expected.byteCount == H.digestByteCount && constantTimeEquals(bytes.bytes.extracting(first: H.digestByteCount), expected)
    }
}
