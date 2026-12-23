import Bytes
package import BytesCrypto
import BytesTestSupport
package import BytesTLS
import Foundation
import Security

// A TLS 1.2 server in memory, as `TestServer` is a TLS 1.3 one: its messages made one at a time, so a test can change, drop,
// repeat, or reorder any of them.

package extension ServerIdentity {
    /// What the key signs `message` as with `scheme`: an ECDSA key with either hash, as TLS 1.2 allows; an RSA one in either
    /// padding.
    func signature(of message: [UInt8], scheme: TLSSignatureScheme) -> [UInt8] {
        func rsaSignature(_ algorithm: SecKeyAlgorithm) -> [UInt8] {
            [UInt8](SecKeyCreateSignature(Self.rsaKey, algorithm, Data(message) as CFData, nil)! as Data)
        }
        func ecdsaSignature<H: HashFunction>(_ digest: [UInt8], _ hash: H.Type) -> [UInt8] {
            p256?.signature(digest: digest.span.bytes, hashedWith: hash).derRepresentation
                ?? p384!.signature(digest: digest.span.bytes, hashedWith: hash).derRepresentation
        }
        return switch scheme {
        case .ecdsaP256SHA256: ecdsaSignature(SHA256.hash(message.span.bytes).bytes, SHA256.self)
        case .ecdsaP384SHA384: ecdsaSignature(SHA384.hash(message.span.bytes).bytes, SHA384.self)
        case .rsaPSSSHA256: rsaSignature(.rsaSignatureMessagePSSSHA256)
        case .rsaPSSSHA384: rsaSignature(.rsaSignatureMessagePSSSHA384)
        case .rsaPSSSHA512: rsaSignature(.rsaSignatureMessagePSSSHA512)
        case .rsaPKCS1SHA256: rsaSignature(.rsaSignatureMessagePKCS1v15SHA256)
        case .rsaPKCS1SHA384: rsaSignature(.rsaSignatureMessagePKCS1v15SHA384)
        case .rsaPKCS1SHA512: rsaSignature(.rsaSignatureMessagePKCS1v15SHA512)
        }
    }

    var isECDSA: Bool { kind == .p256 || kind == .p384 }
}

