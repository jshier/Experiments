import Bytes

// QUIC version 1's packet protection (RFC 9001, 5): keys from TLS's traffic secrets with QUIC's labels, the packet
// number in the nonce, header protection, the Initial packets' secrets, key updates, and Retry's integrity tag. Here,
// not in BytesQUIC, for the key schedule's and ciphers' internals (ChaCha20's blocks, the AEAD chosen in place).

/// One direction's packet protection keys: the AEAD and the IV.
package struct QUICPacketKeys: Sendable {
    var aead: KeyedAEAD
    var iv = InlineArray<12, UInt8>(repeating: 0)

    /// The keys of a secret: a TLS traffic secret, or an Initial one.
    package init(secret: TLSSecret) {
        var key = InlineArray<32, UInt8>(repeating: 0)
        do {
            var span = key.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            var used = raw._mutatingExtracting(0..<secret.suite.keyByteCount)
            secret.expandLabel("quic key", context: RawSpan(), into: &used)
        }
        do {
            var span = iv.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            secret.expandLabel("quic iv", context: RawSpan(), into: &raw)
        }
        do {
            let keyBytes = key.span.bytes.extracting(first: secret.suite.keyByteCount)
            aead = switch secret.suite {
            case .aes128GCMSHA256, .aes256GCMSHA384: .aesGCM(AESGCM(key: keyBytes))
            case .chaCha20Poly1305SHA256: .chaCha20Poly1305(ChaCha20Poly1305(key: keyBytes))
            }
        }
        var span = key.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        secureZero(&raw)
    }

    /// The packet's nonce: the IV XOR its number.
    package func nonce(_ number: UInt64) -> InlineArray<12, UInt8> { perMessageNonce(iv, sequence: number) }

    /// Encrypts a packet's payload in place.
    ///
    /// - Parameters:
    ///   - payload: The frames.
    ///   - number: The packet's number, whole: never used twice with these keys.
    ///   - header: The header, packet number included, without header protection.
    /// - Returns: The tag that goes after the payload.
    package mutating func seal(_ payload: inout MutableRawSpan, number: UInt64, header: RawSpan) -> InlineArray<16, UInt8> {
        let nonce = nonce(number)
        return aead.seal(&payload, nonce: nonce.span.bytes, authenticating: header)
    }

    /// Decrypts a packet's payload in place, if its tag matches; leaves it as it was otherwise.
    ///
    /// - Returns: Whether it did.
    package mutating func open(_ payload: inout MutableRawSpan, number: UInt64, header: RawSpan, tag: RawSpan) -> Bool {
        let nonce = nonce(number)
        do throws(BytesError) {
            try aead.open(&payload, nonce: nonce.span.bytes, authenticating: header, tag: tag)
            return true
        } catch {
            return false
        }
    }
}

/// One direction's header protection (RFC 9001, 5.4): the key stays through key updates.
///
/// ```swift
/// var protection = QUICHeaderProtection(key: headerKey, suite: .aes128GCMSHA256)
/// let mask = protection.mask(sample: packet.extracting(sampleRange))
/// ```
public struct QUICHeaderProtection: Sendable {
    // Both ciphers' keys, not optionals or an enum: a mask is about 30 cycles of AES, and finding which case an optional holds, or
    // copying the key schedule out of it, was as long again.
    private let isAES: Bool
    /// The AES suites' key schedule; ChaCha20's suite has one of zeros it never uses.
    private let aes: AES
    /// ChaCha20's key; zeros for the AES suites.
    private let chaCha20Key: InlineArray<8, UInt32>

    /// The header protection key ("quic hp") itself.
    ///
    /// - Precondition: `key` is as long as the suite's AEAD's: 16 bytes, or 32.
    public init(key: RawSpan, suite: TLSCipherSuite) {
        precondition(key.byteCount == suite.keyByteCount, "A header protection key is as long as the AEAD's")
        switch suite {
        case .aes128GCMSHA256, .aes256GCMSHA384:
            isAES = true
            aes = AES(key: key)
            chaCha20Key = InlineArray(repeating: 0)
        case .chaCha20Poly1305SHA256:
            isAES = false
            let zeros = InlineArray<16, UInt8>(repeating: 0)
            aes = AES(key: zeros.span.bytes)
            chaCha20Key = ChaCha20Poly1305(key: key).key
        }
    }

    /// The key of a secret.
    package init(secret: TLSSecret) {
        var key = InlineArray<32, UInt8>(repeating: 0)
        do {
            var span = key.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            var used = raw._mutatingExtracting(0..<secret.suite.keyByteCount)
            secret.expandLabel("quic hp", context: RawSpan(), into: &used)
        }
        self.init(key: key.span.bytes.extracting(first: secret.suite.keyByteCount), suite: secret.suite)
        var span = key.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        secureZero(&raw)
    }

