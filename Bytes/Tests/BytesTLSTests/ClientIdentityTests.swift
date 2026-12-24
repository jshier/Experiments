import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

/// Client certificates, in both versions: what's sent for each kind of key, when none is, and records for chains longer than one.
@Suite struct ClientIdentityTests {
    static let kinds: [ServerIdentity.Kind] = [.p256, .p384, .p521, .ed25519, .rsaSHA256, .rsaSHA384, .rsaSHA512]
    /// A chain past two records' size, and one that's a certificate and one other.
    static let chains: [[[UInt8]]] = [[[0x30, 0x00]], [SampleBytes.random(40_000, seed: 5)]]

    static func configuration(_ identity: TLSClientIdentity?) -> TLSClientConfiguration {
        var configuration = TLSClientConfiguration(serverName: "example.com", applicationProtocols: [])
        configuration.identity = identity
        return configuration
    }

    @Test(arguments: kinds, chains) func authenticates(_ kind: ServerIdentity.Kind, _ others: [[UInt8]]) throws {
        let identity = ServerIdentity.all[kind]!
        for suite in TLSCipherSuite.allCases {
            var options = TestServer.Options()
            (options.suite, options.requestsCertificate, options.client) = (suite, true, (kind, others))
            options.requestedSchemes = [identity.scheme]
            let flight = try flight13(Self.configuration(identity.client(others: others)), options)
            #expect(flight.isAccepted)
        }
    }

    @Test(arguments: kinds, chains) func authenticates12(_ kind: ServerIdentity.Kind, _ others: [[UInt8]]) throws {
        let identity = ServerIdentity.all[kind]!
        // Suites of either hash, the client's key of another kind than the server's too.
        for (suite, server) in [(.ecdheECDSAWithAES128GCMSHA256, .p256), (.ecdheRSAWithAES256GCMSHA384, .rsaSHA256)] as [(TLS12CipherSuite, ServerIdentity.Kind)] {
            for hasExtendedMasterSecret in [true, false] {
                var options = TLS12TestServer.Options()
                (options.suite, options.identity, options.hasExtendedMasterSecret) = (suite, server, hasExtendedMasterSecret)
                options.scheme = ServerIdentity.all[server]!.scheme
                (options.requestsCertificate, options.client) = (true, (kind, others))
                options.requestedSchemes = [identity.scheme]
                #expect(try isAccepted12(Self.configuration(identity.client(others: others)), options))
            }
        }
    }

    /// Without a scheme in common the certificate stays here, and unasked it does too.
    @Test func withholds() throws {
        let identity = ServerIdentity.all[.p384]!.client()
        for requests in [true, false] {
            var options = TestServer.Options()
            (options.requestsCertificate, options.requestedSchemes) = (requests, [.ecdsaP256SHA256, .ed25519])
            #expect(try flight13(Self.configuration(identity), options).isAccepted)
            var options12 = TLS12TestServer.Options()
            (options12.requestsCertificate, options12.requestedSchemes) = (requests, [.ecdsaP256SHA256, .ed25519])
            #expect(try isAccepted12(Self.configuration(identity), options12))
        }
    }

    /// The certificate and the key have to belong together.
    @Test func checksKey() {
        let (p256, p384) = (ServerIdentity.all[.p256]!, ServerIdentity.all[.p384]!)
        #expect(throws: BytesError.invalidValue) { _ = try TLSClientIdentity(certificateChain: [], key: .p256(P256.PrivateKey())) }
        #expect(throws: BytesError.invalidValue) { _ = try TLSClientIdentity(certificateChain: [p256.certificate], key: .p256(P256.PrivateKey())) }
        #expect(throws: BytesError.invalidValue) { _ = try TLSClientIdentity(certificateChain: [p384.certificate], key: .p256(P256.PrivateKey())) }
        #expect(throws: BytesError.invalidValue) { _ = try TLSClientIdentity(certificateChain: [p256.certificate], key: .ed25519(Ed25519.PrivateKey())) }
        #expect(throws: BytesError.self) { _ = try TLSClientIdentity(certificateChain: [[1, 2, 3]], key: .p256(P256.PrivateKey())) }
    }

    /// A CertificateRequest's lists of schemes that aren't lists.
    @Test(arguments: [[], [4], [4, 3, 8]] as [[UInt8]]) func malformedSchemes(_ list: [UInt8]) {
        var options = TestServer.Options()
        options.requestsCertificate = true
        options.edit = { type, message in
            guard type == .certificateRequest else { return }
            message = []
            message.appendMessage(.certificateRequest) { body in
                body.append(0)
                body.append(sectionPrefixedBy: Byte2.self, .bigEndian) { extensions in
                    extensions.appendExtension(13) { contents in contents.append(sectionPrefixedBy: Byte2.self, .bigEndian) { $0 += list } }
                }
            }
        }
        #expect(throws: TLSClientError.failed(.decodeError)) { try flight13(Self.configuration(nil), options) }
    }

    /// Over records: a flight of three of them, in both versions.
    @Test func longChains() throws {
        let others = Self.chains[1], identity = ServerIdentity.all[.p256]!.client(others: others)
        var options = TestServer.Options()
        (options.requestsCertificate, options.client) = (true, (.p256, others))
        var client = TLSClientConnection(Self.configuration(identity)), server = TestServer(options)
        let hello = try client.written(room: 60_000)
        var waiting = try records(of: server.serverHello(for: Array(hello.dropFirst(5))))
        var sealer = TestRecords(server.serverHandshake!)
        for message in server.flight() {
            waiting += sealer.seal(message, .handshake)
        }
        _ = try client.received(&waiting, room: 1000)
        try client.acceptCertificate()
        _ = try client.received(&waiting, room: 1000)
        var output = try client.written(room: 60_000), opener = TestRecords(server.clientHandshake!), flight: [UInt8] = [], count = 0
        #expect(output.starts(with: [20, 3, 3, 0, 1, 1]))
        output.removeFirst(6)
        while !output.isEmpty {
            let record = try opener.open(&output)
            #expect(record.type == .handshake && record.content.count <= 1 << 14)
            flight += record.content
            count += 1
        }
        #expect(count == 3)
        #expect(server.accepts(flight))
    }

    private func records(of message: [UInt8]) -> [UInt8] { [22, 3, 3, UInt8(message.count >> 8), UInt8(truncatingIfNeeded: message.count)] + message }

    @discardableResult private func flight13(_ configuration: TLSClientConfiguration, _ options: TestServer.Options) throws -> (isAccepted: Bool, bytes: [UInt8]) {
        var client = TLSClientHandshake(configuration), server = TestServer(options)
        try client.receive(server.serverHello(for: client.takeOutput(at: .initial)), at: .initial)
        for message in server.flight() {
            try client.receive(message, at: .handshake)
        }
        try client.acceptCertificate()
        #expect(client.status == .complete)
        let flight = client.takeOutput(at: .handshake)
        return (server.accepts(flight), flight)
    }

    private func isAccepted12(_ configuration: TLSClientConfiguration, _ options: TLS12TestServer.Options) throws -> Bool {
        var client = TLSClientHandshake(configuration), server = TLS12TestServer(options)
        try client.receive(server.serverHello(for: client.takeOutput(at: .initial)), at: .initial)
        for message in server.flight() {
            try client.receive(message, at: .initial)
        }
        try client.acceptCertificate()
        try server.takeKeyExchange(client.takeOutput(at: .initial))
        let isAccepted = server.accepts(client.takeOutput(at: .handshake))
        try client.receive(server.finished(), at: .handshake)
        return isAccepted && client.status == .complete
    }
}
