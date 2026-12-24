import Bytes
import BytesCrypto
import BytesTLS
import BytesTLSTestSupport
import Testing

// TLS 1.2's sessions: gone on with by ticket or ID, not taken by the server, and every rule about them broken.

private let second: UInt64 = 1_000_000_000

private func offering(_ maximum: TLSVersion = .tls1_3, minimum: TLSVersion = .tls1_2, name: String = "example.com", requestsTickets: Bool = true) -> TLSClientConfiguration {
    var configuration = TLSClientConfiguration(serverName: name, applicationProtocols: [Array("h2".utf8), Array("http/1.1".utf8)], minimumVersion: minimum, maximumVersion: maximum)
    configuration.requestsTickets = requestsTickets
    return configuration
}

/// What became of a handshake: the error, or the sessions there are for another.
private struct Outcome {
    var error: TLSClientError?
    var isResumed = false
    var chain: [[UInt8]] = []
    var sessions: [TLSSessionTicket] = []
    var master: TLS12MasterSecret?
}

/// A whole handshake, by either order of messages.
private func handshake(_ options: TLS12TestServer.Options, _ configuration: TLSClientConfiguration = offering(), at time: UInt64 = second) throws -> Outcome {
    var client = TLSClientHandshake(configuration), server = TLS12TestServer(options), outcome = Outcome()
    do {
        try client.receive(server.serverHello(for: client.takeOutput(at: .initial)), at: .initial)
        if server.isResuming {
            if server.owesTicket {
                #expect(client.expectsChangeCipherSpec == false)
                try client.receive(server.newSessionTicket(), at: .initial)
            }
            #expect(client.expectsChangeCipherSpec == true && client.takeOutput(at: .handshake).isEmpty)
            try client.receive(server.finished(), at: .handshake)
            #expect(client.takeOutput(at: .initial).isEmpty)
            let isAccepted = server.accepts(client.takeOutput(at: .handshake))
            #expect(isAccepted)
        } else {
            for message in server.flight() { try client.receive(message, at: .initial) }
            try client.acceptCertificate()
            try server.takeKeyExchange(client.takeOutput(at: .initial))
            let isAccepted = server.accepts(client.takeOutput(at: .handshake))
            #expect(isAccepted)
            if server.owesTicket {
                #expect(client.expectsChangeCipherSpec == false)
                try client.receive(server.newSessionTicket(), at: .initial)
            }
            #expect(client.expectsChangeCipherSpec == true)
            try client.receive(server.finished(), at: .handshake)
        }
    } catch let error as TLSClientError {
        #expect(client.status == .failed && client.hasTickets == false)
        outcome.error = error
        return outcome
    }
    #expect(client.status == .complete)
    (outcome.isResumed, outcome.chain, outcome.master) = (client.isResumed, client.certificateChain, server.master)
    outcome.sessions = client.takeTickets(at: time)
    return outcome
}

private enum Way: CaseIterable { case ticket, id }

