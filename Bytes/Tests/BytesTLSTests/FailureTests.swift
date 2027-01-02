import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Foundation
import Testing

// What's said of a connection that failed, and what a server's key usage has to allow.

/// A server's options with another certificate for its key.
private func options(_ kind: ServerIdentity.Kind, _ certificate: [UInt8]) -> TestServer.Options {
    var options = TestServer.Options()
    options.identity = kind
    options.edit = { type, message in
        guard type == .certificate else { return }
        message = []
        message.appendMessage(.certificate) { body in
            body.append(0)
            body.append(sectionPrefixedBy: Byte3.self, .bigEndian) { list in
                list.append(sectionPrefixedBy: Byte3.self, .bigEndian) { $0 += certificate }
                list += [0, 0]
            }
        }
    }
    return options
}

/// How a handshake ends with a server that has `certificate`: TLS 1.3's, or TLS 1.2's.
private func outcome(_ kind: ServerIdentity.Kind, _ certificate: [UInt8], _ usage: ServerKeyUsage, isOlder: Bool = false) throws -> TLSClientError? {
    var configuration = TLSClientConfiguration(serverName: "example.com")
    configuration.serverKeyUsage = usage
    var client = TLSClientHandshake(configuration)
    do throws(TLSClientError) {
        if isOlder {
            var older = TLS12TestServer.Options()
            older.identity = kind
            if kind != .p256 { (older.suite, older.scheme) = (.ecdheRSAWithAES128GCMSHA256, .rsaPSSSHA256) }
            older.edit = { type, message in
                guard type == .certificate else { return }
                message = []
                message.appendMessage(.certificate) { body in
                    body.append(sectionPrefixedBy: Byte3.self, .bigEndian) { $0.append(sectionPrefixedBy: Byte3.self, .bigEndian) { $0 += certificate } }
                }
            }
            var server = TLS12TestServer(older)
            let flight = try! server.serverHello(for: client.takeOutput(at: .initial)) + Array(server.flight().joined())
            try client.receive(flight.span.bytes, at: .initial)
        } else {
            var server = TestServer(options(kind, certificate))
            let hello = try! server.serverHello(for: client.takeOutput(at: .initial)), flight = Array(server.flight().joined())
            try client.receive(hello.span.bytes, at: .initial)
            try client.receive(flight.span.bytes, at: .handshake)
        }
        #expect(client.status == .certificateDecision)
        try client.acceptCertificate()
        return nil
    } catch { return error }
}

@Suite struct FailureTests {
    /// Every reason has a sentence of its own, and an alert stands for one.
    @Test func sentences() {
        let all = TLSFailure.Reason.allCases
        #expect(Set(all.map(\.description)).count == all.count)
        #expect(TLSFailure(.decryptError).reason == .signature && TLSFailure(.decryptError, .finished).reason == .finished)
        #expect(TLSFailure(.decryptError) != TLSFailure(.decryptError, .finished) && TLSFailure(.decryptError).alert == .decryptError)
        #expect(TLSFailure(.internalError).description == "the handshake failed (internalError)")
        #expect(TLSFailure(.illegalParameter, .certificateKeyUsage).description == "the server's certificate isn't for signatures: its key usage has no digitalSignature")
        #expect(TLSClientError.failed(TLSFailure(.illegalParameter, .certificateKeyUsage)).alertToSend == .illegalParameter)
    }

    /// The certificates as they were sent are there after a handshake that nobody checked them in, after a refusal, and after a failure past them.
    @Test func certificatesAfterwards() throws {
        for (isAccepted, isFinishedWrong) in [(true, false), (false, false), (true, true)] {
            var configuration = TLSClientConfiguration(serverName: "example.com"), options = TestServer.Options()
            configuration.requestsTickets = true
            options.otherCertificates = [[0x30, 0x00], [1, 2, 3]]
            if isFinishedWrong { options.edit = { type, message in if type == .finished { message[5] ^= 1 } } }
            var client = TLSClientConnection(configuration), server = TestServer(options)
            let hello = try server.serverHello(for: Array(client.written().dropFirst(5)))
            _ = try client.take(TestRecords.plain(.handshake, hello))
            var sealing = TestRecords(server.serverHandshake!), records = sealing.seal(Array(server.flight().joined()), .handshake)
            _ = try client.received(&records)
            #expect(client.status == .certificateDecision)
            if isAccepted { try? client.acceptCertificate() } else { client.rejectCertificate(CertificateError.selfSigned.alert) }
            #expect(client.status == (isAccepted && !isFinishedWrong ? .connected : .failed))
            #expect(client.certificateChain == [ServerIdentity.all[.p256]!.certificate, [0x30, 0x00], [1, 2, 3]])
        }
    }

    // MARK: Key usage

