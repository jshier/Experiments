import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

// The key log's lines: RFC 8448's secrets, the tests' servers' own, and none for a handshake that never had them. (Against OpenSSL's file: `LiveServerTests`.)

extension LoggedLines {
    /// Checks that there are these secrets and no others, each once, all of the connection with `random`.
    func expect(_ secrets: [String: [UInt8]], random: [UInt8], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(lines.sorted() == secrets.map { "\($0) \(hex(random)) \(hex($1))" }.sorted(), sourceLocation: sourceLocation)
    }
}

@Suite struct KeyLogTests {
    private static let session = { @Sendable (server: TestServer) -> [String: [UInt8]] in
        let hash = server.transcript.hash
        return [
            "CLIENT_HANDSHAKE_TRAFFIC_SECRET": server.clientHandshake!.array, "SERVER_HANDSHAKE_TRAFFIC_SECRET": server.serverHandshake!.array,
            "CLIENT_TRAFFIC_SECRET_0": server.clientApplication!.array, "SERVER_TRAFFIC_SECRET_0": server.serverApplication!.array,
            "EXPORTER_SECRET": server.schedule.secret("exp master", transcriptHash: hash.bytes).array,
        ]
    }

    @Test func rfc8448() throws {
        let rfc = try RFC8448(section: 3), log = LoggedLines()
        let key = try X25519.PrivateKey(rawRepresentation: rfc.value("{client}  create an ephemeral x25519", "private key").span.bytes)
        var client = TLSClientConnection(TLSClientHandshake(clientHello: rfc.value("{client}  construct a ClientHello", "ClientHello"), x25519: key, keyLog: log.log))
        #expect(log.lines.isEmpty)
        for record in 1...2 { _ = try client.take(rfc.value("{server}  send handshake record:", "complete record", occurrence: record)) }
        #expect(client.status == .connected)
        func secret(_ label: String) -> [UInt8] { rfc.value("{server}  derive secret \"tls13 \(label)", "expanded") }
        log.expect([
            "CLIENT_HANDSHAKE_TRAFFIC_SECRET": secret("c hs traffic"), "SERVER_HANDSHAKE_TRAFFIC_SECRET": secret("s hs traffic"),
            "CLIENT_TRAFFIC_SECRET_0": secret("c ap traffic"), "SERVER_TRAFFIC_SECRET_0": secret("s ap traffic"), "EXPORTER_SECRET": secret("exp master"),
        ], random: [UInt8](repeating: 0, count: 32)) // (The random isn't taken from a message that was made elsewhere.)
    }

    /// Each suite: a hash of 32 bytes, and one of 48. Nothing more comes of a key update.
    @Test(arguments: TLSCipherSuite.allCases) func tls13(suite: TLSCipherSuite) throws {
        var configuration = TLSClientConfiguration(serverName: "example.com"), options = TestServer.Options()
        let log = LoggedLines()
        (configuration.keyLog, options.suite) = (log.log, suite)
        var client = TLSClientHandshake(configuration), server = TestServer(options)
        let hello = client.takeOutput(at: .initial), random = try TestServer.Offer(hello).random
        try client.receive(server.serverHello(for: hello), at: .initial)
        #expect(log.lines.count == 2)
        let flight = Array(server.flight().joined())
        try client.receive(flight, at: .handshake)
        #expect(log.lines.count == 2)
        try client.acceptCertificate()
        #expect(client.status == .complete && client.secret(.handshake, .client) != nil)
        log.expect(Self.session(server), random: random)
    }

    /// Refused, a connection has the lines of the secrets it had.
    @Test func refused() throws {
        var configuration = TLSClientConfiguration(serverName: "example.com")
        let log = LoggedLines()
        configuration.keyLog = log.log
        var client = TLSClientHandshake(configuration), server = TestServer()
        let hello = client.takeOutput(at: .initial)
        #expect(log.lines.isEmpty)
        try client.receive(server.serverHello(for: hello), at: .initial)
        try client.receive(Array(server.flight().joined()), at: .handshake)
        client.rejectCertificate(.unknownCA)
        try log.expect(["CLIENT_HANDSHAKE_TRAFFIC_SECRET": server.clientHandshake!.array, "SERVER_HANDSHAKE_TRAFFIC_SECRET": server.serverHandshake!.array], random: TestServer.Offer(hello).random)
    }

