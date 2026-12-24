package import Bytes
package import BytesCrypto

// The handshake's wire types (RFC 8446, 4 and B.3), and the two halves of reading and writing its messages: a reader
// whose every failure is `decode_error`, and length-prefixed vectors in a growing array.

/// A handshake message's type (RFC 8446, B.3).
package enum TLSHandshakeType: UInt8, Sendable, CaseIterable {
    case helloRequest = 0 // TLS 1.2's, as those at 12, 14, and 16.
    case clientHello = 1
    case serverHello = 2
    case newSessionTicket = 4
    case endOfEarlyData = 5
    case encryptedExtensions = 8
    case certificate = 11
    case serverKeyExchange = 12
    case certificateRequest = 13
    case serverHelloDone = 14
    case certificateVerify = 15
    case certificateStatus = 22
    case clientKeyExchange = 16
    case finished = 20
    case keyUpdate = 24
    /// Stands for the first ClientHello in the transcript after a HelloRetryRequest; never sent.
    case messageHash = 254
}

/// The extensions this client sends, reads, or refuses for where they appear.
package enum TLSExtensionType {
    package static var serverName: UInt16 { 0 }
    package static var statusRequest: UInt16 { 5 }
    package static var supportedGroups: UInt16 { 10 }
    package static var ecPointFormats: UInt16 { 11 }
    package static var signatureAlgorithms: UInt16 { 13 }
    package static var applicationLayerProtocolNegotiation: UInt16 { 16 }
    package static var extendedMasterSecret: UInt16 { 23 }
    package static var sessionTicket: UInt16 { 35 } // TLS 1.2's.
    package static var preSharedKey: UInt16 { 41 }
    package static var earlyData: UInt16 { 42 }
    package static var supportedVersions: UInt16 { 43 }
    package static var cookie: UInt16 { 44 }
    package static var pskKeyExchangeModes: UInt16 { 45 }
    package static var keyShare: UInt16 { 51 }
    package static var quicTransportParameters: UInt16 { 57 }
    package static var renegotiationInfo: UInt16 { 0xFF01 }

    /// Whether RFC 8446 (4.2) and the registry allow `type` in EncryptedExtensions: server_name, max_fragment_length,
    /// supported_groups, use_srtp, heartbeat, ALPN, the certificate types, record_size_limit, early_data, and QUIC's.
    static func isAllowedInEncryptedExtensions(_ type: UInt16) -> Bool {
        switch type {
        case 0, 1, 10, 14, 15, 16, 19, 20, 28, 42, 57: true
        default: false
        }
    }
}

/// The key exchange groups there are (RFC 8446, 4.2.7), most wanted first.
public enum TLSNamedGroup: UInt16, Sendable, CaseIterable {
    /// ML-KEM-768 with X25519 (draft-ietf-tls-ecdhe-mlkem): a key, and a secret, of both, ML-KEM's part first. TLS 1.3 only.
    case x25519MLKEM768 = 0x11EC
    case x25519 = 0x001D
    case secp256r1 = 0x0017
    case secp384r1 = 0x0018
    case secp521r1 = 0x0019
}

/// The signature schemes there are (RFC 8446, 4.2.3), most wanted first.
public enum TLSSignatureScheme: UInt16, Sendable, CaseIterable {
    /// ECDSA, each curve with its hash. (TLS 1.2 has any curve with any of the hashes.)
    case ecdsaP256SHA256 = 0x0403
    /// RSASSA-PSS by a key of any use.
    case rsaPSSSHA256 = 0x0804
    case ecdsaP384SHA384 = 0x0503
    case rsaPSSSHA384 = 0x0805
    case rsaPSSSHA512 = 0x0806
    case ed25519 = 0x0807
    case ecdsaP521SHA512 = 0x0603
    /// The same by a key that signs only with PSS (`id-RSASSA-PSS`).
    case rsaPSSKeySHA256 = 0x0809
    case rsaPSSKeySHA384 = 0x080A
    case rsaPSSKeySHA512 = 0x080B
    /// PKCS #1 v1.5, for the signatures inside certificates, and TLS 1.2's ServerKeyExchange: RFC 8446 forbids it in CertificateVerify.
    case rsaPKCS1SHA256 = 0x0401
    case rsaPKCS1SHA384 = 0x0501
    case rsaPKCS1SHA512 = 0x0601

    /// The hash it signs with. (Ed25519 has its own inside it: SHA-512, over more than the message.)
    var digestAlgorithm: RSA.DigestAlgorithm {
        switch self {
        case .ecdsaP256SHA256, .rsaPSSSHA256, .rsaPSSKeySHA256, .rsaPKCS1SHA256: .sha256
        case .ecdsaP384SHA384, .rsaPSSSHA384, .rsaPSSKeySHA384, .rsaPKCS1SHA384: .sha384
        case .ecdsaP521SHA512, .rsaPSSSHA512, .rsaPSSKeySHA512, .rsaPKCS1SHA512, .ed25519: .sha512
        }
    }

    /// The kind of RSA key it's for: one that signs only with PSS has its own schemes.
    var rsaKeyAlgorithm: ASN1ObjectIdentifier {
        switch self {
        case .rsaPSSKeySHA256, .rsaPSSKeySHA384, .rsaPSSKeySHA512: .rsassaPSS
        default: .rsaEncryption
        }
    }