/// The options of a server that gives a session, and once more, of one that goes on with it.
private func servers(_ way: Way, _ suite: TLS12CipherSuite = .ecdheECDSAWithAES128GCMSHA256) throws -> (session: TLSSessionTicket, later: TLS12TestServer.Options) {
    var options = TLS12TestServer.Options()
    options.suite = suite
    if !suite.isECDSA { (options.identity, options.scheme) = (.rsaSHA256, .rsaPSSSHA256) }
    if way == .ticket { options.ticket = Array("a ticket".utf8) }
    let first = try handshake(options)
    #expect(first.error == nil && !first.isResumed && first.sessions.count == 1)
    let session = try #require(first.sessions.first)
    #expect(session.version == .tls1_2 && session.ticket == options.ticket ?? [])
    options.session = try TLS12TestServer.Session(ticket: options.ticket ?? [], id: way == .id ? options.sessionID : [], master: #require(first.master))
    options.ticket = nil
    return (session, options)
}

private func resuming(_ session: TLSSessionTicket, _ configuration: TLSClientConfiguration = offering()) -> TLSClientConfiguration {
    var configuration = configuration
    let isOffered = configuration.resume(session, now: second)
    #expect(isOffered)
    return configuration
}

struct TLS12ResumptionTests {
    /// Resumed, whether or not TLS 1.3 is offered too, again and again; the certificates are the first connection's.
    @Test(arguments: TLS12CipherSuite.allCases, Way.allCases) private func resumed(suite: TLS12CipherSuite, way: Way) throws {
        for maximum in [TLSVersion.tls1_2, .tls1_3] {
            var (session, options) = try servers(way, suite)
            for round in 0..<3 {
                let outcome = try handshake(options, resuming(session, offering(maximum)), at: UInt64(round + 2) * second)
                #expect(outcome.error == nil && outcome.isResumed && outcome.chain == [ServerIdentity.all[options.identity]!.certificate, [0x30, 0x00]])
                #expect(outcome.sessions.count == 1)
                session = try #require(outcome.sessions.first)
                // (The same one: no younger for having been used.)
                #expect(session.receivedAt == second)
            }
            // A ticket renewed.
            options.ticket = Array("another".utf8)
            let renewed = try #require(try handshake(options, resuming(session, offering(maximum)), at: 9 * second).sessions.first)
            #expect(renewed.ticket == Array("another".utf8) && renewed.receivedAt == 9 * second)
            #expect(renewed.isExpired(now: 86401 * second + second))
            // An empty one: the server has changed its mind, and the session is what it was.
            options.ticket = []
            let kept = try #require(try handshake(options, resuming(session, offering(maximum)), at: 9 * second).sessions.first)
            #expect(kept.receivedAt == second)
        }
    }

    /// A server that doesn't know it any more: a whole handshake, and another session.
    @Test(arguments: Way.allCases) private func notTaken(way: Way) throws {
        var (session, options) = try servers(way)
        options.session = nil
        options.sessionID = [9, 9]
        let outcome = try handshake(options, resuming(session), at: 3 * second)
        #expect(outcome.error == nil && !outcome.isResumed && outcome.sessions.first?.receivedAt == 3 * second)
    }

    /// Nor is it in the way of TLS 1.3.
    @Test(arguments: Way.allCases) private func newerServer(way: Way) throws {
        var client = try TLSClientHandshake(resuming(servers(way).session)), server = TestServer()
        let hello = client.takeOutput(at: .initial)
        #expect(try TestServer.Offer(hello)[TLSExtensionType.preSharedKey] == nil)
        try client.receive(server.serverHello(for: hello), at: .initial)
        for message in server.flight() { try client.receive(message, at: .handshake) }
        #expect(client.status == .certificateDecision && client.version == .tls1_3 && client.isResumed == false)
    }

    @Test func hello() throws {
        func offer(_ configuration: TLSClientConfiguration) throws -> TestServer.Offer {
            var client = TLSClientHandshake(configuration)
            return try TestServer.Offer(client.takeOutput(at: .initial))
        }
        #expect(try offer(offering(requestsTickets: false))[TLSExtensionType.sessionTicket] == nil)
        #expect(try offer(offering())[TLSExtensionType.sessionTicket] == [])
        #expect(try offer(offering(minimum: .tls1_3))[TLSExtensionType.sessionTicket] == nil)
        let byTicket = try servers(.ticket).session, byID = try servers(.id).session
        for maximum in [TLSVersion.tls1_2, .tls1_3] {
            let ticket = try offer(resuming(byTicket, offering(maximum))), id = try offer(resuming(byID, offering(maximum)))
            #expect(ticket[TLSExtensionType.sessionTicket] == byTicket.ticket && ticket.sessionID.count == 32)
            #expect(id[TLSExtensionType.sessionTicket] == [] && id.sessionID == [1, 2, 3, 4])
        }
    }

    /// Where a session is of no use, it isn't offered.
    @Test func notOffered() throws {
        let session = try servers(.ticket).session
        func isOffered(_ configuration: TLSClientConfiguration, at time: UInt64 = second) -> Bool {
            var configuration = configuration
            return configuration.resume(session, now: time)
        }
        #expect(isOffered(offering()) && isOffered(offering(), at: 300 * second))
        #expect(!isOffered(offering(), at: 301 * second))
        #expect(!isOffered(offering(minimum: .tls1_3)))
        #expect(!isOffered(offering(name: "example.org")))
        var others = offering()
        others.tls12CipherSuites = [.ecdheECDSAWithAES256GCMSHA384]
        #expect(!isOffered(others))
    }

    /// No session is kept that anybody else could have a part in, that wasn't asked for, or that the server gave nothing to know it by.
    @Test func notKept() throws {
        var options = TLS12TestServer.Options()
        options.ticket = [1]
        #expect(try handshake(options, offering(requestsTickets: false)).sessions.isEmpty)
        options.hasExtendedMasterSecret = false
        #expect(try handshake(options).sessions.isEmpty)
        options = TLS12TestServer.Options()
        options.sessionID = []
        #expect(try handshake(options).sessions.isEmpty)
        // One that lasts for ever lasts a day; one that doesn't say, two hours.
        options.ticket = [1]
        options.ticketLifetime = .max
        #expect(try handshake(options).sessions.first?.lifetime == 86400)
        options.ticketLifetime = 0
        #expect(try handshake(options).sessions.first?.lifetime == 7200)
    }

    /// What a server that goes on with a session may not do.
    @Test func wrong() throws {
        let (session, options) = try servers(.ticket)
        // Without the extended master secret (RFC 7627, 5.3).
        var changed = options
        changed.hasExtendedMasterSecret = false
        #expect(try handshake(changed, resuming(session)).error == .failed(.handshakeFailure))
        // With another suite.
        changed = options
        changed.suite = .ecdheECDSAWithChaCha20Poly1305SHA256
        #expect(try handshake(changed, resuming(session)).error == .failed(.illegalParameter))
        // Without the secret.
        changed = options
        changed.session?.master = TLS12MasterSecret([UInt8](repeating: 1, count: 48).span.bytes, suite: options.suite)
        #expect(try handshake(changed, resuming(session)).error == .failed(.decryptError))
        // A session nobody offered: the ID repeated.
        var client = TLSClientHandshake(offering()), server = TLS12TestServer()
        let hello = client.takeOutput(at: .initial)
        server.options.sessionID = try TestServer.Offer(hello).sessionID
        let answer = try server.serverHello(for: hello)
        #expect(throws: TLSClientError.failed(.illegalParameter)) { try client.receive(answer, at: .initial) }
        // A ticket extension with something in it, or one that nobody asked for.
        changed = options
        changed.session = nil
        changed.ticket = [1]
        changed.edit = { type, message in
            guard type == .serverHello else { return }
            message = Array(message.dropLast(2)) + [0, 1, 7]
            message[3] += 1
            message[45 + 2] += 1
        }
        #expect(try handshake(changed, resuming(session)).error == .failed(.decodeError))
    }

    /// The messages of a resumed handshake out of order: a certificate after all, a ticket that wasn't announced, one announced that doesn't come.
    @Test func outOfOrder() throws {
        let (session, options) = try servers(.ticket)
        func error(_ options: TLS12TestServer.Options, at level: TLSEncryptionLevel = .initial, _ message: (inout TLS12TestServer) -> [UInt8]) throws -> TLSClientError? {
            var client = TLSClientHandshake(resuming(session)), server = TLS12TestServer(options)
            try client.receive(server.serverHello(for: client.takeOutput(at: .initial)), at: .initial)
            do { try client.receive(message(&server), at: level) } catch { return error }
            return nil
        }
        let unexpected = TLSClientError.failed(.unexpectedMessage)
        #expect(try error(options) { $0.certificate() } == unexpected)
        #expect(try error(options) { $0.serverHelloDone() } == unexpected)
        #expect(try error(options) { $0.newSessionTicket() } == unexpected)
        #expect(try error(options, at: .handshake) { $0.newSessionTicket() } == unexpected)
        #expect(try error(options) { $0.finished() } == unexpected)
        var renewing = options
        renewing.ticket = [1]
        #expect(try error(renewing, at: .handshake) { $0.finished() } == unexpected)
        #expect(try error(renewing) { $0.newSessionTicket() + $0.finished() } == unexpected)
        #expect(try error(renewing) { $0.newSessionTicket() } == nil)
    }

    /// Over records, however they're cut: this side's ChangeCipherSpec and Finished come last, and data both ways after them.
    @Test(arguments: [true, false], [1, 7, 10000]) func records(isRenewed: Bool, cut: Int) throws {
        var (session, options) = try servers(.ticket)
        if isRenewed { options.ticket = [1, 2, 3] }
        var client = TLSClientConnection(resuming(session)), server = TLS12TestServer(options)
        let hello = try client.written(), changeCipherSpec = TestRecords.plain(.changeCipherSpec, [1])
        var answer = try TestRecords.plain(.handshake, server.serverHello(for: Array(hello.dropFirst(5))))
        if isRenewed { answer += TestRecords.plain(.handshake, server.newSessionTicket()) }
        var reading = TLS12TestRecords(server.keys!.client), writing = TLS12TestRecords(server.keys!.server)
        answer += changeCipherSpec + writing.seal(server.finished(), .handshake)
        #expect(try client.take(answer, by: cut).isEmpty)
        #expect(client.status == .connected && client.isResumed == true && client.hasTickets == true)
        var sent = try client.written(Array("request".utf8))
        #expect(sent.starts(with: changeCipherSpec))
        sent.removeFirst(changeCipherSpec.count)
        let finished = try reading.open(&sent), isAccepted = server.accepts(finished.content)
        #expect(finished.type == .handshake && isAccepted)
        let request = try reading.open(&sent)
        #expect(request.type == .applicationData && request.content == Array("request".utf8) && sent.isEmpty)
        #expect(try client.take(writing.seal(Array("answer".utf8)), by: cut) == Array("answer".utf8))
        session = try #require(client.takeTickets(at: 5 * second).first)
        #expect(session.ticket == options.ticket ?? Array("a ticket".utf8))
    }

    /// ChangeCipherSpec before the ticket that was announced, or twice.
    @Test func changeCipherSpecOutOfPlace() throws {
        let (session, base) = try servers(.ticket)
        var options = base
        for isRenewed in [true, false] {
            options.ticket = isRenewed ? [1] : nil
            var client = TLSClientConnection(resuming(session)), server = TLS12TestServer(options)
            let hello = try client.written(), changeCipherSpec = TestRecords.plain(.changeCipherSpec, [1])
            let answer = try TestRecords.plain(.handshake, server.serverHello(for: Array(hello.dropFirst(5)))) + changeCipherSpec + (isRenewed ? [] : changeCipherSpec)
            #expect(throws: TLSClientError.failed(.unexpectedMessage)) { _ = try client.take(answer) }
        }
    }
}
