import Bytes
package import BytesCrypto
import BytesTestSupport
package import BytesTLS
import Foundation
import Security

// A TLS 1.3 server in memory, for the client's tests: from the same key schedule and record protection, its messages
// made one at a time, so a test can change, drop, repeat, or reorder any of them.

/// What signs a server's CertificateVerify, with a certificate for its key (unsigned: the handshake doesn't check that).
package struct ServerIdentity: Sendable {
    package enum Kind: CaseIterable, Sendable {
        case p256, p384, p521, ed25519, rsaSHA256, rsaSHA384, rsaSHA512, rsaPSSKeySHA256
    }

    package let kind: Kind
    package let certificate: [UInt8]
    let p256: P256.PrivateKey?
    let p384: P384.PrivateKey?
    let p521: P521.PrivateKey?
    let ed25519: Ed25519.PrivateKey?

    /// An RSA-2048 key, once for all tests (never in a keychain).
    nonisolated(unsafe) static let rsaKey: SecKey = {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as [CFString: Any]
        return SecKeyCreateRandomKey(attributes as CFDictionary, nil)!
    }()

    static let rsaPrivateKey: RSA.PrivateKey = {
        let pkcs1 = [UInt8](SecKeyCopyExternalRepresentation(rsaKey, nil)! as Data)
        return try! RSA.PrivateKey(derRepresentation: pkcs1.span.bytes)
    }()

    package static let all: [Kind: ServerIdentity] = Dictionary(uniqueKeysWithValues: Kind.allCases.map { ($0, ServerIdentity($0)) })

    package init(_ kind: Kind, keyUsage: [UInt8]? = nil) {
        self.kind = kind
        var p256: P256.PrivateKey?, p384: P384.PrivateKey?, p521: P521.PrivateKey?, ed25519: Ed25519.PrivateKey?
        let info: [UInt8]
        switch kind {
        case .p256:
            p256 = try! P256.PrivateKey(rawRepresentation: [UInt8](repeating: 0x25, count: 32).span.bytes)
            info = p256!.publicKey.derRepresentation
        case .p384:
            p384 = try! P384.PrivateKey(rawRepresentation: [UInt8](repeating: 0x38, count: 48).span.bytes)
            info = p384!.publicKey.derRepresentation
        case .p521:
            p521 = try! P521.PrivateKey(rawRepresentation: ([0] + [UInt8](repeating: 0x52, count: 65)).span.bytes)
            info = p521!.publicKey.derRepresentation
        case .ed25519:
            ed25519 = try! Ed25519.PrivateKey(rawRepresentation: [UInt8](repeating: 0x19, count: 32).span.bytes)
            info = hex("302a300506032b6570032100") + ed25519!.publicKey.rawRepresentation // RFC 8410, 4.
        case .rsaSHA256, .rsaSHA384, .rsaSHA512:
            let pkcs1 = [UInt8](SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(Self.rsaKey)!, nil)! as Data)
            info = try! RSA.PublicKey(derRepresentation: pkcs1.span.bytes).derRepresentation
        case .rsaPSSKeySHA256:
            // The same key, named as one for PSS only: another algorithm, without parameters (RFC 4055, 1.2).
            let pkcs1 = [UInt8](SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(Self.rsaKey)!, nil)! as Data)
            let bits = [0x03, 0x82, UInt8((pkcs1.count + 1) >> 8), UInt8(truncatingIfNeeded: pkcs1.count + 1), 0] + pkcs1
            let contents = hex("300b06092a864886f70d01010a") + bits
            info = [0x30, 0x82, UInt8(contents.count >> 8), UInt8(truncatingIfNeeded: contents.count)] + contents
        }
        self.p256 = p256
        self.p384 = p384
        self.p521 = p521
        self.ed25519 = ed25519
        certificate = Self.certificate(subjectPublicKeyInfo: info, keyUsage: keyUsage)
    }

    package var scheme: TLSSignatureScheme {
        switch kind {
        case .p256: .ecdsaP256SHA256
        case .p384: .ecdsaP384SHA384
        case .p521: .ecdsaP521SHA512
        case .ed25519: .ed25519
        case .rsaSHA256: .rsaPSSSHA256
        case .rsaSHA384: .rsaPSSSHA384
        case .rsaSHA512: .rsaPSSSHA512
        case .rsaPSSKeySHA256: .rsaPSSKeySHA256
        }
    }

    package func signature(of message: [UInt8]) -> [UInt8] {
        func rsa(_ algorithm: SecKeyAlgorithm) -> [UInt8] {
            [UInt8](SecKeyCreateSignature(Self.rsaKey, algorithm, Data(message) as CFData, nil)! as Data)
        }
        return switch kind {
        case .p256: p256!.signature(for: message.span.bytes).derRepresentation
        case .p384: p384!.signature(for: message.span.bytes).derRepresentation
        case .p521: p521!.signature(for: message.span.bytes).derRepresentation
        case .ed25519: ed25519!.signature(for: message.span.bytes).bytes
        case .rsaSHA256, .rsaPSSKeySHA256: rsa(.rsaSignatureMessagePSSSHA256)
        case .rsaSHA384: rsa(.rsaSignatureMessagePSSSHA384)
        case .rsaSHA512: rsa(.rsaSignatureMessagePSSSHA512)
        }
    }

    /// The client's side of it, for the kinds of key a client signs with, or nil. `others` go after its certificate.
    package func client(others: [[UInt8]] = []) -> TLSClientIdentity? {
        let key: TLSClientIdentity.PrivateKey? = p256.map { .p256($0) } ?? p384.map { .p384($0) } ?? p521.map { .p521($0) } ?? ed25519.map { .ed25519($0) }
            ?? (kind == .rsaPSSKeySHA256 ? nil : .rsa(Self.rsaPrivateKey))
        return key.map { try! TLSClientIdentity(certificateChain: [certificate] + others, key: $0) }
    }

    /// Whether `signature` is this key's, over `message`.
    package func verifies(_ signature: [UInt8], of message: [UInt8]) -> Bool {
        func rsa(_ algorithm: SecKeyAlgorithm) -> Bool {
            SecKeyVerifySignature(SecKeyCopyPublicKey(Self.rsaKey)!, algorithm, Data(message) as CFData, Data(signature) as CFData, nil)
        }
        return switch kind {
        case .p256: (try? P256.Signature(derRepresentation: signature.span.bytes)).map { p256!.publicKey.isValidSignature($0, for: message.span.bytes) } ?? false
        case .p384: (try? P384.Signature(derRepresentation: signature.span.bytes)).map { p384!.publicKey.isValidSignature($0, for: message.span.bytes) } ?? false
        case .ed25519: ed25519!.publicKey.isValidSignature(signature.span.bytes, for: message.span.bytes)
        case .p521: (try? P521.Signature(derRepresentation: signature.span.bytes)).map { p521!.publicKey.isValidSignature($0, for: message.span.bytes) } ?? false
        case .rsaSHA256: rsa(.rsaSignatureMessagePSSSHA256)
        case .rsaSHA384: rsa(.rsaSignatureMessagePSSSHA384)
        case .rsaSHA512: rsa(.rsaSignatureMessagePSSSHA512)
        case .rsaPSSKeySHA256: false
        }
    }

    /// PKCS #1 v1.5, which TLS 1.3 forbids here.
    package static func forbiddenSignature(of message: [UInt8]) -> [UInt8] {
        [UInt8](SecKeyCreateSignature(rsaKey, .rsaSignatureMessagePKCS1v15SHA256, Data(message) as CFData, nil)! as Data)
    }

    /// The smallest X.509 certificate around a key: names empty, the signature a zero byte.
    package static func certificate(subjectPublicKeyInfo: [UInt8], keyUsage: [UInt8]? = nil) -> [UInt8] {
        func der(_ tag: UInt8, _ contents: [UInt8]...) -> [UInt8] {
            let contents = Array(contents.joined())
            let length: [UInt8] = switch contents.count {
            case ..<128: [UInt8(contents.count)]
            case ..<256: [0x81, UInt8(contents.count)]
            default: [0x82, UInt8(contents.count >> 8), UInt8(truncatingIfNeeded: contents.count)]
            }
            return [tag] + length + contents
        }
        let algorithm = der(0x30, hex("06082a8648ce3d040302"))
        let validity = der(0x30, der(0x17, Array("260101000000Z".utf8)), der(0x17, Array("360101000000Z".utf8)))
        let name = der(0x30, der(0x31, der(0x30, der(0x06, [0x55, 0x04, 0x03]), der(0x0C, Array("test".utf8)))))
        var extensions: [UInt8] = []
        if let keyUsage {
            extensions = der(0xA3, der(0x30, der(0x30, der(0x06, [0x55, 0x1D, 0x0F]), der(0x01, [0xFF]), der(0x04, der(0x03, keyUsage)))))
        }
        let toBeSigned = der(0x30, der(0xA0, der(0x02, [2])), der(0x02, [1]), algorithm, name, validity, name, subjectPublicKeyInfo, extensions)
        return der(0x30, toBeSigned, algorithm, der(0x03, [0, 0]))
    }
}