    /// Each of a key usage's nine bits by itself, and none: by the rule only `digitalSignature` signs a handshake, in TLS 1.3 and 1.2; as OpenSSL has it any does,
    /// but for an ECDSA key's in TLS 1.2, and the verifier wants one of the three that a server's key may be for. (`review2/keyusage-by-bit.txt`: curl's answers.)
    @Test(arguments: [nil, 0, 1, 2, 3, 4, 5, 6, 7, 8] as [Int?], [ServerIdentity.Kind.p256, .rsaSHA256]) func keyUsage(bit: Int?, kind: ServerIdentity.Kind) throws {
        let root = TestAuthority(root: TestDER.name(common: "Root")), identity = ServerIdentity.all[kind]!, parsed = try X509Certificate(derEncoded: identity.certificate.span.bytes)
        let extensions = [TestDER.alternativeNames([(0x82, Array("localhost".utf8))])] + (bit.map { [TestDER.keyUsage(1 << $0)] } ?? [])
        let certificate = root.issue(TestDER.name(common: "x"), [UInt8](copying: parsed.subjectPublicKeyInfo), extensions)
        #expect(try X509Certificate(derEncoded: certificate.span.bytes).keyUsage?.rawValue == bit.map { 1 << $0 })
        let signs = bit == nil || bit == 0, serves = signs || bit == 2 || bit == 4
        for isOlder in [false, true] {
            #expect(try outcome(kind, certificate, .strict, isOlder: isOlder) == (signs ? nil : .failed(.certificateKeyUsage)))
            #expect(try outcome(kind, certificate, .asOpenSSL, isOlder: isOlder) == (signs || !isOlder || kind != .p256 ? nil : .failed(.certificateKeyUsage)))
        }
        var verifier = try CertificateVerifier(trustStore: TrustStore(der: [root.certificate]))
        #expect(verifier.verdict([certificate]) == (signs ? nil : .wrongPurpose))
        verifier.serverKeyUsage = .asOpenSSL
        #expect(verifier.verdict([certificate]) == (serves ? nil : .wrongPurpose))
    }

    /// What the relaxed rule doesn't relax: a signature that isn't the key's, and an issuer that may not sign certificates.
    @Test func relaxedKeyUsage() throws {
        let other = ServerIdentity(.p384, keyUsage: [5, 0x20]).certificate
        #expect(try outcome(.p256, other, .asOpenSSL) == .failed(.signatureAlgorithm))
        let info = P256.PrivateKey().publicKey.derRepresentation
        #expect(try outcome(.p256, ServerIdentity.certificate(subjectPublicKeyInfo: info, keyUsage: [5, 0x20]), .asOpenSSL) == .failed(.decryptError))
        let root = TestAuthority(root: TestDER.name(common: "Root")), middle = root.authority(TestDER.name(common: "A"), [TestDER.keyUsage(1 << 2)])
        var verifier = try CertificateVerifier(trustStore: TrustStore(der: [root.certificate]))
        verifier.serverKeyUsage = .asOpenSSL
        #expect(verifier.verdict([middle.server(TestDER.name(), [TestDER.alternativeNames([(0x82, Array("localhost".utf8))])]), middle.certificate]) == .notCertificateAuthority)
    }
}

@Suite struct VerifiedChainTests {
    /// The path is the one that was found: without what was sent besides, in its order, with the root from the store; or just the server's certificate, if that's trusted.
    @Test func path() throws {
        let root = TestAuthority(root: TestDER.name(common: "Root")), names = [TestDER.alternativeNames([(0x82, Array("localhost".utf8))])]
        let a = root.authority(TestDER.name(common: "A")), b = a.authority(TestDER.name(common: "B")), other = TestAuthority(root: TestDER.name(common: "Other"))
        let server = b.server(TestDER.name(common: "x"), names), host = Array("localhost".utf8)
        func path(_ chain: [[UInt8]], _ store: TrustStore) throws -> [[UInt8]] {
            let verified = try CertificateVerifier(trustStore: store).verify(chain: chain, host: host.span.bytes, unixTime: 1_798_761_600)
            #expect(verified.count == verified.certificates.count && verified.validity == 1_767_225_600...2_082_758_400)
            return verified.certificates
        }
        let whole = [server, b.certificate, a.certificate, root.certificate]
        for store in try [TrustStore(der: [other.certificate, root.certificate]), TrustStore(pem: PEMText.certificates([other.certificate, root.certificate]))] {
            #expect(try path([server, other.certificate, a.certificate, b.certificate, root.certificate], store) == whole)
        }
        #expect(try path([server, b.certificate, a.certificate], TrustStore(der: [a.certificate])) == [server, b.certificate, a.certificate])
        #expect(try path([server, b.certificate], TrustStore(der: [server])) == [server])
    }

    @Test func alerts() {
        for error in CertificateError.allCases {
            let expected: TLSAlert = switch error {
            case .expired, .notYetValid: .certificateExpired
            case .unableToGetLocalIssuer, .unableToGetIssuer, .selfSigned, .selfSignedInChain: .unknownCA
            case .revoked: .certificateRevoked
            default: .badCertificate
            }
            #expect(error.alert == expected)
        }
    }
}

private enum PEMText {
    static func certificates(_ all: [[UInt8]]) -> [UInt8] {
        all.flatMap { Array("-----BEGIN CERTIFICATE-----\n".utf8) + Array(Data($0).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]).utf8) + Array("\n-----END CERTIFICATE-----\n".utf8) }
    }
}
