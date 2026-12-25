public import Bytes

// Private keys as tools write them to files: PKCS #8 and the older formats of each algorithm, in the clear or under a password.
//
// Two ways of encrypting: PKCS #8's EncryptedPrivateKeyInfo with PBES2 (RFC 8018, 6.2; RFC 7914 for scrypt), which `openssl genpkey` and `openssl
// pkcs8 -topk8` write, and OpenSSL's older one, in the PEM block's own headers, which `openssl rsa -aes256` wrote before 3.0 and `-traditional`
// still does. Both with AES or triple DES; PBES1's single DES isn't implemented.

/// A private key's DER, out of a file.
///
/// ```swift
/// let der = try PrivateKeyPEM.decode(text.span.bytes, password: password.span.bytes)
/// let key = try P256.PrivateKey(derRepresentation: der.span.bytes)
/// ```
public enum PrivateKeyPEM {
    /// The first private key of a PEM text, decrypted if it has to be: PKCS #8's PrivateKeyInfo, or what the block's label says (SEC 1's
    /// ECPrivateKey, PKCS #1's RSAPrivateKey).
    ///
    /// - Parameters:
    ///   - text: The PEM text, other blocks and text around it ignored.
    ///   - password: The password's bytes; nil without one, which isn't an empty one.
    /// - Returns: The DER: a secret, to be cleared with ``secureZero(_:)-([UInt8])``.
    /// - Throws: ``BytesError/insufficientData`` if there's no private key; ``BytesError/mismatch`` if it needs a password, or another one;
    ///   ``BytesError/invalidValue`` for one that's malformed, or encrypted in a way this doesn't know.
    public static func decode(_ text: RawSpan, password: RawSpan?) throws(BytesError) -> [UInt8] {
        try erasingDeadStack { () throws(BytesError) in try read(text, password: password) }
    }

    private static func read(_ text: RawSpan, password: RawSpan?) throws(BytesError) -> [UInt8] {
        var offset = 0
        while let block = try PEM.block(in: text, from: &offset) {
            let label = text.extracting(block.label)
            let isEncrypted = label.bytesEqual("ENCRYPTED PRIVATE KEY".utf8Span.span.bytes)
            guard isEncrypted || label.bytesEqual("PRIVATE KEY".utf8Span.span.bytes) || label.bytesEqual("EC PRIVATE KEY".utf8Span.span.bytes)
                || label.bytesEqual("RSA PRIVATE KEY".utf8Span.span.bytes) else { continue }
            let body = text.extracting(block.body)
            guard !isEncrypted else {
                let der = try PEM.decodeBase64(body)
                return try decryptInfo(der.span.bytes, password: password)
            }
            // RFC 1421's headers, up to an empty line; Base64 has no colon.
            guard body.firstByteOffset(of: ":".utf8Span.span.bytes) != nil else { return try PEM.decodeBase64(body) }
            return try decryptTraditional(body, password: password)
        }
        throw .insufficientData
    }

    /// PKCS #8's PrivateKeyInfo out of an EncryptedPrivateKeyInfo.
    ///
    /// - Parameters:
    ///   - der: The EncryptedPrivateKeyInfo.
    ///   - password: The password's bytes; nil without one.
    /// - Returns: The DER: a secret.
    /// - Throws: As ``decode(_:password:)``.
    public static func decrypt(_ der: RawSpan, password: RawSpan?) throws(BytesError) -> [UInt8] {
        try erasingDeadStack { () throws(BytesError) in try decryptInfo(der, password: password) }
    }

    private static func decryptInfo(_ der: RawSpan, password: RawSpan?) throws(BytesError) -> [UInt8] {
        guard let password else { throw .mismatch }
        var secret = PasswordEncryption.Password(password)
        defer { secret.clear() }
        do {
            return try PasswordEncryption.decryptInfo(der, &secret)
        } catch {
            throw secret.reason(for: error)
        }
    }

    /// OpenSSL's older way: `DEK-Info: AES-256-CBC,IV` in the block's headers, the key from MD5 over the password and the IV's first half.
    private static func decryptTraditional(_ body: RawSpan, password: RawSpan?) throws(BytesError) -> [UInt8] {
        guard let password else { throw .mismatch }
        let name = "DEK-Info: ".utf8Span.span.bytes
        guard let start = body.firstByteOffset(of: name) else { throw .invalidValue }
        let info = body.extracting(droppingFirst: start &+ name.byteCount)
        guard let comma = info.firstByteOffset(of: ",".utf8Span.span.bytes), let end = info.firstByteOffset(of: "\n".utf8Span.span.bytes, from: comma) else { throw .invalidValue }
        let cipher = info.extracting(first: comma)
        let kind: PasswordEncryption.Cipher
        if cipher.bytesEqual("AES-128-CBC".utf8Span.span.bytes) {
            kind = .aes(keyByteCount: 16)
        } else if cipher.bytesEqual("AES-192-CBC".utf8Span.span.bytes) {
            kind = .aes(keyByteCount: 24)
        } else if cipher.bytesEqual("AES-256-CBC".utf8Span.span.bytes) {
            kind = .aes(keyByteCount: 32)
        } else if cipher.bytesEqual("DES-EDE3-CBC".utf8Span.span.bytes) {
            kind = .tripleDES
        } else {
            throw .invalidValue
        }
        let keyByteCount = kind.keyByteCount, ivByteCount = if case .aes = kind { 16 } else { 8 }
        var digits = info.extracting((comma &+ 1)..<end)
        if digits.byteCount == 2 &* ivByteCount &+ 1, digits.byte(at: 2 &* ivByteCount) == UInt8(ascii: "\r") { digits = digits.extracting(first: 2 &* ivByteCount) }
        guard digits.byteCount == 2 &* ivByteCount else { throw .invalidValue }
        var iv = InlineArray<16, UInt8>(repeating: 0)
        for index in 0..<(2 &* ivByteCount) {
            guard let digit = digits.byte(at: index).asciiHexDigitValue else { throw .invalidValue }
            iv[index / 2] = iv[index / 2] << 4 | digit
        }
        // EVP_BytesToKey with one iteration: each digest over the one before, the password, and the salt.
        var key = InlineArray<48, UInt8>(repeating: 0)
        var span = key.mutableSpan
        var whole = MutableRawSpan(mutating: &span)
        defer { secureZero(&whole) }
        var offset = 0
        while offset < keyByteCount {
            var hash = MD5()
            hash.update(whole.bytes.extracting(max(0, offset &- 16)..<offset))
            hash.update(password)
            hash.update(iv.span.bytes.extracting(first: 8))
            var room = whole._mutatingExtracting(offset..<(offset &+ 16))
            hash.finalize(into: &room)
            // (It read the password.)
            secureZero(&hash)
            offset &+= 16
        }
        let ciphertext = try PEM.decodeBase64(info.extracting(droppingFirst: end))
        return try PasswordEncryption.decryptCBC(ciphertext.span.bytes, kind, key: whole.bytes.extracting(first: keyByteCount), iv: iv.span.bytes.extracting(first: ivByteCount))
    }
}
