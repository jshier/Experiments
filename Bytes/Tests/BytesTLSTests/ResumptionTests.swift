import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

// Resumption: tickets taken and offered, the server's answers to them, and each rule of RFC 8446, 4.2.11 and 4.6.1, broken.

/// Expects what a call that changes something says: `#expect` takes no such call.
func check(_ value: Bool, sourceLocation: SourceLocation = #_sourceLocation) { #expect(value, sourceLocation: sourceLocation) }

private let second: UInt64 = 1_000_000_000

/// A client's configuration and what the server remembers of it.
private struct Session {
    var ticket: TLSSessionTicket
    var remembered: TestSession
}

private func clientConfiguration(quic: Bool = false, name: String = "example.com") -> TLSClientConfiguration {
    var configuration = TLSClientConfiguration(serverName: name, applicationProtocols: [Array("http/1.1".utf8)], quicTransportParameters: quic ? [0x01, 0x02, 0x40, 0x64] : nil)
    configuration.requestsTickets = true
    return configuration
}

/// Runs a handshake to its end, and says whether the certificate was asked about.
@discardableResult
private func complete(_ client: inout TLSClientHandshake, _ server: inout TestServer) throws -> Bool {
    var hello = client.takeOutput(at: .initial), isAsked = false
    if try server.options.cookie != nil || TestServer.Offer(hello).shares[server.options.group.rawValue] == nil {
        try client.receive(server.helloRetryRequest(for: hello), at: .initial)
        hello = client.takeOutput(at: .initial)
    }
    try client.receive(server.serverHello(for: hello), at: .initial)
    for message in server.flight() {
        try client.receive(message, at: .handshake)
        if client.status == .certificateDecision {
            isAsked = true
            try client.acceptCertificate()
        }
    }
    #expect(client.status == .complete)
    let flight = client.takeOutput(at: .handshake)
    #expect(server.accepts(flight))
    server.finish(with: flight)
    return isAsked
}

/// A session, from a full handshake with a server of `suite`.
private func makeSession(
    _ suite: TLSCipherSuite = .aes128GCMSHA256, _ ticket: TestServer.Ticket = .init(), at time: UInt64 = 0, quic: Bool = false
) throws -> Session {
    var options = TestServer.Options()
    options.suite = suite
    if quic { (options.transportParameters, options.applicationProtocol) = ([0x0F, 0x00], "http/1.1") }
    var client = TLSClientHandshake(clientConfiguration(quic: quic)), server = TestServer(options)
    try complete(&client, &server)
    try client.receive(ticket.message, at: .application)
    let taken = client.takeTickets(at: time)
    try #require(taken.count == 1)
    return Session(ticket: taken[0], remembered: server.session(ticket))
}

/// A server's options that take `session`.
private func options(_ session: Session, _ suite: TLSCipherSuite = .aes128GCMSHA256) -> TestServer.Options {
    var options = TestServer.Options()
    options.suite = suite
    options.sessions = [session.remembered]
    return options
}

/// The error a client that offers `session` ends in, with a server of these options.
private func outcome(_ session: Session, _ options: TestServer.Options) throws -> TLSClientError? {
    var configuration = clientConfiguration()
    check(configuration.resume(session.ticket, now: 0))
    var client = TLSClientHandshake(configuration), server = TestServer(options)
    do { try complete(&client, &server) } catch let error as TLSClientError { return error }
    return nil
}

@Suite struct ResumptionTests {
    // MARK: Going on

    /// Every suite, with a ticket from each: resumed where the hash is the same, by a HelloRetryRequest too, and a full handshake where it isn't. The resumed
    /// connection's own ticket resumes the next.
    @Test(arguments: TLSCipherSuite.allCases, TLSCipherSuite.allCases) func resumes(from old: TLSCipherSuite, to suite: TLSCipherSuite) throws {
        var session = try makeSession(old)
        for (group, cookie) in [(.x25519, nil), (.x25519MLKEM768, nil), (.secp384r1, nil), (.x25519, [1, 2, 3])] as [(TLSNamedGroup, [UInt8]?)] {
            var configuration = clientConfiguration()
            check(configuration.resume(session.ticket, now: second))
            var options = options(session, suite)
            (options.group, options.cookie) = (group, cookie)
            var client = TLSClientHandshake(configuration), server = TestServer(options)
            let isAsked = try complete(&client, &server)
            let fits = (old == .aes256GCMSHA384) == (suite == .aes256GCMSHA384)
            #expect(client.isResumed == fits)
            #expect((server.resumed != nil) == fits)
            #expect(isAsked == !fits)
            #expect(client.certificateChain == session.ticket.certificateChain)
            #expect(client.secret(.application, .client)?.array == server.clientApplication?.array)
            #expect(client.secret(.application, .server)?.array == server.serverApplication?.array)
            guard fits else { continue }
            var ticket = TestServer.Ticket()
            ticket.nonce = [9]
            try client.receive(ticket.message, at: .application)
            let taken = client.takeTickets(at: 0)
            session = try Session(ticket: #require(taken.first), remembered: server.session(ticket))
        }
    }

    /// What the ClientHello says: the ticket last, its age in milliseconds and hidden, the one mode, and after a HelloRetryRequest for a suite with another hash no
    /// ticket any more.
    @Test func hello() throws {
        let session = try makeSession(at: 5 * second)
        var configuration = clientConfiguration()
        check(configuration.resume(session.ticket, now: 7 * second + 3_999_999))
        var client = TLSClientHandshake(configuration)
        let hello = client.takeOutput(at: .initial)
        let offered = try #require(try TestServer.offeredTickets(TestServer.Offer(hello)))
        #expect(offered.identities.count == 1)
        #expect(offered.identities[0].ticket == Array("a ticket".utf8))
        #expect(offered.identities[0].age == 0xDEAD_BEEF &+ 2003)
        #expect(offered.binders[0].count == 32)

        var options = TestServer.Options()
        (options.suite, options.cookie) = (.aes256GCMSHA384, [1])
        var server = TestServer(options)
        try client.receive(server.helloRetryRequest(for: hello), at: .initial)
        let retry = client.takeOutput(at: .initial)
        #expect(try TestServer.Offer(retry)[41] == nil)
        // It can't be chosen then either.
        server.options.selectedIdentity = 0
        let answer = try server.serverHello(for: retry)
        #expect(throws: TLSClientError.failed(.illegalParameter)) { try client.receive(answer, at: .initial) }

        // Tickets are asked for, or not mentioned.
        let without = TLSClientHandshake(TLSClientConfiguration(serverName: "example.com")).firstHello
        #expect(try TestServer.Offer(without)[45] == nil)
        #expect(try TestServer.Offer(without)[41] == nil)
        #expect(try TestServer.Offer(TLSClientHandshake(clientConfiguration()).firstHello)[45] == [1, 1])
    }

    /// Without the ticket's key, a server makes a full handshake of it, or fails.
    @Test func serverForgot() throws {
        let session = try makeSession()
        var configuration = clientConfiguration()
        check(configuration.resume(session.ticket, now: 0))
        var client = TLSClientHandshake(configuration), server = TestServer()
        let isAsked = try complete(&client, &server)
        #expect(isAsked)
        #expect(client.isResumed == false)
        // One that pretends to know it.
        var options = TestServer.Options()
        options.selectedIdentity = 0
        client = TLSClientHandshake(configuration)
        server = TestServer(options)
        try client.receive(server.serverHello(for: client.takeOutput(at: .initial)), at: .initial)
        // (The secrets differ, so nothing it sends could be opened; its Finished is wrong too.)
        #expect(client.secret(.handshake, .server)?.array != server.serverHandshake?.array)
        try client.receive(server.encryptedExtensions(), at: .handshake)
        let finished = server.finished()
        #expect(throws: TLSClientError.failed(.decryptError)) { try client.receive(finished, at: .handshake) }
    }

    // MARK: A server that breaks the rules

    @Test func hostileAnswers() throws {
        let session = try makeSession()
        #expect(try outcome(session, options(session)) == nil)
        // An identity that wasn't offered.
        for identity in [1, 0xFFFF] as [UInt16] {
            var options = options(session)
            options.selectedIdentity = identity
            #expect(try outcome(session, options) == .failed(.illegalParameter))
        }
        // A suite with another hash.
        var other = options(session, .aes256GCMSHA384)
        other.selectedIdentity = 0
        #expect(try outcome(session, other) == .failed(.illegalParameter))
        // A certificate, or a request for one, from a server that has proved itself already.
        var certificate = options(session)
        certificate.sendsCertificateAnyway = true
        #expect(try outcome(session, certificate) == .failed(.unexpectedMessage))
        certificate.requestsCertificate = true
        #expect(try outcome(session, certificate) == .failed(.unexpectedMessage))
        // Its extension cut short, or with more after it.
        for length in [1, 3] {
            var options = options(session)
            options.edit = { type, message in
                guard type == .serverHello else { return }
                // It's the last extension: 41, a length of 2, and 0.
                let start = message.count - 6
                #expect(message[start...] == [0, 41, 0, 2, 0, 0])
                var body = Array(message[4..<start])
                body.appendExtension(41) { $0 += [UInt8](repeating: 0, count: length) }
                let block = 2 + 32 + 1 + 32 + 2 + 1
                let count = body.count - block - 2
                (body[block], body[block + 1]) = (UInt8(count >> 8), UInt8(truncatingIfNeeded: count))
                message = []
                message.appendMessage(type) { $0 += body }
            }
            #expect(try outcome(session, options) == .failed(.decodeError))
        }
    }

    /// Chosen when nothing was offered.
    @Test func unasked() throws {
        var options = TestServer.Options()
        options.selectedIdentity = 0
        var client = TLSClientHandshake(clientConfiguration()), server = TestServer(options)
        let answer = try server.serverHello(for: client.takeOutput(at: .initial))
        #expect(throws: TLSClientError.failed(.unsupportedExtension)) { try client.receive(answer, at: .initial) }
    }

    /// In a HelloRetryRequest, where it doesn't belong.
    @Test func inRetry() throws {
        let session = try makeSession()
        var configuration = clientConfiguration()
        check(configuration.resume(session.ticket, now: 0))
        var options = options(session)
        options.cookie = [1]
        options.edit = { type, message in
            guard type == .serverHello else { return }
            var body = Array(message.dropFirst(4))
            body.appendExtension(41) { $0 += [0, 0] }
            let block = 2 + 32 + 1 + 32 + 2 + 1
            let count = body.count - block - 2
            (body[block], body[block + 1]) = (UInt8(count >> 8), UInt8(truncatingIfNeeded: count))
            message = []
            message.appendMessage(type) { $0 += body }
        }
        var client = TLSClientHandshake(configuration), server = TestServer(options)
        let retry = try server.helloRetryRequest(for: client.takeOutput(at: .initial))
        #expect(throws: TLSClientError.failed(.illegalParameter)) { try client.receive(retry, at: .initial) }
    }

    // MARK: Tickets

    /// A connected client that takes tickets.
    private func connected(requesting: Bool = true, quic: Bool = false) throws -> TLSClientHandshake {
        var configuration = clientConfiguration(quic: quic)
        configuration.requestsTickets = requesting
        var options = TestServer.Options()
        if quic { (options.transportParameters, options.applicationProtocol) = ([0x0F, 0x00], "http/1.1") }
        var client = TLSClientHandshake(configuration), server = TestServer(options)
        try complete(&client, &server)
        return client
    }

    @Test func fields() throws {
        var client = try connected(), ticket = TestServer.Ticket()
        ticket.earlyData = 16384
        ticket.others = [0x0A, 0x0A, 0, 1, 7] // One nobody knows.
        try client.receive(ticket.message, at: .application)
        #expect(client.hasTickets == true)
        let taken = client.takeTickets(at: 42)
        #expect(client.hasTickets == false)
        let again = client.takeTickets(at: 43)
        #expect(again.isEmpty)
        let first = try #require(taken.first)
        #expect(first.maximumEarlyDataByteCount == 16384)
        #expect(first.lifetime == 7200)
        #expect(first.receivedAt == 42)
        #expect(first.serverName == "example.com")
        #expect(first.cipherSuite == .aes128GCMSHA256)
        #expect(first.quicTransportParameters == nil)
        #expect(first.certificateChain == client.certificateChain)

        // Nobody asked: skipped.
        client = try connected(requesting: false)
        try client.receive(ticket.message, at: .application)
        #expect(client.hasTickets == false)
    }

    /// Lifetimes of nothing and of years, tickets without end, and ones that are too long.
    @Test func bounds() throws {
        var client = try connected(), ticket = TestServer.Ticket()
        ticket.lifetime = 0
        try client.receive(ticket.message, at: .application)
        let none = client.takeTickets(at: 0)
        #expect(none.isEmpty)
        ticket.lifetime = .max
        try client.receive(ticket.message, at: .application)
        let taken = client.takeTickets(at: 10 * second)
        let long = try #require(taken.first)
        #expect(long.lifetime == 604_800)
        #expect(!long.isExpired(now: (10 + 604_799) * second))
        #expect(long.isExpired(now: (10 + 604_800) * second))
        #expect(long.isExpired(now: 9 * second)) // A clock that went back.
        ticket.lifetime = 60
        for _ in 0..<1000 {
            try client.receive(ticket.message, at: .application)
        }
        let kept = client.takeTickets(at: 0)
        #expect(kept.count == 4)
        for (count, isKept) in [(8 << 10, true), (8 << 10 + 1, false), (65535, false)] {
            ticket.ticket = [UInt8](repeating: 1, count: count)
            try client.receive(ticket.message, at: .application)
            let kept = client.takeTickets(at: 0)
            #expect(kept.isEmpty == !isKept)
        }
    }

    /// Every message cut short, and what's wrong in one.
    @Test func malformed() throws {
        var ticket = TestServer.Ticket()
        ticket.earlyData = 1
        let message = ticket.message
        for count in 4..<message.count {
            var cut: [UInt8] = []
            cut.appendMessage(.newSessionTicket) { $0 += message[4..<count] }
            var client = try connected()
            #expect(throws: TLSClientError.failed(.decodeError)) { try client.receive(cut.span.bytes, at: .application) }
        }
        ticket.others = [0, 42, 0, 4, 0, 0, 0, 1]
        var client = try connected()
        #expect(throws: TLSClientError.failed(.illegalParameter)) { try client.receive(ticket.message, at: .application) }
        ticket = TestServer.Ticket()
        ticket.ticket = []
        client = try connected()
        #expect(throws: TLSClientError.failed(.decodeError)) { try client.receive(ticket.message, at: .application) }
        ticket = TestServer.Ticket()
        ticket.others = [0, 42, 0, 5, 0, 0, 0, 1, 1]
        client = try connected()
        #expect(throws: TLSClientError.failed(.decodeError)) { try client.receive(ticket.message, at: .application) }
        // QUIC's limit is all or nothing.
        client = try connected(quic: true)
        ticket = TestServer.Ticket()
        ticket.earlyData = .max
        try client.receive(ticket.message, at: .application)
        ticket.earlyData = 1
        #expect(throws: TLSClientError.failed(.illegalParameter)) { try client.receive(ticket.message, at: .application) }
        #expect(client.hasForbiddenEarlyDataLimit == true)
    }

    /// Before the handshake is over there are none.
    @Test func tooSoon() throws {
        let ticket = TestServer.Ticket().message
        for step in 0..<4 {
            var client = TLSClientHandshake(clientConfiguration()), server = TestServer()
            let answer = try server.serverHello(for: client.takeOutput(at: .initial))
            var level = TLSEncryptionLevel.initial
            if step > 0 {
                try client.receive(answer, at: .initial)
                level = .handshake
                for message in server.flight().prefix(step - 1) {
                    try client.receive(message, at: .handshake)
                }
            }
            #expect(throws: TLSClientError.failed(.unexpectedMessage)) { try client.receive(ticket, at: level) }
        }
    }

    /// What isn't offered: a ticket that's too old, another server's, the other transport's, or of no suite's hash, and one renewed for more than a week.
    @Test func refusedOffers() throws {
        let session = try makeSession(at: second)
        var configuration = clientConfiguration()
        check(configuration.resume(session.ticket, now: second))
        check(configuration.resume(session.ticket, now: 7200 * second))
        check(!configuration.resume(session.ticket, now: 7201 * second))
        #expect(try TestServer.Offer(TLSClientHandshake(configuration).firstHello)[41] == nil)
        check(!configuration.resume(session.ticket, now: 0))
        var other = clientConfiguration(name: "example.org")
        check(!other.resume(session.ticket, now: second))
        configuration.cipherSuites = [.aes256GCMSHA384]
        check(!configuration.resume(session.ticket, now: second))
        var old = TLSClientConfiguration(serverName: "example.com", maximumVersion: .tls1_2)
        check(!old.resume(session.ticket, now: second))
        // The transports don't share.
        var overQUIC = clientConfiguration(quic: true)
        overQUIC.resume(session.ticket, now: second)
        #expect(try TestServer.Offer(TLSClientHandshake(overQUIC).firstHello)[41] == nil)
        let quicSession = try makeSession(quic: true)
        #expect(quicSession.ticket.quicTransportParameters == [0x0F, 0x00])
        var overTCP = clientConfiguration()
        overTCP.resume(quicSession.ticket, now: 0)
        #expect(try TestServer.Offer(TLSClientHandshake(overTCP).firstHello)[41] == nil)

        // Renewed each day; the eighth time there's to be a certificate again.
        var ticket = TestServer.Ticket()
        ticket.lifetime = .max
        var current = try makeSession(.aes128GCMSHA256, ticket)
        for day in 1...7 as ClosedRange<UInt64> {
            let time = day * 86400 * second
            var configuration = clientConfiguration()
            guard configuration.resume(current.ticket, now: time) else {
                #expect(day == 7)
                break
            }
            #expect(day < 7)
            var client = TLSClientHandshake(configuration), server = TestServer(options(current))
            let isAsked = try complete(&client, &server)
            #expect(!isAsked)
            try client.receive(ticket.message, at: .application)
            let taken = client.takeTickets(at: time)
            current = try Session(ticket: #require(taken.first), remembered: server.session(ticket))
        }
    }

    // MARK: Over records

    /// Tickets in records of their own, split, and between data; then a connection resumed with one.
    @Test(arguments: [Int.max, 1, 7]) func overRecords(size: Int) throws {
        var server = TestServer(), session: Session?
        for _ in 0..<2 {
            var configuration = clientConfiguration()
            if let session {
                check(configuration.resume(session.ticket, now: 0))
                server = TestServer(options(session))
            }
            var client = TLSClientConnection(configuration)
            let hello = try server.serverHello(for: Array(client.written().dropFirst(5)))
            var sealing = TestRecords(server.serverHandshake!)
            _ = try client.take(TestRecords.plain(.handshake, hello) + sealing.seal(Array(server.flight().joined()), .handshake), by: size)
            #expect(client.status == .connected)
            #expect(client.isResumed == (session != nil))
            var last = try Array(client.written().dropFirst(6)), opening = TestRecords(server.clientHandshake!)
            let flight = try opening.open(&last).content
            #expect(server.accepts(flight))
            server.finish(with: flight)
            var writing = TestRecords(server.serverApplication!)
            let ticket = TestServer.Ticket(), message = ticket.message
            let records = writing.seal(message, .handshake) + writing.seal(Array("data".utf8)) + writing.seal(Array(message[..<9]), .handshake)
                + writing.seal(Array(message[9...]), .handshake)
            let data = try client.take(records, by: size)
            #expect(data == Array("data".utf8))
            #expect(client.hasTickets == true)
            let tickets = client.takeTickets(at: 0)
            #expect(tickets.count == 2)
            session = Session(ticket: tickets[0], remembered: server.session(ticket))
            // One that's wrong ends the connection.
            var broken = ticket
            broken.ticket = []
            let bad = writing.seal(broken.message, .handshake)
            #expect(throws: TLSClientError.failed(.decodeError)) { try client.take(bad) }
            #expect(client.status == .failed)
        }
    }
}

private extension TLSClientHandshake {
    /// A new handshake's ClientHello.
    var firstHello: [UInt8] {
        consuming get {
            var client = self
            return client.takeOutput(at: .initial)
        }
    }
}