package struct TestServer {
    package struct Options: Sendable {
        package var suite = TLSCipherSuite.aes128GCMSHA256
        package var group = TLSNamedGroup.x25519
        package var identity = ServerIdentity.Kind.p256
        /// The protocol EncryptedExtensions names.
        package var applicationProtocol: String?
        package var requestsCertificate = false
        /// The signature schemes it asks for.
        package var requestedSchemes: [TLSSignatureScheme] = [.ecdsaP256SHA256]
        /// Whose certificate it expects, and what follows it; nil for none.
        package var client: (kind: ServerIdentity.Kind, others: [[UInt8]])?
        /// The cookie a HelloRetryRequest carries.
        package var cookie: [UInt8]?
        /// QUIC's, in EncryptedExtensions.
        package var transportParameters: [UInt8]?
        /// Changes a message's bytes before they're hashed, signed over, and sent: what a server that means it would do.
        package var edit: (@Sendable (TLSHandshakeType, inout [UInt8]) -> Void)?
        /// The sessions it goes on with when a client offers their tickets.
        package var sessions: [TestSession] = []
        /// The identity ServerHello selects, whatever was offered.
        package var selectedIdentity: UInt16?
        /// Whether the flight of a resumed handshake has a certificate all the same.
        package var sendsCertificateAnyway = false
        /// early_data's contents in EncryptedExtensions: empty ones take the early data.
        package var earlyDataAnswer: [UInt8]?

        package init() {}
    }

    package var options: Options
    package var transcript: TLSTranscript
    package var schedule: TLSKeySchedule
    /// The key exchange's, for `SecretScan`.
    package private(set) var sharedSecret: [UInt8] = []
    package var clientHandshake: TLSSecret?
    package var serverHandshake: TLSSecret?
    /// What protects the client's early data, if it resumed a session.
    package var clientEarly: TLSSecret?
    package var clientApplication: TLSSecret?
    package var serverApplication: TLSSecret?
    /// The session the client resumed.
    package var resumed: TestSession?
    /// What tickets are made from, once the client's last flight is known.
    var resumptionSecret: TLSSecret?

    package init(_ options: Options = Options()) {
        self.options = options
        transcript = TLSTranscript(suite: options.suite)
        schedule = TLSKeySchedule(suite: options.suite)
    }

    /// A ClientHello's fields, as a server reads them.
    package struct Offer {
        package var sessionID: [UInt8] = []
        package var random: [UInt8] = []
        package var suites: [UInt16] = []
        package var extensions: [(type: UInt16, contents: [UInt8])] = []
        package var shares: [UInt16: [UInt8]] = [:]

        package init(_ message: [UInt8]) throws {
            precondition(message[0] == TLSHandshakeType.clientHello.rawValue)
            var header = TLSMessageReader(message.span.bytes)
            _ = try header.bytes(1)
            var reader = try TLSMessageReader(header.vector(Byte3.self))
            try header.expectEnd()
            guard try reader.uint16() == 0x0303 else { throw TLSAlert.illegalParameter }
            random = try [UInt8](copying: reader.bytes(32))
            sessionID = try [UInt8](copying: reader.vector(Byte.self))
            var list = try TLSMessageReader(reader.vector(Byte2.self))
            while !list.isAtEnd {
                try suites.append(list.uint16())
            }
            guard try [UInt8](copying: reader.vector(Byte.self)) == [0] else { throw TLSAlert.illegalParameter }
            var block = try TLSMessageReader(reader.vector(Byte2.self))
            try reader.expectEnd()
            while !block.isAtEnd {
                let type = try block.uint16()
                let contents = try [UInt8](copying: block.vector(Byte2.self))
                extensions.append((type, contents))
                guard type == TLSExtensionType.keyShare else { continue }
                var outer = TLSMessageReader(contents.span.bytes)
                var entries = try TLSMessageReader(outer.vector(Byte2.self))
                while !entries.isAtEnd {
                    let group = try entries.uint16()
                    shares[group] = try [UInt8](copying: entries.vector(Byte2.self))
                }
            }
        }

        package subscript(_ type: UInt16) -> [UInt8]? { extensions.first { $0.type == type }?.contents }
    }

    /// A message as sent, `options.edit` applied, added to the transcript.
    private mutating func message(_ type: TLSHandshakeType, _ body: (inout [UInt8]) -> Void) -> [UInt8] {
        var message: [UInt8] = []
        message.appendMessage(type, body)
        options.edit?(type, &message)
        transcript.add(message.span.bytes)
        return message
    }

    /// A HelloRetryRequest for `options.group` (unless the client sent its share), with `options.cookie`.
    package mutating func helloRetryRequest(for clientHello: [UInt8]) throws -> [UInt8] {
        let offer = try Offer(clientHello)
        var first = TLSTranscript(suite: options.suite)
        first.add(clientHello.span.bytes)
        let hash = first.hash
        transcript.add([254, 0, 0, UInt8(options.suite.hashByteCount)].span.bytes)
        transcript.add(hash.bytes)
        let (group, cookie, suite) = (options.group, options.cookie, options.suite)
        return message(.serverHello) { body in
            body.append(bigEndian: 0x0303)
            body.append(copying: TLSClientHandshake.helloRetryRequestRandom.span.bytes)
            body.append(sectionPrefixedBy: UInt8.self) { $0 += offer.sessionID }
            body.append(bigEndian: suite.rawValue)
            body.append(0)
            body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { extensions in
                extensions.appendExtension(TLSExtensionType.supportedVersions) { $0.append(bigEndian: 0x0304) }
                if offer.shares[group.rawValue] == nil {
                    extensions.appendExtension(TLSExtensionType.keyShare) { $0.append(bigEndian: group.rawValue) }
                }
                if let cookie {
                    extensions.appendExtension(TLSExtensionType.cookie) { contents in contents.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0 += cookie } }
                }
            }
        }
    }

    /// ServerHello, and the handshake's secrets.
    package mutating func serverHello(for clientHello: [UInt8]) throws -> [UInt8] {
        let offer = try Offer(clientHello)
        resumed = try session(offered: offer, clientHello)
        if let resumed { schedule = TLSKeySchedule(suite: options.suite, preSharedKey: resumed.key.span.bytes) }
        let selected = options.selectedIdentity ?? (resumed == nil ? nil : 0)
        transcript.add(clientHello.span.bytes)
        let helloHash = transcript.hash
        if resumed != nil { clientEarly = schedule.secret("c e traffic", transcriptHash: helloHash.bytes) }
        let peer = offer.shares[options.group.rawValue]!
        let share: [UInt8], secret: [UInt8]
        switch options.group {
        case .x25519MLKEM768:
            // The client's share is its encapsulation key and its X25519 key; the answer a ciphertext and an X25519 key.
            guard peer.count == 1216 else { throw TLSAlert.illegalParameter }
            let key = X25519.PrivateKey()
            let (theirs, other) = (Array(peer[..<1184]), Array(peer[1184...]))
            let encapsulated = try MLKEM768.PublicKey(rawRepresentation: theirs.span.bytes).encapsulate()
            share = encapsulated.ciphertext.bytes + key.publicKey.rawRepresentation
            secret = try encapsulated.sharedSecret.bytes + key.sharedSecret(with: X25519.PublicKey(rawRepresentation: other.span.bytes)).bytes
        case .x25519:
            let key = X25519.PrivateKey()
            share = key.publicKey.rawRepresentation
            secret = try key.sharedSecret(with: X25519.PublicKey(rawRepresentation: peer.span.bytes)).bytes
        case .secp256r1:
            let key = P256.PrivateKey()
            share = key.publicKey.x963Representation
            secret = try key.sharedSecret(with: P256.PublicKey(x963Representation: peer.span.bytes)).bytes
        case .secp384r1:
            let key = P384.PrivateKey()
            share = key.publicKey.x963Representation
            secret = try key.sharedSecret(with: P384.PublicKey(x963Representation: peer.span.bytes)).bytes
        case .secp521r1:
            let key = P521.PrivateKey()
            share = key.publicKey.x963Representation
            secret = try key.sharedSecret(with: P521.PublicKey(x963Representation: peer.span.bytes)).bytes
        }
        let (group, suite) = (options.group, options.suite)
        let hello = message(.serverHello) { body in
            body.append(bigEndian: 0x0303)
            body += (0..<32).map { UInt8($0 * 7 + 1) }
            body.append(sectionPrefixedBy: UInt8.self) { $0 += offer.sessionID }
            body.append(bigEndian: suite.rawValue)
            body.append(0)
            body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { extensions in
                extensions.appendExtension(TLSExtensionType.supportedVersions) { $0.append(bigEndian: 0x0304) }
                extensions.appendExtension(TLSExtensionType.keyShare) { contents in
                    contents.append(bigEndian: group.rawValue)
                    contents.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0 += share }
                }
                if let selected { extensions.appendExtension(TLSExtensionType.preSharedKey) { $0.append(bigEndian: selected) } }
            }
        }
        let keyMaterial = secret // A span of a `let` set in a switch doesn't compile.
        sharedSecret = secret
        schedule.addSharedSecret(keyMaterial.span.bytes)
        let hash = transcript.hash
        clientHandshake = schedule.secret("c hs traffic", transcriptHash: hash.bytes)
        serverHandshake = schedule.secret("s hs traffic", transcriptHash: hash.bytes)
        return hello
    }

    package mutating func encryptedExtensions() -> [UInt8] {
        let options = options
        return message(.encryptedExtensions) { body in
            body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { extensions in
                if let name = options.applicationProtocol {
                    extensions.appendExtension(TLSExtensionType.applicationLayerProtocolNegotiation) { contents in
                        contents.append(sectionPrefixedBy: Byte2.self, .bigEndian) { list in list.append(sectionPrefixedBy: UInt8.self) { $0 += Array(name.utf8) } }
                    }
                }
                if let parameters = options.transportParameters {
                    extensions.appendExtension(TLSExtensionType.quicTransportParameters) { $0 += parameters }
                }
                if let answer = options.earlyDataAnswer { extensions.appendExtension(TLSExtensionType.earlyData) { $0 += answer } }
            }
        }
    }

    package mutating func certificateRequest() -> [UInt8] {
        let schemes = options.requestedSchemes
        return message(.certificateRequest) { body in
            body.append(0)
            body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { extensions in
                extensions.appendExtension(TLSExtensionType.signatureAlgorithms) { contents in
                    contents.append(sectionPrefixedBy: Byte2.self, .bigEndian) { list in
                        for scheme in schemes {
                            list.append(bigEndian: scheme.rawValue)
                        }
                    }
                }
            }
        }
    }

    package mutating func certificate() -> [UInt8] {
        let certificate = ServerIdentity.all[options.identity]!.certificate
        return message(.certificate) { body in
            body.append(0)
            body.append(sectionPrefixedBy: Byte3.self, .bigEndian) { list in
                // The leaf, and something after it: the chain is the caller's to judge.
                for entry in [certificate, [0x30, 0x00]] {
                    list.append(sectionPrefixedBy: Byte3.self, .bigEndian) { $0 += entry }
                    list.append(sectionPrefixedBy: Byte2.self, .bigEndian) { _ in }
                }
            }
        }
    }

    /// What CertificateVerify signs now.
    package var signedContent: [UInt8] {
        let hash = transcript.hash
        let content = TLSClientHandshake.verifiedContent(transcriptHash: hash.bytes)
        return Array(content.bytes.bytes.prefix(content.count))
    }

    package mutating func certificateVerify(scheme: UInt16? = nil, signature: [UInt8]? = nil) -> [UInt8] {
        let identity = ServerIdentity.all[options.identity]!
        let signature = signature ?? identity.signature(of: signedContent)
        return message(.certificateVerify) { body in
            body.append(bigEndian: scheme ?? identity.scheme.rawValue)
            body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0 += signature }
        }
    }

    /// Finished, and the application's secrets.
    package mutating func finished() -> [UInt8] {
        let hash = transcript.hash
        let data = serverHandshake!.finishedKey.verifyData(transcriptHash: hash.bytes)
        let finished = message(.finished) { $0 += data.array }
        schedule.finishHandshakeSecrets()
        let end = transcript.hash
        clientApplication = schedule.secret("c ap traffic", transcriptHash: end.bytes)
        serverApplication = schedule.secret("s ap traffic", transcriptHash: end.bytes)
        // The client's EndOfEarlyData, which a test looks at itself, comes before its Finished.
        // (QUIC has none: RFC 9001, 8.3.)
        if options.earlyDataAnswer != nil, options.transportParameters == nil { transcript.add([TLSHandshakeType.endOfEarlyData.rawValue, 0, 0, 0].span.bytes) }
        return finished
    }

    /// The flight after ServerHello, message by message.
    package mutating func flight() -> [[UInt8]] {
        var messages = [encryptedExtensions()]
        if resumed != nil, !options.sendsCertificateAnyway { return messages + [finished()] }
        if options.requestsCertificate { messages.append(certificateRequest()) }
        messages.append(certificate())
        messages.append(certificateVerify())
        messages.append(finished())
        return messages
    }

    /// Checks the client's last flight: Certificate if one was asked for, with CertificateVerify unless it's empty, and Finished.
    package func accepts(_ flight: [UInt8]) -> Bool {
        var transcript = transcript
        var rest = flight[...]
        if options.requestsCertificate {
            let identity = options.client.map { ServerIdentity.all[$0.kind]! }
            var expected: [UInt8] = []
            expected.appendMessage(.certificate) { body in
                body.append(0)
                body.append(sectionPrefixedBy: Byte3.self, .bigEndian) { list in
                    for certificate in identity.map({ [$0.certificate] + options.client!.others }) ?? [] {
                        list.append(sectionPrefixedBy: Byte3.self, .bigEndian) { $0 += certificate }
                        list += [0, 0]
                    }
                }
            }
            guard rest.starts(with: expected) else { return false }
            rest = rest.dropFirst(expected.count)
            transcript.add(expected.span.bytes)
            if let identity {
                let hash = transcript.hash
                let content = [UInt8](repeating: 0x20, count: 64) + Array("TLS 1.3, client CertificateVerify\0".utf8) + hash.array
                guard let count = identity.checkedCertificateVerify(rest, of: content) else { return false }
                transcript.add(Array(rest.prefix(count)).span.bytes)
                rest = rest.dropFirst(count)
            }
        }
        let hash = transcript.hash
        let expected = clientHandshake!.finishedKey.verifyData(transcriptHash: hash.bytes).array
        return Array(rest) == [TLSHandshakeType.finished.rawValue, 0, 0, UInt8(expected.count)] + expected
    }
}