    /// Early data's secret, as soon as it's offered; and a resumed session's others.
    @Test func earlyData() throws {
        var configuration = TLSClientConfiguration(serverName: "example.com"), options = TestServer.Options(), ticket = TestServer.Ticket()
        (configuration.requestsTickets, configuration.offersEarlyData, ticket.earlyData) = (true, true, 1000)
        var client = TLSClientHandshake(configuration), server = TestServer(options)
        try client.receive(server.serverHello(for: client.takeOutput(at: .initial)), at: .initial)
        try client.receive(Array(server.flight().joined()), at: .handshake)
        try client.acceptCertificate()
        server.finish(with: client.takeOutput(at: .handshake))
        try client.receive(ticket.message, at: .application)

        let log = LoggedLines()
        configuration.keyLog = log.log
        try check(configuration.resume(#require(client.takeTickets(at: 0).first), now: 0))
        (options.sessions, options.earlyDataAnswer) = ([server.session(ticket)], [])
        client = TLSClientHandshake(configuration)
        server = TestServer(options)
        #expect(log.lines.count == 1)
        let hello = client.takeOutput(at: .initial)
        try client.receive(server.serverHello(for: hello), at: .initial)
        try client.receive(server.encryptedExtensions(), at: .handshake)
        let finished = server.finished()
        // (Before the client's EndOfEarlyData, which the server has in its transcript already.)
        try client.receive(finished, at: .handshake)
        #expect(client.status == .complete && client.isEarlyDataAccepted == true)
        let lines = log.lines, random = try hex(TestServer.Offer(hello).random)
        #expect(lines.count == 6)
        for (label, secret) in [
            ("CLIENT_EARLY_TRAFFIC_SECRET", server.clientEarly!), ("CLIENT_HANDSHAKE_TRAFFIC_SECRET", server.clientHandshake!), ("SERVER_HANDSHAKE_TRAFFIC_SECRET", server.serverHandshake!),
            ("CLIENT_TRAFFIC_SECRET_0", server.clientApplication!), ("SERVER_TRAFFIC_SECRET_0", server.serverApplication!),
        ] { #expect(lines.contains("\(label) \(random) \(hex(secret.array))")) }
    }

    /// TLS 1.2's master secret: with a certificate, and again in a connection that goes on with the session.
    @Test(arguments: [true, false]) func tls12(hasExtendedMasterSecret: Bool) throws {
        var configuration = TLSClientConfiguration(serverName: "example.com"), options = TLS12TestServer.Options()
        let log = LoggedLines()
        (configuration.keyLog, configuration.requestsTickets, options.hasExtendedMasterSecret) = (log.log, true, hasExtendedMasterSecret)
        var client = TLSClientHandshake(configuration), server = TLS12TestServer(options)
        try client.receive(server.serverHello(for: client.takeOutput(at: .initial)) + Array(server.flight().joined()), at: .initial)
        #expect(log.lines.isEmpty)
        try client.acceptCertificate()
        try server.takeKeyExchange(client.takeOutput(at: .initial))
        log.expect(["CLIENT_RANDOM": [UInt8](copying: server.master!.storage.span.bytes)], random: server.clientRandom.bytes)
        check(server.accepts(client.takeOutput(at: .handshake)))
        try client.receive(server.finished(), at: .handshake)
        #expect(client.status == .complete && log.lines.count == 1)

        guard let session = client.takeTickets(at: 0).first else { return #expect(!hasExtendedMasterSecret) }
        let other = LoggedLines()
        configuration.keyLog = other.log
        check(configuration.resume(session, now: 0))
        options.session = TLS12TestServer.Session(ticket: [], id: options.sessionID, master: server.master!)
        client = TLSClientHandshake(configuration)
        server = TLS12TestServer(options)
        try client.receive(server.serverHello(for: client.takeOutput(at: .initial)), at: .initial)
        #expect(client.isResumed == true)
        other.expect(["CLIENT_RANDOM": [UInt8](copying: server.master!.storage.span.bytes)], random: server.clientRandom.bytes)
    }
}
