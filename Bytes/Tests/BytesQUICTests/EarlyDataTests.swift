import Bytes
import BytesCrypto
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

// Early data over QUIC (0-RTT): taken, refused, lost, held to the limits of the connection before, and answers no server may give.

private let oneWay: UInt64 = 5_000_000

private func tls(offersEarlyData: Bool = true, smallHello: Bool = true) -> TLSClientConfiguration {
    var configuration = QUICTestLink.tlsConfiguration(offersPostQuantumKeyExchange: !smallHello)
    configuration.requestsTickets = true
    configuration.offersEarlyData = offersEarlyData
    return configuration
}

/// A connection whose server gives a ticket: that, and what the server keeps.
private func session(_ options: QUICTestServer.Options = QUICTestServer.Options(), earlyData: UInt32? = .max) throws -> (TLSSessionTicket, TestSession, at: UInt64) {
    let link = QUICTestLink(options, tls: tls())
    #expect(link.connect())
    var ticket = TestServer.Ticket()
    ticket.earlyData = earlyData
    let kept = link.server.give(ticket)
    #expect(link.run { $0.client.hasTickets })
    let tickets = link.client.takeTickets(at: link.now)
    return try (#require(tickets.first), kept, link.now)
}

private struct Setup {
    /// The first connection's server, and the second's.
    var first = QUICTestServer.Options(), options = QUICTestServer.Options()
    var network = QUICTestLink.Network(), seed: UInt64 = 1, smallHello = true, offersEarlyData = true, earlyData: UInt32? = .max
    var keepsSession = true

    init(isTaken: Bool = true) { options.acceptsEarlyData = isTaken }

    /// The second connection, which nothing has been sent on yet.
    func link() throws -> QUICTestLink {
        let (ticket, kept, time) = try session(first, earlyData: earlyData)
        var options = options, configuration = tls(offersEarlyData: offersEarlyData, smallHello: smallHello)
        if keepsSession { options.tls.sessions = [kept] }
        let isOffered = configuration.resume(ticket, now: time)
        #expect(isOffered)
        return QUICTestLink(options, tls: configuration, network: network, seed: seed)
    }
}

/// Opens a stream and writes to it, to its end if there's room.
@discardableResult
private func request(_ link: QUICTestLink, _ bytes: [UInt8], ends: Bool = true) throws -> QUICStreamID {
    let opened = link.client.openStream()
    let id = try #require(opened), written = link.client.write(bytes.span.bytes, to: id)
    #expect(written == bytes.count)
    if ends { link.client.finish(id) }
    return id
}

private func has(_ link: QUICTestLink, _ id: QUICStreamID, _ bytes: [UInt8]) -> Bool {
    link.server.streams[id.rawValue].map { $0.isComplete && $0.received == bytes } ?? false
}

struct EarlyDataTests {
    private let bytes = Array("GET /".utf8)

    /// The request goes with the ClientHello, and the server has it before the handshake is over; the answer takes a round trip.
    @Test(arguments: TLSCipherSuite.allCases, [true, false]) func taken(suite: TLSCipherSuite, smallHello: Bool) throws {
        var setup = Setup()
        (setup.first.tls.suite, setup.options.tls.suite, setup.smallHello) = (suite, suite, smallHello)
        let link = try setup.link()
        #expect(link.client.takesEarlyData == true && link.client.availableStreamCount() == 100)
        let id = try request(link, bytes)
        #expect(link.run { has($0, id, bytes) })
        #expect(link.now == 1_000_000_000 + oneWay && !link.server.isHandshakeComplete)
        link.server.send(Array("answer".utf8), on: id.rawValue, isFinal: true)
        #expect(link.connect())
        #expect(link.client.isEarlyDataAccepted == true && link.client.isResumed == true && link.client.takesEarlyData == false)
        #expect(link.client.earlyByteCount == bytes.count)
        #expect(link.run { $0.read[id.rawValue] == Array("answer".utf8) })
        // More on the connection, as ever.
        let next = try request(link, SampleBytes.random(50_000))
        #expect(link.run { $0.server.streams[next.rawValue]?.isComplete == true && $0.client.hasDeliveredEverything })
        #expect(link.server.violations.isEmpty && link.client.error == nil)
        #expect(link.server.readEarlyPacketCount == link.server.earlyPacketCount && link.server.earlyPacketCount > 0)
    }

    enum Refusal: CaseIterable { case saysNothing, forgotSession, asksAgain, otherSuite }

    /// A server that doesn't take it never reads it: the same streams from their beginnings, once there are keys, and the limits of now.
    @Test(arguments: Refusal.allCases, [5, 300_000]) func refused(_ refusal: Refusal, count: Int) throws {
        var setup = Setup(isTaken: refusal == .asksAgain)
        switch refusal {
        case .saysNothing: break
        case .forgotSession: setup.keepsSession = false
        case .asksAgain: (setup.options.asksAgain, setup.options.tls.group) = (true, .secp384r1)
        case .otherSuite: setup.options.tls.suite = .aes256GCMSHA384
        }
        let link = try setup.link(), data = SampleBytes.random(count)
        let first = try request(link, data), second = try request(link, bytes, ends: false)
        #expect(link.connect())
        #expect(link.client.isEarlyDataAccepted == false && link.client.isResumed == (refusal == .saysNothing || refusal == .asksAgain))
        // (No more of it than the first window lets out.)
        #expect(link.client.earlyByteCount > 0 && link.client.earlyByteCount <= 12_000)
        // What's written after goes on where it was.
        let written = link.client.write(bytes.span.bytes, to: second)
        #expect(written == bytes.count)
        link.client.finish(second)
        #expect(link.run { has($0, first, data) && has($0, second, bytes + bytes) && $0.client.hasDeliveredEverything })
        #expect(link.server.earlyPacketCount > 0 && link.server.readEarlyPacketCount == 0)
        #expect(link.server.violations.isEmpty && link.client.error == nil)
    }

    /// A Retry: the same early data by the same key, in new packets to the new ID.
    @Test(arguments: [true, false], [5, 9_000]) func retry(isTaken: Bool, count: Int) throws {
        var setup = Setup(isTaken: isTaken)
        setup.options.retryToken = [7, 7, 7]
        let link = try setup.link(), data = SampleBytes.random(count), id = try request(link, data)
        #expect(link.connect())
        #expect(link.run { has($0, id, data) && $0.client.hasDeliveredEverything })
        #expect(link.client.isEarlyDataAccepted == isTaken && (link.server.readEarlyPacketCount > 0) == isTaken)
        #expect(link.server.earlyDestinations.contains(setup.options.retryConnectionID))
        #expect(link.server.violations.isEmpty && link.client.error == nil)
    }

    /// A server that hasn't this version: early data goes nowhere, and the connection says why.
    @Test func versionNegotiation() throws {
        let link = try Setup().link()
        try request(link, bytes)
        var first: [UInt8]?
        link.delay = { datagram, isToClient, _ in
            if !isToClient { first = first ?? datagram }
            return nil
        }
        link.pump()
        let sent = try #require(first), header = try #require(QUICTestServer.header(sent))
        let ids = [UInt8(header.source.count)] + header.source + [UInt8(header.destination.count)] + header.destination
        link.deliver([0x80, 0, 0, 0, 0] + ids + [0x6B, 0x33, 0x43, 0xCF])
        #expect(link.client.error == .versionNegotiation([0x6B33_43CF]))
        link.pump()
        #expect(link.client.nextTimeout == nil)
    }

    /// The limits remembered hold until the server's new ones are there.
    @Test func remembersLimits() throws {
        var setup = Setup()
        setup.first.editParameters = {
            ($0.initialMaximumData, $0.initialMaximumStreamDataBidirectionalRemote) = (3000, 2000)
            ($0.initialMaximumStreamsBidirectional, $0.initialMaximumStreamsUnidirectional) = (2, 0)
        }
        let link = try setup.link(), data = SampleBytes.random(20_000)
        let first = try request(link, data), second = try request(link, data)
        let more = [link.client.openStream(), link.client.openStream(bidirectional: false)]
        #expect(more == [nil, nil])
        #expect(link.run { $0.server.readEarlyPacketCount == $0.server.earlyPacketCount && $0.server.earlyPacketCount > 0 && !$0.server.isHandshakeComplete })
        var early = 0
        link.onEvent = { link, event in if event == .established { early = link.client.earlyByteCount } }
        #expect(link.connect())
        #expect(early == 3000 && link.client.isEarlyDataAccepted == true)
        #expect(link.events.contains(.streamsAvailable))
        let third = try request(link, bytes)
        #expect(link.run { has($0, first, data) && has($0, second, data) && has($0, third, bytes) })
        #expect(link.server.violations.isEmpty && link.client.error == nil)
    }

    /// Reduced by a server that takes early data: an error, whichever it is. By one that doesn't: its right.
    @Test(arguments: 0..<7, [true, false]) func reducedLimits(which: Int, isTaken: Bool) throws {
        var setup = Setup(isTaken: isTaken)
        setup.first.editParameters = { $0.activeConnectionIDLimit = 4 }
        setup.options.editParameters = {
            $0.activeConnectionIDLimit = 4
            switch which {
            case 0: $0.initialMaximumData -= 1
            case 1: $0.initialMaximumStreamDataBidirectionalRemote -= 1
            case 2: $0.initialMaximumStreamDataUnidirectional -= 1
            case 3: $0.initialMaximumStreamsBidirectional -= 1
            case 4: $0.initialMaximumStreamsUnidirectional -= 1
            case 5: $0.activeConnectionIDLimit -= 1
            default: $0.initialMaximumStreamsBidirectional += 1
            }
        }
        let link = try setup.link(), id = try request(link, bytes), isWrong = isTaken && which < 6
        link.run { $0.client.error != nil || $0.client.isConfirmed && has($0, id, bytes) }
        #expect(link.client.error == (isWrong ? .protocolError(.protocolViolation) : nil))
        #expect(isWrong || has(link, id, bytes))
    }

    /// Refused, and with fewer streams and smaller windows than there were: those too many wait until they're allowed, and one given up meanwhile is only that.
    @Test func refusedWithLess() throws {
        var setup = Setup(isTaken: false)
        setup.options.streamWindow = 1000
        setup.options.editParameters = { $0.initialMaximumStreamsBidirectional = 1 }
        let link = try setup.link(), data = SampleBytes.random(5000)
        let ids = try (0..<4).map { _ in try request(link, data) }
        #expect(link.connect())
        #expect(link.run { has($0, ids[0], data) })
        link.client.cancel(ids[3], code: 9)
        link.pump()
        #expect(link.server.streams.keys.sorted() == [0])
        #expect(link.client.availableStreamCount() == 0)
        link.server.inject([0x12, 0x40, 100])
        #expect(link.run { has($0, ids[1], data) && has($0, ids[2], data) && $0.server.streams[12]?.resetCode == 9 })
        #expect(link.client.error == nil && link.server.violations.isEmpty)
    }

    /// One given up while it's early data: reset and stopped, in 1-RTT packets again if those before weren't read.
    @Test(arguments: [true, false]) func cancelled(isTaken: Bool) throws {
        let link = try Setup(isTaken: isTaken).link(), first = try request(link, bytes, ends: false), second = try request(link, bytes)
        link.pump()
        link.client.cancel(first, code: 5)
        #expect(link.connect())
        #expect(link.run { $0.server.streams[first.rawValue]?.resetCode == 5 && has($0, second, bytes) && $0.client.hasDeliveredEverything })
        #expect(link.server.streams[first.rawValue]?.finalSize == (isTaken ? bytes.count : 0))
        #expect(link.server.violations.isEmpty && link.client.error == nil)
    }

    /// Any one datagram lost, or late: either side's, and the client's Finished among them, whose 0-RTT packets the server has acknowledged by then.
    @Test(arguments: [true, false], [true, false]) func oneLost(isTaken: Bool, smallHello: Bool) throws {
        for (isLost, keeps, count) in [(true, true, 5), (true, false, 5), (false, true, 5), (false, false, 5), (true, true, 8000)] {
            for toClient in [true, false] {
                for index in 0..<8 {
                    var setup = Setup(isTaken: isTaken)
                    (setup.smallHello, setup.options.keepsEarlyPackets) = (smallHello, keeps)
                    let link = try setup.link(), data = SampleBytes.random(count), id = try request(link, data)
                    link.delay = { _, isToClient, number in isToClient == toClient && number == index ? (isLost ? nil : 7_000_000) : 0 }
                    #expect(link.connect())
                    #expect(link.run { has($0, id, data) && $0.client.hasDeliveredEverything }, "\(index) \(toClient) \(isLost) \(keeps) \(count)")
                    #expect(link.server.violations.isEmpty && link.client.error == nil)
                    #expect(link.client.isEarlyDataAccepted == isTaken)
                    #expect(link.now < 1_000_000_000 + 3_000_000_000, "\(index) \(toClient) \(isLost) \(keeps) \(count): \(link.now)")
                }
            }
        }
    }

    /// Networks that do everything at once.
    @Test(arguments: 0..<24) func badNetworks(seed: UInt64) throws {
        var setup = Setup(isTaken: seed % 3 != 0)
        setup.network = QUICTestLink.Network(jitter: 8_000_000, loss: 150, duplication: 100, corruption: 30)
        (setup.seed, setup.smallHello, setup.options.keepsEarlyPackets) = (seed, seed % 2 == 0, seed % 5 != 0)
        if seed % 4 == 1 { setup.options.retryToken = [1, 2] }
        if seed % 7 == 2 { (setup.options.asksAgain, setup.options.tls.group) = (true, .secp384r1) }
        let link = try setup.link(), datas = [5, 3000, 40_000].map { SampleBytes.random($0, seed: seed) }
        let ids = try datas.map { try request(link, $0) }
        #expect(link.connect())
        #expect(link.run { link in zip(ids, datas).allSatisfy { has(link, $0, $1) } })
        #expect(link.server.violations.isEmpty && link.client.error == nil)
    }

    /// The server goes while early data is on its way.
    @Test func closedMidFlight() throws {
        let link = try Setup().link()
        try request(link, SampleBytes.random(100_000))
        #expect(link.run { $0.server.earlyPacketCount > 3 })
        link.server.inject([0x1C, 0x02, 0, 0], level: 1)
        link.run { $0.client.error != nil }
        #expect(link.client.error == .peerClosed(.connectionRefused, reason: []))
    }

    /// Given up before the server has said anything: the end is said in an Initial packet only.
    @Test func closedByClient() throws {
        let link = try Setup().link()
        try request(link, bytes)
        link.pump()
        link.client.close(code: 0x100, now: link.now)
        link.run { $0.server.closed != nil }
        #expect(link.server.closed?.type == 0x1C && link.server.closed?.code == 0x0C)
        #expect(link.server.violations.isEmpty)
    }

    /// Taken without the session, or after a HelloRetryRequest: TLS's errors.
    @Test func wronglyTaken() throws {
        var setup = Setup(isTaken: false)
        setup.options.tls.earlyDataAnswer = []
        setup.keepsSession = false
        for asksAgain in [false, true] {
            if asksAgain { (setup.options.asksAgain, setup.options.tls.group) = (true, .secp384r1) }
            let link = try setup.link()
            try request(link, bytes)
            link.run { $0.client.error != nil }
            #expect(link.client.error == .tls(.failed(.illegalParameter)))
        }
    }

    /// When there's none: not asked for, no such ticket, or limits that allow none.
    @Test func notOffered() throws {
        func outcome(_ change: (inout Setup) -> Void) throws -> Bool {
            var setup = Setup()
            change(&setup)
            let link = try setup.link(), takes = link.client.takesEarlyData && link.client.openStream() != nil
            #expect(link.connect() && link.client.isResumed == true && link.server.earlyPacketCount == 0)
            return takes
        }
        #expect(try outcome { _ in })
        #expect(try !outcome { $0.offersEarlyData = false })
        #expect(try !outcome { $0.earlyData = nil })
        #expect(try !outcome { $0.earlyData = 0 })
        #expect(try !outcome { $0.first.editParameters = { $0.initialMaximumStreamsBidirectional = 0 } })
    }
}
