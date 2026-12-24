import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

// Early data over records: taken, left aside, refused by a HelloRetryRequest, and every answer a server mustn't give.

private let http11 = Array("http/1.1".utf8), early = Array("GET / HTTP/1.1\r\n\r\n".utf8)

private func configuration(_ protocols: [[UInt8]] = [http11]) -> TLSClientConfiguration {
    var configuration = TLSClientConfiguration(serverName: "example.com", applicationProtocols: protocols)
    configuration.requestsTickets = true
    configuration.offersEarlyData = true
    return configuration
}

/// A ticket that allows `limit` bytes, and what its server keeps.
private func session(_ suite: TLSCipherSuite = .aes128GCMSHA256, limit: UInt32? = 16_384, protocol name: String? = "http/1.1") throws -> (TLSSessionTicket, TestSession) {
    var options = TestServer.Options()
    (options.suite, options.applicationProtocol) = (suite, name)
    var client = TLSClientHandshake(configuration()), server = TestServer(options), ticket = TestServer.Ticket()
    ticket.earlyData = limit
    try client.receive(server.serverHello(for: client.takeOutput(at: .initial)), at: .initial)
    for message in server.flight() {
        try client.receive(message, at: .handshake)
        if client.status == .certificateDecision { try client.acceptCertificate() }
    }
    server.finish(with: client.takeOutput(at: .handshake))
    try client.receive(ticket.message, at: .application)
    return try (#require(client.takeTickets(at: 0).first), server.session(ticket))
}

/// The server's records in answer to `hello`.
private func answer(_ server: inout TestServer, _ hello: [UInt8]) throws -> [UInt8] {
    var bytes = try TestRecords.plain(.handshake, server.serverHello(for: hello)) + TestRecords.plain(.changeCipherSpec, [1])
    var sealing = TestRecords(server.serverHandshake!)
    for message in server.flight() {
        bytes += sealing.seal(message, .handshake)
    }
    return bytes
}

/// Takes the ClientHello's record, and the change_cipher_spec if it comes next, off `bytes`.
private func takeHello(_ bytes: inout [UInt8], changeCipherSpec: Bool = true) -> [UInt8] {
    let size = 5 + Int(bytes[3]) << 8 + Int(bytes[4]), hello = Array(bytes[5..<size])
    bytes.removeFirst(size)
    if changeCipherSpec {
        #expect(bytes.starts(with: [20, 3, 3, 0, 1, 1]))
        bytes.removeFirst(6)
    }
    return hello
}

@Suite struct EarlyDataTests {
    /// A server that has forgotten TLS 1.3 since (RFC 8446, D.3): refused as soon as it says so. Without early data it's any other TLS 1.2 server.
    @Test(arguments: [true, false]) func olderServer(sendsEarlyData: Bool) throws {
        let (ticket, _) = try session()
        var configuration = configuration()
        check(configuration.resume(ticket, now: 0))
        var client = TLSClientConnection(configuration)
        if sendsEarlyData { check(client.sendEarlyData(early.span.bytes)) }
        _ = try client.written()
        // ECDHE-ECDSA-AES128-GCM-SHA256, renegotiation_info and extended_master_secret, each empty.
        let body = [3, 3] + [UInt8](repeating: 7, count: 32) + [0, 0xC0, 0x2B, 0, 0, 9, 0xFF, 1, 0, 1, 0, 0, 0x17, 0, 0]
        let hello = TestRecords.plain(.handshake, [2, 0, 0, UInt8(body.count)] + body)
        guard sendsEarlyData else {
            _ = try client.take(hello)
            return #expect(client.version == .tls1_2 && client.status == .handshaking)
        }
        #expect(throws: TLSClientError.unsupportedServerVersion) { _ = try client.take(hello) }
    }

    /// Each suite, a byte, a request, and more than a record; taken, then the end of it, Finished, and data both ways.
    @Test(arguments: TLSCipherSuite.allCases, [1, 18, 16_384, 16_385, 40_000]) func taken(suite: TLSCipherSuite, count: Int) throws {
        let (ticket, remembered) = try session(suite, limit: 40_000), data = SampleBytes.random(count)
        var configuration = configuration(), options = TestServer.Options()
        check(configuration.resume(ticket, now: 0))
        (options.suite, options.applicationProtocol, options.sessions, options.earlyDataAnswer) = (suite, "http/1.1", [remembered], [])
        var client = TLSClientConnection(configuration), server = TestServer(options)
        #expect(client.earlyDataCapacity == 40_000 && client.earlyApplicationProtocol == http11)
        check(client.sendEarlyData(data.span.bytes))
        // Once.
        #expect(client.earlyDataCapacity == 0)
        check(!client.sendEarlyData(data.span.bytes))
        var sent = try client.written()
        let hello = takeHello(&sent)
        #expect(try TestServer.Offer(hello)[TLSExtensionType.earlyData] == [])
        let flight = try answer(&server, hello)
        var opening = TestRecords(server.clientEarly!), received: [UInt8] = []
        while !sent.isEmpty {
            let (type, content) = try opening.open(&sent)
            #expect(type == .applicationData)
            received += content
        }
        #expect(received == data)
        _ = try client.take(flight)
        #expect(client.status == .connected && client.isResumed == true && client.isEarlyDataAccepted == true)
        sent = try client.written(early)
        // The end by the early data's key, Finished by the handshake's, then the application's.
        let end = try opening.open(&sent)
        #expect(end.type == .handshake && end.content == [5, 0, 0, 0])
        var handshake = TestRecords(server.clientHandshake!), application = TestRecords(server.clientApplication!)
        #expect(try server.accepts(handshake.open(&sent).content))
        #expect(try application.open(&sent).content == early)
        #expect(sent.isEmpty)
        var answering = TestRecords(server.serverApplication!)
        #expect(try client.take(answering.seal(data.count > 100 ? Array(data.prefix(100)) : data)) == Array(data.prefix(100)))
    }

    /// A server that doesn't take it, with the session or without, or that wants another hello first: no end of it, and the same handshake as ever.
    @Test(arguments: [(true, false), (false, false), (true, true), (false, true)]) func leftAside(isResumed: Bool, retries: Bool) throws {
        let (ticket, remembered) = try session()
        var configuration = configuration(), options = TestServer.Options()
        check(configuration.resume(ticket, now: 0))
        options.applicationProtocol = "http/1.1"
        if isResumed { options.sessions = [remembered] }
        if retries { options.group = .secp384r1 }
        var client = TLSClientConnection(configuration), server = TestServer(options)
        check(client.sendEarlyData(early.span.bytes))
        var sent = try client.written(), hello = takeHello(&sent)
        if retries {
            _ = try client.take(TestRecords.plain(.handshake, server.helloRetryRequest(for: hello)))
            sent = try client.written()
            hello = takeHello(&sent, changeCipherSpec: false)
            #expect(sent.isEmpty)
            #expect(try TestServer.Offer(hello)[TLSExtensionType.earlyData] == nil)
            #expect(client.earlyDataCapacity == 0)
        }
        _ = try client.take(answer(&server, hello))
        #expect(client.status == .connected && client.isResumed == isResumed && client.isEarlyDataAccepted == false)
        sent = try client.written(early)
        var handshake = TestRecords(server.clientHandshake!), application = TestRecords(server.clientApplication!)
        #expect(try server.accepts(handshake.open(&sent).content))
        #expect(try application.open(&sent).content == early)
    }

    /// Offered, but with nothing to send: the server that takes it still hears its end.
    @Test func nothing() throws {
        let (ticket, remembered) = try session()
        var configuration = configuration(), options = TestServer.Options()
        check(configuration.resume(ticket, now: 0))
        (options.applicationProtocol, options.sessions, options.earlyDataAnswer) = ("http/1.1", [remembered], [])
        var client = TLSClientConnection(configuration), server = TestServer(options), sent = try client.written()
        _ = try client.take(answer(&server, takeHello(&sent, changeCipherSpec: false)))
        sent = try client.written()
        #expect(sent.starts(with: [20, 3, 3, 0, 1, 1]))
        sent.removeFirst(6)
        var opening = TestRecords(server.clientEarly!), handshake = TestRecords(server.clientHandshake!)
        #expect(try opening.open(&sent).content == [5, 0, 0, 0])
        #expect(try server.accepts(handshake.open(&sent).content))
    }

    /// When there's none to offer: no ticket, one that allows none or is for another protocol, a suite that isn't offered any more, too much, or not asked for.
    @Test func notOffered() throws {
        func capacity(_ ticket: TLSSessionTicket?, _ change: (inout TLSClientConfiguration) -> Void = { _ in }) -> Int {
            var configuration = configuration()
            change(&configuration)
            if let ticket { check(configuration.resume(ticket, now: 0)) }
            var client = TLSClientConnection(configuration)
            let capacity = client.earlyDataCapacity
            let data = [UInt8](repeating: 0, count: capacity + 1)
            check(!client.sendEarlyData(data.span.bytes))
            check(!client.sendEarlyData(RawSpan()))
            return capacity
        }
        let (ticket, _) = try session()
        #expect(capacity(ticket) == 16_384)
        #expect(capacity(ticket) { $0.applicationProtocols = [Array("h2".utf8), http11] } == 16_384)
        #expect(capacity(nil) == 0)
        #expect(capacity(ticket) { $0.offersEarlyData = false } == 0)
        #expect(capacity(ticket) { $0.applicationProtocols = [Array("h2".utf8)] } == 0)
        #expect(capacity(ticket) { $0.cipherSuites = [.chaCha20Poly1305SHA256] } == 0)
        #expect(try capacity(session(limit: nil).0) == 0)
        #expect(try capacity(session(limit: 0).0) == 0)
        #expect(try capacity(session(protocol: nil).0) == 0)
        #expect(try capacity(session(protocol: nil).0) { $0.applicationProtocols = [] } == 16_384)
    }

    /// Answers no server may give.
    @Test func hostileAnswers() throws {
        func outcome(_ isOffered: Bool = true, retries: Bool = false, _ change: (inout TestServer.Options) -> Void) throws -> TLSClientError? {
            let (ticket, remembered) = try session()
            var configuration = configuration([http11, Array("h2".utf8)]), options = TestServer.Options()
            configuration.offersEarlyData = isOffered
            check(configuration.resume(ticket, now: 0))
            (options.applicationProtocol, options.sessions, options.earlyDataAnswer) = ("http/1.1", [remembered], [])
            change(&options)
            var client = TLSClientConnection(configuration), server = TestServer(options)
            check(client.sendEarlyData(early.span.bytes) == isOffered)
            var sent = try client.written(), hello = takeHello(&sent, changeCipherSpec: isOffered)
            do {
                if retries {
                    _ = try client.take(TestRecords.plain(.handshake, server.helloRetryRequest(for: hello)))
                    sent = try client.written()
                    hello = takeHello(&sent, changeCipherSpec: false)
                }
                _ = try client.take(answer(&server, hello))
            } catch let error as TLSClientError { return error }
            return nil
        }
        #expect(try outcome { _ in } == nil)
        #expect(try outcome { $0.earlyDataAnswer = [0] } == .failed(.decodeError))
        // Not asked for; with another protocol, or none; with another suite of the same hash; without the session; after a HelloRetryRequest.
        #expect(try outcome(false) { _ in } == .failed(.unsupportedExtension))
        #expect(try outcome { $0.applicationProtocol = "h2" } == .failed(.illegalParameter))
        #expect(try outcome { $0.applicationProtocol = nil } == .failed(.illegalParameter))
        #expect(try outcome { $0.suite = .chaCha20Poly1305SHA256 } == .failed(.illegalParameter))
        #expect(try outcome { $0.sessions = [] } == .failed(.illegalParameter))
        #expect(try outcome(retries: true) { $0.cookie = [1] } == .failed(.illegalParameter))
    }
}