    /// The mask for a packet: byte 0 for the first byte's low bits, 1 to 4 for the packet number (the rest unused).
    ///
    /// - Parameter sample: 16 bytes of the encrypted payload, from 4 bytes after the packet number's start.
    /// - Precondition: `sample` is 16 bytes.
    public mutating func mask(sample: RawSpan) -> UInt64 {
        precondition(sample.byteCount == 16, "A header protection sample is 16 bytes")
        if isAES {
            let mask = aes.encryptOne(sample.load(fromByteOffset: 0, as: SIMD16<UInt8>.self))
            return UInt64(littleEndian: bitCast(mask, to: SIMD2<UInt64>.self)[0])
        }
        // ChaCha20's keystream, the sample's first word the counter and the rest the nonce: encrypting zeros.
        return ChaCha20.firstWords(
            key: chaCha20Key, counter: UInt32(littleEndian: sample.load(fromByteOffset: 0, as: UInt32.self)),
            nonce: (
                UInt32(littleEndian: sample.load(fromByteOffset: 4, as: UInt32.self)),
                UInt32(littleEndian: sample.load(fromByteOffset: 8, as: UInt32.self)),
                UInt32(littleEndian: sample.load(fromByteOffset: 12, as: UInt32.self))
            )
        )
    }
}

package extension TLSSecret {
    /// QUIC's next traffic secret, for a key update (RFC 9001, 6.1).
    var quicUpdated: TLSSecret {
        TLSSecret(suite: suite) { output in expandLabel("quic ku", context: RawSpan(), into: &output) }
    }
}

package extension TLSCipherSuite {
    /// The packets one key may encrypt (RFC 9001, 6.6).
    var quicConfidentialityLimit: UInt64 {
        switch self {
        case .aes128GCMSHA256, .aes256GCMSHA384: 1 << 23
        case .chaCha20Poly1305SHA256: 1 << 62 // More packets than a connection has.
        }
    }

    /// The packets that may fail to authenticate in one connection (RFC 9001, 6.6).
    var quicIntegrityLimit: UInt64 {
        switch self {
        case .aes128GCMSHA256, .aes256GCMSHA384: 1 << 52
        case .chaCha20Poly1305SHA256: 1 << 36
        }
    }
}

/// What QUIC version 1 fixes for packets before there are keys (RFC 9001, 5.2 and 5.8).
package enum QUICInitialProtection {
    private static var salt: InlineArray<20, UInt8> {
        [0x38, 0x76, 0x2C, 0xF7, 0xF5, 0x59, 0x34, 0xB3, 0x4D, 0x17, 0x9A, 0xE6, 0xA4, 0xC8, 0x0C, 0xAD, 0xCC, 0xBB, 0x7F, 0x0A]
    }

    /// The Initial packets' secrets.
    ///
    /// - Parameter connectionID: The destination connection ID of the client's first Initial packet (or of its first
    ///   after a Retry).
    package static func secrets(connectionID: RawSpan) -> (client: TLSSecret, server: TLSSecret) {
        let salt = salt
        let secret = TLSSecret(suite: .aes128GCMSHA256) { output in
            HKDF<SHA256>.extract(salt: salt.span.bytes, inputKeyMaterial: connectionID, into: &output)
        }
        return (
            TLSSecret(suite: .aes128GCMSHA256) { output in secret.expandLabel("client in", context: RawSpan(), into: &output) },
            TLSSecret(suite: .aes128GCMSHA256) { output in secret.expandLabel("server in", context: RawSpan(), into: &output) }
        )
    }

    /// A Retry packet's integrity tag.
    ///
    /// - Parameter pseudoPacket: The original destination connection ID, its length first, then the packet without its
    ///   tag.
    package static func retryTag(pseudoPacket: RawSpan) -> InlineArray<16, UInt8> {
        let key: InlineArray<16, UInt8> = [
            0xBE, 0x0C, 0x69, 0x0B, 0x9F, 0x66, 0x57, 0x5A, 0x1D, 0x76, 0x6B, 0x54, 0xE3, 0x68, 0xC8, 0x4E,
        ]
        let nonce: InlineArray<12, UInt8> = [0x46, 0x15, 0x99, 0xD3, 0x5D, 0x63, 0x2B, 0xF2, 0x23, 0x98, 0x25, 0xBB]
        var empty = MutableRawSpan()
        return AESGCM(key: key.span.bytes).seal(&empty, nonce: nonce.span.bytes, authenticating: pseudoPacket)
    }
}
