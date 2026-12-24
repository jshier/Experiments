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
                ?? p384?.signature(digest: digest.span.bytes, hashedWith: hash).derRepresentation
                ?? p521!.signature(digest: digest.span.bytes, hashedWith: hash).derRepresentation
        }
        return switch scheme {
        case .ecdsaP256SHA256: ecdsaSignature(SHA256.hash(message.span.bytes).bytes, SHA256.self)
        case .ecdsaP384SHA384: ecdsaSignature(SHA384.hash(message.span.bytes).bytes, SHA384.self)
        case .ecdsaP521SHA512: ecdsaSignature(SHA512.hash(message.span.bytes).bytes, SHA512.self)
        case .ed25519: ed25519!.signature(for: message.span.bytes).bytes
        case .rsaPSSSHA256, .rsaPSSKeySHA256: rsaSignature(.rsaSignatureMessagePSSSHA256)
        case .rsaPSSSHA384, .rsaPSSKeySHA384: rsaSignature(.rsaSignatureMessagePSSSHA384)
        case .rsaPSSSHA512, .rsaPSSKeySHA512: rsaSignature(.rsaSignatureMessagePSSSHA512)
        case .rsaPKCS1SHA256: rsaSignature(.rsaSignatureMessagePKCS1v15SHA256)
        case .rsaPKCS1SHA384: rsaSignature(.rsaSignatureMessagePKCS1v15SHA384)
        case .rsaPKCS1SHA512: rsaSignature(.rsaSignatureMessagePKCS1v15SHA512)
        }
    }

    var isECDSA: Bool { kind == .p256 || kind == .p384 || kind == .p521 || kind == .ed25519 }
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
        /// The signature schemes it asks for.
        package var requestedSchemes: [TLSSignatureScheme] = [.ecdsaP256SHA256, .rsaPSSSHA256]
        /// Whose certificate it expects, and what follows it; nil for none.
        package var client: (kind: ServerIdentity.Kind, others: [[UInt8]])?
        package var hasExtendedMasterSecret = true
        package var hasRenegotiationInfo = true
        /// The ID it gives a new session.
        package var sessionID: [UInt8] = [1, 2, 3, 4]
        /// The ticket it gives if the client asks for one, and how long it says that lasts.
        package var ticket: [UInt8]?, ticketLifetime: UInt32 = 300
        /// The session it goes on with if a client offers its ticket, or its ID.
        package var session: Session?
        /// The end of the random: a downgrade's mark.
        package var randomSuffix: [UInt8] = []
        /// Changes a message's bytes before they're hashed and sent.
        package var edit: (@Sendable (TLSHandshakeType, inout [UInt8]) -> Void)?

        package init() {}
    }

    package struct Session: Sendable {
        package var ticket: [UInt8], id: [UInt8], master: TLS12MasterSecret

        package init(ticket: [UInt8], id: [UInt8], master: TLS12MasterSecret) { (self.ticket, self.id, self.master) = (ticket, id, master) }
    }

    package var options: Options
    /// Whether it goes on with `options.session`: its Finished comes before the client's, and nothing else but a ticket.
    package private(set) var isResuming = false
    /// Whether a ticket has to come before its Finished.
    package private(set) var owesTicket = false
    package var transcript: TLSTranscript
    /// Every message, for the client's CertificateVerify.
    private var messages: [UInt8] = []
    package private(set) var clientRandom = InlineArray<32, UInt8>(repeating: 0)
    package private(set) var serverRandom = InlineArray<32, UInt8>(repeating: 0)
    private var x25519 = X25519.PrivateKey()
    private var p256 = P256.PrivateKey()
    private var p384 = P384.PrivateKey()
    private var p521 = P521.PrivateKey()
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
        messages += message
        return message
    }

    package mutating func serverHello(for clientHello: [UInt8]) throws -> [UInt8] {
        let offer = try TestServer.Offer(clientHello)
        transcript.add(clientHello.span.bytes)
        messages += clientHello
        for index in 0..<32 {
            clientRandom[index] = offer.random[index]
            serverRandom[index] = UInt8(index * 5 + 3)
        }
        for (index, byte) in options.randomSuffix.enumerated() {
            serverRandom[32 - options.randomSuffix.count + index] = byte
        }
        let ticket = offer[TLSExtensionType.sessionTicket]
        if let session = options.session, session.ticket.isEmpty ? session.id == offer.sessionID : session.ticket == ticket {
            isResuming = true
            master = session.master
            keys = session.master.keys(clientRandom: clientRandom, serverRandom: serverRandom)
        }
        owesTicket = options.ticket != nil && ticket != nil
        let (options, random, id, owesTicket) = (options, serverRandom, isResuming ? offer.sessionID : options.sessionID, owesTicket)
        return message(.serverHello) { body in
            body.append(bigEndian: 0x0303)
            body.append(copying: random.span.bytes)
            body.append(sectionPrefixedBy: UInt8.self) { $0 += id }
            body.append(bigEndian: options.suite.rawValue)
            body.append(0)
            body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { extensions in
                if options.hasRenegotiationInfo { extensions.appendExtension(TLSExtensionType.renegotiationInfo) { $0.append(0) } }
                if options.hasExtendedMasterSecret { extensions.appendExtension(TLSExtensionType.extendedMasterSecret) { _ in } }
                extensions.appendExtension(TLSExtensionType.ecPointFormats) { $0 += [3, 0, 1, 2] }
                if owesTicket { extensions.appendExtension(TLSExtensionType.sessionTicket) { _ in } }
                if let name = options.applicationProtocol {
                    extensions.appendExtension(TLSExtensionType.applicationLayerProtocolNegotiation) { contents in
                        contents.append(sectionPrefixedBy: Byte2.self, .bigEndian) { list in list.append(sectionPrefixedBy: UInt8.self) { $0 += Array(name.utf8) } }
                    }
                }
            }
        }
    }

    package mutating func certificate() -> [UInt8] {
        let certificate = ServerIdentity.all[options.identity]!.certificate
        return message(.certificate) { body in
            body.append(sectionPrefixedBy: Byte3.self, .bigEndian) { list in
                for entry in [certificate, [0x30, 0x00]] {
                    list.append(sectionPrefixedBy: Byte3.self, .bigEndian) { $0 += entry }
                }
            }
        }
    }

    /// The server's ephemeral public key as ServerKeyExchange has it.
    package var parameters: [UInt8] {
        let key: [UInt8] = switch options.group {
        case .x25519MLKEM768: preconditionFailure("TLS 1.3 only")
        case .x25519: x25519.publicKey.rawRepresentation
        case .secp256r1: p256.publicKey.x963Representation
        case .secp384r1: p384.publicKey.x963Representation
        case .secp521r1: p521.publicKey.x963Representation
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
            body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0 += signature }
        }
    }

    package mutating func certificateRequest() -> [UInt8] {
        let schemes = options.requestedSchemes
        return message(.certificateRequest) { body in
            body += [2, 1, 64]
            body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { list in
                for scheme in schemes {
                    list.append(bigEndian: scheme.rawValue)
                }
            }
            body += [0, 5, 0, 3, 0x30, 1, 0]
        }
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
            var expected: [UInt8] = []
            expected.appendMessage(.certificate) { body in
                body.append(sectionPrefixedBy: Byte3.self, .bigEndian) { list in
                    for certificate in options.client.map({ [ServerIdentity.all[$0.kind]!.certificate] + $0.others }) ?? [] {
                        list.append(sectionPrefixedBy: Byte3.self, .bigEndian) { $0 += certificate }
                    }
                }
            }
            guard rest.starts(with: expected) else { throw TLSAlert.handshakeFailure }
            rest = rest.dropFirst(expected.count)
        }
        guard rest.count > 5, rest.first == TLSHandshakeType.clientKeyExchange.rawValue else { throw TLSAlert.decodeError }
        let size = 4 + Int(rest[rest.startIndex + 3]), message = Array(rest.prefix(size))
        guard message.count == size, Int(message[4]) == size - 5 else { throw TLSAlert.decodeError }
        rest = rest.dropFirst(size)
        // The master secret's hash is of the messages up to here (RFC 7627, 3).
        let exchange = Array(flight.dropLast(rest.count))
        transcript.add(exchange.span.bytes)
        messages += exchange
        let peer = Array(message[5...])
        let shared: [UInt8] = switch options.group {
        case .x25519MLKEM768: preconditionFailure("TLS 1.3 only")
        case .x25519: try x25519.sharedSecret(with: X25519.PublicKey(rawRepresentation: peer.span.bytes)).bytes
        case .secp256r1: try p256.sharedSecret(with: P256.PublicKey(x963Representation: peer.span.bytes)).bytes
        case .secp384r1: try p384.sharedSecret(with: P384.PublicKey(x963Representation: peer.span.bytes)).bytes
        case .secp521r1: try p521.sharedSecret(with: P521.PublicKey(x963Representation: peer.span.bytes)).bytes
        }
        let hash = transcript.hash
        let master = options.hasExtendedMasterSecret
            ? TLS12MasterSecret(sharedSecret: shared.span.bytes, sessionHash: hash.bytes, suite: options.suite)
            : TLS12MasterSecret(sharedSecret: shared.span.bytes, clientRandom: clientRandom, serverRandom: serverRandom, suite: options.suite)
        self.master = master
        keys = master.keys(clientRandom: clientRandom, serverRandom: serverRandom)
        if options.requestsCertificate, let client = options.client {
            guard ServerIdentity.all[client.kind]!.checkedCertificateVerify(rest, of: messages) == rest.count else { throw TLSAlert.decryptError }
            transcript.add(Array(rest).span.bytes)
        } else if !rest.isEmpty {
            throw TLSAlert.unexpectedMessage
        }
    }

    /// Checks the client's Finished.
    package mutating func accepts(_ finished: [UInt8]) -> Bool {
        let hash = transcript.hash
        let expected = master!.verifyData(isClient: true, transcriptHash: hash.bytes)
        guard finished == [TLSHandshakeType.finished.rawValue, 0, 0, 12] + expected.bytes else { return false }
        transcript.add(finished.span.bytes)
        return true
    }

    package mutating func newSessionTicket() -> [UInt8] {
        let options = options
        return message(.newSessionTicket) { body in
            body.append(bigEndian: UInt16(options.ticketLifetime >> 16))
            body.append(bigEndian: UInt16(truncatingIfNeeded: options.ticketLifetime))
            body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0 += options.ticket ?? [] }
        }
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
        guard let header = try TLSRecordHeader(tls12: record.span.bytes), record.count >= header.recordByteCount else { throw TLSAlert.decodeError }
        var output = [UInt8](repeating: 0, count: header.byteCount)
        var span = output.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        let count = try protection.open(header.type, body: record.span.bytes.extracting(5..<header.recordByteCount), into: &raw)
        bytes.removeFirst(header.recordByteCount)
        return (header.type, Array(output.prefix(count)))
    }
}