package struct TLS12TestServer {
    package struct Options: Sendable {
        package var suite = TLS12CipherSuite.ecdheECDSAWithAES128GCMSHA256
        package var group = TLSNamedGroup.x25519
        package var identity = ServerIdentity.Kind.p256
        /// What ServerKeyExchange is signed with.
        package var scheme = TLSSignatureScheme.ecdsaP256SHA256
        package var applicationProtocol: String?
        package var requestsCertificate = false
        package var hasExtendedMasterSecret = true
        package var hasRenegotiationInfo = true
        /// The end of the random: a downgrade's mark.
        package var randomSuffix: [UInt8] = []
        /// Changes a message's bytes before they're hashed and sent.
        package var edit: (@Sendable (TLSHandshakeType, inout [UInt8]) -> Void)?

        package init() {}
    }

    package var options: Options
    package var transcript: TLSTranscript
    package private(set) var clientRandom = InlineArray<32, UInt8>(repeating: 0)
    package private(set) var serverRandom = InlineArray<32, UInt8>(repeating: 0)
    private var x25519 = X25519.PrivateKey()
    private var p256 = P256.PrivateKey()
    private var p384 = P384.PrivateKey()
    package private(set) var master: TLS12MasterSecret?
    package var keys: (client: TLSTrafficKeys, server: TLSTrafficKeys)?

    package init(_ options: Options = Options()) {
        self.options = options
        transcript = TLSTranscript(suite: options.suite.protection)
    }

    private mutating func message(_ type: TLSHandshakeType, _ body: (inout [UInt8]) -> Void) -> [UInt8] {
        var message: [UInt8] = []
        message.appendMessage(type, body)
        options.edit?(type, &message)
        transcript.add(message.span.bytes)
        return message
    }

    package mutating func serverHello(for clientHello: [UInt8]) throws -> [UInt8] {
        let offer = try TestServer.Offer(clientHello)
        transcript.add(clientHello.span.bytes)
        for index in 0..<32 {
            clientRandom[index] = offer.random[index]
            serverRandom[index] = UInt8(index * 5 + 3)
        }
        for (index, byte) in options.randomSuffix.enumerated() {
            serverRandom[32 - options.randomSuffix.count + index] = byte
        }
        let (options, random) = (options, serverRandom)
        return message(.serverHello) { body in
            body.append(bigEndian: 0x0303)
            body.append(copying: random.span.bytes)
            body.appendVector(Byte.self) { $0 += [1, 2, 3, 4] }
            body.append(bigEndian: options.suite.rawValue)
            body.append(0)
            body.appendVector(Byte2.self) { extensions in
                if options.hasRenegotiationInfo { extensions.appendExtension(TLSExtensionType.renegotiationInfo) { $0.append(0) } }
                if options.hasExtendedMasterSecret { extensions.appendExtension(TLSExtensionType.extendedMasterSecret) { _ in } }
                extensions.appendExtension(TLSExtensionType.ecPointFormats) { $0 += [3, 0, 1, 2] }
                if let name = options.applicationProtocol {
                    extensions.appendExtension(TLSExtensionType.applicationLayerProtocolNegotiation) { contents in
                        contents.appendVector(Byte2.self) { list in list.appendVector(Byte.self) { $0 += Array(name.utf8) } }
                    }
                }
            }
        }
    }

    package mutating func certificate() -> [UInt8] {
        let certificate = ServerIdentity.all[options.identity]!.certificate
        return message(.certificate) { body in
            body.appendVector(Byte3.self) { list in
                for entry in [certificate, [0x30, 0x00]] {
                    list.appendVector(Byte3.self) { $0 += entry }
                }
            }
        }
    }

    /// The server's ephemeral public key as ServerKeyExchange has it.
    package var parameters: [UInt8] {
        let key: [UInt8] = switch options.group {
        case .x25519: x25519.publicKey.rawRepresentation
        case .secp256r1: p256.publicKey.x963Representation
        case .secp384r1: p384.publicKey.x963Representation
        }
        return [3, 0, UInt8(options.group.rawValue), UInt8(key.count)] + key
    }

    /// - Parameters:
    ///   - scheme: The signature scheme's value, if not `options.scheme`'s.
    ///   - parameters: What's sent, and signed, if not ``parameters``.
    ///   - signed: What's signed, if not both randoms and the parameters.
    package mutating func serverKeyExchange(scheme: UInt16? = nil, parameters: [UInt8]? = nil, signed: [UInt8]? = nil) -> [UInt8] {
        let parameters = parameters ?? self.parameters, options = options
        let signature = ServerIdentity.all[options.identity]!.signature(of: signed ?? clientRandom.bytes + serverRandom.bytes + parameters, scheme: options.scheme)
        return message(.serverKeyExchange) { body in
            body += parameters
            body.append(bigEndian: scheme ?? options.scheme.rawValue)
            body.appendVector(Byte2.self) { $0 += signature }
        }
    }

    package mutating func certificateRequest() -> [UInt8] {
        message(.certificateRequest) { $0 += [2, 1, 64, 0, 4, 4, 3, 8, 4, 0, 5, 0, 3, 0x30, 1, 0] }
    }

    package mutating func serverHelloDone() -> [UInt8] { message(.serverHelloDone) { _ in } }

    /// The flight after ServerHello, message by message.
    package mutating func flight() -> [[UInt8]] {
        var messages = [certificate(), serverKeyExchange()]
        if options.requestsCertificate { messages.append(certificateRequest()) }
        messages.append(serverHelloDone())
        return messages
    }

    /// Takes the client's messages before its ChangeCipherSpec, and makes the keys.
    package mutating func takeKeyExchange(_ flight: [UInt8]) throws {
        var rest = flight[...]
        if options.requestsCertificate {
            let empty: [UInt8] = [TLSHandshakeType.certificate.rawValue, 0, 0, 3, 0, 0, 0]
            guard rest.starts(with: empty) else { throw TLSAlert.handshakeFailure }
            rest = rest.dropFirst(empty.count)
        }
        let message = Array(rest), count = message.count - 5
        guard message.count > 5, message[0] == TLSHandshakeType.clientKeyExchange.rawValue, Int(message[3]) == count + 1, Int(message[4]) == count else {
            throw TLSAlert.decodeError
        }
        transcript.add(flight.span.bytes)
        let peer = Array(message[5...])
        let shared: [UInt8] = switch options.group {
        case .x25519: try x25519.sharedSecret(with: X25519.PublicKey(rawRepresentation: peer.span.bytes)).bytes
        case .secp256r1: try p256.sharedSecret(with: P256.PublicKey(x963Representation: peer.span.bytes)).bytes
        case .secp384r1: try p384.sharedSecret(with: P384.PublicKey(x963Representation: peer.span.bytes)).bytes
        }
        let hash = transcript.hash
        let master = options.hasExtendedMasterSecret
            ? TLS12MasterSecret(sharedSecret: shared.span.bytes, sessionHash: hash.bytes, suite: options.suite)
            : TLS12MasterSecret(sharedSecret: shared.span.bytes, clientRandom: clientRandom, serverRandom: serverRandom, suite: options.suite)
        self.master = master
        keys = master.keys(clientRandom: clientRandom, serverRandom: serverRandom)
    }

    /// Checks the client's Finished.
    package mutating func accepts(_ finished: [UInt8]) -> Bool {
        let hash = transcript.hash
        let expected = master!.verifyData(isClient: true, transcriptHash: hash.bytes)
        guard finished == [TLSHandshakeType.finished.rawValue, 0, 0, 12] + expected.bytes else { return false }
        transcript.add(finished.span.bytes)
        return true
    }

    package mutating func finished() -> [UInt8] {
        let hash = transcript.hash
        let data = master!.verifyData(isClient: false, transcriptHash: hash.bytes)
        return message(.finished) { $0 += data.bytes }
    }
}

/// One direction's TLS 1.2 records at the server, or a test's.
package struct TLS12TestRecords {
    package var protection: TLS12RecordProtection

    package init(_ keys: TLSTrafficKeys) { protection = TLS12RecordProtection(keys: keys) }

    package mutating func seal(_ content: [UInt8], _ type: TLSContentType = .applicationData) -> [UInt8] {
        var record = [UInt8](repeating: 0, count: protection.size(content: content.count))
        var span = record.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        _ = try! protection.seal(content.span.bytes, type: type, into: &raw)
        return record
    }

    /// Opens the first record of `bytes` and removes it.
    package mutating func open(_ bytes: inout [UInt8]) throws -> (type: TLSContentType, content: [UInt8]) {
        let record = bytes
        guard let header = try TLS12RecordHeader(record.span.bytes), record.count >= header.size else { throw TLSAlert.decodeError }
        var output = [UInt8](repeating: 0, count: header.length)
        var span = output.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        let count = try protection.open(header.type, body: record.span.bytes.extracting(5..<header.size), into: &raw)
        bytes.removeFirst(header.size)
        return (header.type, Array(output.prefix(count)))
    }
}
