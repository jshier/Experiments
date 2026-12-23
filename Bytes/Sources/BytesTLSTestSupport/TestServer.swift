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
        case p256, p384, rsaSHA256, rsaSHA384, rsaSHA512
    }

    package let kind: Kind
    package let certificate: [UInt8]
    let p256: P256.PrivateKey?
    let p384: P384.PrivateKey?

    /// An RSA-2048 key, once for all tests (never in a keychain).
    nonisolated(unsafe) static let rsaKey: SecKey = {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as [CFString: Any]
        return SecKeyCreateRandomKey(attributes as CFDictionary, nil)!
    }()

    package static let all: [Kind: ServerIdentity] = Dictionary(uniqueKeysWithValues: Kind.allCases.map { ($0, ServerIdentity($0)) })

    package init(_ kind: Kind, keyUsage: [UInt8]? = nil) {
        self.kind = kind
        var p256: P256.PrivateKey?, p384: P384.PrivateKey?
        let info: [UInt8]
        switch kind {
        case .p256:
            p256 = try! P256.PrivateKey(rawRepresentation: [UInt8](repeating: 0x25, count: 32).span.bytes)
            info = p256!.publicKey.derRepresentation
        case .p384:
            p384 = try! P384.PrivateKey(rawRepresentation: [UInt8](repeating: 0x38, count: 48).span.bytes)
            info = p384!.publicKey.derRepresentation
        case .rsaSHA256, .rsaSHA384, .rsaSHA512:
            let pkcs1 = [UInt8](SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(Self.rsaKey)!, nil)! as Data)
            info = try! RSA.PublicKey(derRepresentation: pkcs1.span.bytes).derRepresentation
        }
        self.p256 = p256
        self.p384 = p384
        certificate = Self.certificate(subjectPublicKeyInfo: info, keyUsage: keyUsage)
    }

    package var scheme: TLSSignatureScheme {
        switch kind {
        case .p256: .ecdsaP256SHA256
        case .p384: .ecdsaP384SHA384
        case .rsaSHA256: .rsaPSSSHA256
        case .rsaSHA384: .rsaPSSSHA384
        case .rsaSHA512: .rsaPSSSHA512
        }
    }

    package func signature(of message: [UInt8]) -> [UInt8] {
        func rsa(_ algorithm: SecKeyAlgorithm) -> [UInt8] {
            [UInt8](SecKeyCreateSignature(Self.rsaKey, algorithm, Data(message) as CFData, nil)! as Data)
        }
        return switch kind {
        case .p256: p256!.signature(for: message.span.bytes).derRepresentation
        case .p384: p384!.signature(for: message.span.bytes).derRepresentation
        case .rsaSHA256: rsa(.rsaSignatureMessagePSSSHA256)
        case .rsaSHA384: rsa(.rsaSignatureMessagePSSSHA384)
        case .rsaSHA512: rsa(.rsaSignatureMessagePSSSHA512)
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
        /// The cookie a HelloRetryRequest carries.
        package var cookie: [UInt8]?
        /// QUIC's, in EncryptedExtensions.
        package var transportParameters: [UInt8]?
        /// Changes a message's bytes before they're hashed, signed over, and sent: what a server that means it would do.
        package var edit: (@Sendable (TLSHandshakeType, inout [UInt8]) -> Void)?

        package init() {}
    }

    package var options: Options
    package var transcript: TLSTranscript
    package var schedule: TLSKeySchedule
    package var clientHandshake: TLSSecret?
    package var serverHandshake: TLSSecret?
    package var clientApplication: TLSSecret?
    package var serverApplication: TLSSecret?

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
            body.appendVector(Byte.self) { $0 += offer.sessionID }
            body.append(bigEndian: suite.rawValue)
            body.append(0)
            body.appendVector(Byte2.self) { extensions in
                extensions.appendExtension(TLSExtensionType.supportedVersions) { $0.append(bigEndian: 0x0304) }
                if offer.shares[group.rawValue] == nil {
                    extensions.appendExtension(TLSExtensionType.keyShare) { $0.append(bigEndian: group.rawValue) }
                }
                if let cookie {
                    extensions.appendExtension(TLSExtensionType.cookie) { contents in contents.appendVector(Byte2.self) { $0 += cookie } }
                }
            }
        }
    }

    /// ServerHello, and the handshake's secrets.
    package mutating func serverHello(for clientHello: [UInt8]) throws -> [UInt8] {
        let offer = try Offer(clientHello)
        transcript.add(clientHello.span.bytes)
        let peer = offer.shares[options.group.rawValue]!
        let share: [UInt8], secret: [UInt8]
        switch options.group {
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
        }
        let (group, suite) = (options.group, options.suite)
        let hello = message(.serverHello) { body in
            body.append(bigEndian: 0x0303)
            body += (0..<32).map { UInt8($0 * 7 + 1) }
            body.appendVector(Byte.self) { $0 += offer.sessionID }
            body.append(bigEndian: suite.rawValue)
            body.append(0)
            body.appendVector(Byte2.self) { extensions in
                extensions.appendExtension(TLSExtensionType.supportedVersions) { $0.append(bigEndian: 0x0304) }
                extensions.appendExtension(TLSExtensionType.keyShare) { contents in
                    contents.append(bigEndian: group.rawValue)
                    contents.appendVector(Byte2.self) { $0 += share }
                }
            }
        }
        let keyMaterial = secret // A span of a `let` set in a switch doesn't compile.
        schedule.addSharedSecret(keyMaterial.span.bytes)
        let hash = transcript.hash
        clientHandshake = schedule.secret("c hs traffic", transcriptHash: hash.bytes)
        serverHandshake = schedule.secret("s hs traffic", transcriptHash: hash.bytes)
        return hello
    }

    package mutating func encryptedExtensions() -> [UInt8] {
        let options = options
        return message(.encryptedExtensions) { body in
            body.appendVector(Byte2.self) { extensions in
                if let name = options.applicationProtocol {
                    extensions.appendExtension(TLSExtensionType.applicationLayerProtocolNegotiation) { contents in
                        contents.appendVector(Byte2.self) { list in list.appendVector(Byte.self) { $0 += Array(name.utf8) } }
                    }
                }
                if let parameters = options.transportParameters {
                    extensions.appendExtension(TLSExtensionType.quicTransportParameters) { $0 += parameters }
                }
            }
        }
    }

    package mutating func certificateRequest() -> [UInt8] {
        message(.certificateRequest) { body in
            body.append(0)
            body.appendVector(Byte2.self) { extensions in
                extensions.appendExtension(TLSExtensionType.signatureAlgorithms) { contents in
                    contents.appendVector(Byte2.self) { $0.append(bigEndian: 0x0403) }
                }
            }
        }
    }

    package mutating func certificate() -> [UInt8] {
        let certificate = ServerIdentity.all[options.identity]!.certificate
        return message(.certificate) { body in
            body.append(0)
            body.appendVector(Byte3.self) { list in
                // The leaf, and something after it: the chain is the caller's to judge.
                for entry in [certificate, [0x30, 0x00]] {
                    list.appendVector(Byte3.self) { $0 += entry }
                    list.appendVector(Byte2.self) { _ in }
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
            body.appendVector(Byte2.self) { $0 += signature }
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
        return finished
    }

    /// The flight after ServerHello, message by message.
    package mutating func flight() -> [[UInt8]] {
        var messages = [encryptedExtensions()]
        if options.requestsCertificate { messages.append(certificateRequest()) }
        messages.append(certificate())
        messages.append(certificateVerify())
        messages.append(finished())
        return messages
    }

    /// Checks the client's last flight: an empty Certificate if one was asked for, and Finished.
    package func accepts(_ flight: [UInt8]) -> Bool {
        var transcript = transcript
        var rest = flight[...]
        if options.requestsCertificate {
            let empty: [UInt8] = [TLSHandshakeType.certificate.rawValue, 0, 0, 4, 0, 0, 0, 0]
            guard rest.starts(with: empty) else { return false }
            rest = rest.dropFirst(empty.count)
            transcript.add(empty.span.bytes)
        }
        let hash = transcript.hash
        let expected = clientHandshake!.finishedKey.verifyData(transcriptHash: hash.bytes).array
        return Array(rest) == [TLSHandshakeType.finished.rawValue, 0, 0, UInt8(expected.count)] + expected
    }
}

package extension InlineArray where Element == UInt8 {
    var bytes: [UInt8] { (0..<count).map { self[$0] } }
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