    var isPKCS1: Bool { self == .rsaPKCS1SHA256 || self == .rsaPKCS1SHA384 || self == .rsaPKCS1SHA512 }
}

/// A cursor over a message's body: every read past its end is `decode_error`.
package struct TLSMessageReader: ~Copyable, ~Escapable {
    var reader: BigEndianBytesReader

    @_lifetime(copy bytes)
    package init(_ bytes: RawSpan) {
        reader = BigEndianBytesReader(bytes)
    }

    package var isAtEnd: Bool { reader.isAtEnd }

    @_lifetime(self: copy self)
    package mutating func uint8() throws(TLSAlert) -> UInt8 {
        do throws(BytesError) { return try reader.read(UInt8.self) } catch { throw .decodeError }
    }

    @_lifetime(self: copy self)
    package mutating func uint16() throws(TLSAlert) -> UInt16 {
        do throws(BytesError) { return try reader.read(UInt16.self) } catch { throw .decodeError }
    }

    /// The next `count` bytes.
    @_lifetime(copy self)
    package mutating func bytes(_ count: Int) throws(TLSAlert) -> RawSpan {
        do throws(BytesError) { return try reader.readSection(byteCount: count).span } catch { throw .decodeError }
    }

    /// A vector whose length comes first, in as many bytes as `L` has.
    @_lifetime(copy self)
    package mutating func vector<L: ByteGroup>(_ length: L.Type) throws(TLSAlert) -> RawSpan {
        do throws(BytesError) { return try reader.read(bytesPrefixedBy: L.self) } catch { throw .decodeError }
    }

    /// A vector whose length comes first, in one byte (which isn't a `ByteGroup`).
    @_lifetime(copy self)
    package mutating func vector(_: Byte.Type) throws(TLSAlert) -> RawSpan {
        try bytes(Int(uint8()))
    }

    /// Fails unless everything was read.
    package func expectEnd() throws(TLSAlert) {
        guard reader.isAtEnd else { throw .decodeError }
    }
}

extension TLSMessageReader {
    /// `CertificateStatus` (RFC 6066, 8): an OCSP response, the only kind there is.
    @_lifetime(copy self)
    mutating func certificateStatus() throws(TLSAlert) -> RawSpan {
        guard try uint8() == 1 else { throw .illegalParameter }
        let response = try vector(Byte3.self)
        guard !response.isEmpty else { throw .decodeError }
        try expectEnd()
        return response
    }
}

/// An extension block's extensions, each type at most once.
struct TLSExtensionReader: ~Copyable, ~Escapable {
    var reader: TLSMessageReader
    /// The types so far. An array, and searched: a server sends two or three.
    var seen: [UInt16] = []

    /// The extensions of a block's contents (its length prefix read already).
    @_lifetime(copy bytes)
    init(_ bytes: RawSpan) {
        reader = TLSMessageReader(bytes)
    }

    /// The next extension's contents, its type in `type`, or nil at the block's end.
    @_lifetime(copy self)
    mutating func next(type: inout UInt16) throws(TLSAlert) -> RawSpan? {
        guard !reader.isAtEnd else { return nil }
        type = try reader.uint16()
        // RFC 8446, 4.2: no more than one extension of a type in a block. (64 is a local limit, which bounds the search.)
        guard !seen.contains(type), seen.count < 64 else { throw .illegalParameter }
        seen.append(type)
        return try reader.vector(Byte2.self)
    }
}

package extension [UInt8] {
    /// Appends a vector: its length in as many bytes as `L` has, big-endian, then what `body` appends.
    mutating func appendVector<L: ByteGroup>(_ length: L.Type, _ body: (inout [UInt8]) -> Void) {
        appendVector(lengthByteCount: L.byteCount, body)
    }

    /// Appends a vector whose length takes one byte (which isn't a `ByteGroup`).
    mutating func appendVector(_: Byte.Type, _ body: (inout [UInt8]) -> Void) {
        appendVector(lengthByteCount: 1, body)
    }

    private mutating func appendVector(lengthByteCount: Int, _ body: (inout [UInt8]) -> Void) {
        let start = count
        append(contentsOf: repeatElement(0, count: lengthByteCount))
        body(&self)
        let contents = count - start - lengthByteCount
        precondition(contents < 1 << (8 * lengthByteCount), "A vector too long for its length field")
        for index in 0..<lengthByteCount {
            self[start + index] = UInt8(truncatingIfNeeded: contents >> (8 * (lengthByteCount - 1 - index)))
        }
    }

    /// Appends a handshake message: its type, and its body's length and what `body` appends.
    mutating func appendMessage(_ type: TLSHandshakeType, _ body: (inout [UInt8]) -> Void) {
        append(type.rawValue)
        appendVector(Byte3.self, body)
    }

    /// Appends an extension: its type, and its contents' length and what `body` appends.
    mutating func appendExtension(_ type: UInt16, _ body: (inout [UInt8]) -> Void) {
        append(bigEndian: type)
        appendVector(Byte2.self, body)
    }

    mutating func append(bigEndian value: UInt16) {
        append(value, as: Byte2.self, .bigEndian)
    }
}