package extension InlineArray where Element == UInt8 {
    var bytes: [UInt8] { (0..<count).map { self[$0] } }
}

extension ServerIdentity {
    /// The size of the CertificateVerify `messages` start with, or nil if it isn't this key's signature of `content`.
    func checkedCertificateVerify(_ messages: ArraySlice<UInt8>, of content: [UInt8]) -> Int? {
        let bytes = Array(messages)
        guard bytes.count > 8, bytes[0] == TLSHandshakeType.certificateVerify.rawValue else { return nil }
        let count = Int(bytes[6]) << 8 | Int(bytes[7])
        guard Int(bytes[2]) << 8 | Int(bytes[3]) == count + 4, bytes.count >= 8 + count,
              UInt16(bytes[4]) << 8 | UInt16(bytes[5]) == scheme.rawValue, verifies(Array(bytes[8..<(8 + count)]), of: content) else { return nil }
        return 8 + count
    }
}

package extension TLSSecret {
    var array: [UInt8] { [UInt8](copying: bytes) }
}

/// One direction's records at the server, or a test's.
package struct TestRecords {
    package var protection: TLSRecordProtection

    package init(_ secret: TLSSecret) { protection = TLSRecordProtection(secret: secret) }

    package mutating func seal(_ content: [UInt8], _ type: TLSContentType = .applicationData, padding: Int = 0) -> [UInt8] {
        var record = [UInt8](repeating: 0, count: TLSRecord.size(content: content.count, padding: padding))
        var span = record.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        _ = try! protection.seal(content.span.bytes, type: type, padding: padding, into: &raw)
        return record
    }

    /// Opens the first record of `bytes` and removes it.
    package mutating func open(_ bytes: inout [UInt8]) throws -> (type: TLSContentType, content: [UInt8]) {
        let size = 5 + Int(bytes[3]) << 8 + Int(bytes[4])
        var output = [UInt8](repeating: 0, count: size)
        var span = output.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        let record = Array(bytes[..<size])
        let opened = try protection.open(header: record.span.bytes.extracting(first: 5), body: record.span.bytes.extracting(droppingFirst: 5), into: &raw)
        bytes.removeFirst(size)
        return (opened.type, Array(output.prefix(opened.count)))
    }

    package static func plain(_ type: TLSContentType, _ content: [UInt8]) -> [UInt8] {
        [type.rawValue, 3, 3, UInt8(content.count >> 8), UInt8(truncatingIfNeeded: content.count)] + content
    }
}
