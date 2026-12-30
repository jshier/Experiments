import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import BytesTLSTestSupport
import Testing

/// A client's own connection ID, by which several connections have one socket.
struct ConnectionIDTests {
    private static let id: UInt64 = 0x1122_3344_5566_7788
    /// As it goes in a packet.
    private static let idBytes: [UInt8] = [0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11]

    private static func link(_ options: QUICTestServer.Options = QUICTestServer.Options(), id: UInt64? = id, seed: UInt64 = 1) -> QUICTestLink {
        var configuration = QUICConfiguration()
        configuration.connectionID = id
        return QUICTestLink(options, configuration, seed: seed)
    }

    /// Whose a datagram is, as whoever reads the socket sees it.
    private static func owner(_ datagram: [UInt8]) -> UInt64? { QUICClientConnection.connectionID(of: datagram.span.bytes) }

    @Test(arguments: [false, true]) func goesInEveryPacket(retries: Bool) {
        var options = QUICTestServer.Options()
        if retries { options.retryToken = [1, 2, 3] }
        let link = Self.link(options)
        link.recorded = []
        #expect(link.connect())
        #expect(link.server.clientID == Self.idBytes && link.server.clientParameters?.initialSourceConnectionID == QUICConnectionID(Self.id))
        let stream = link.client.openStream()!
        let written = link.client.write(([1, 2, 3] as [UInt8]).span.bytes, to: stream)
        #expect(written == 3)
        link.server.send([4, 5], on: stream.rawValue, isFinal: true)
        #expect(link.run { $0.read[stream.rawValue] == [4, 5] })
        #expect(link.server.violations.isEmpty && link.client.error == nil)
        let datagrams = link.recorded ?? []
        #expect(datagrams.count > 3 && datagrams.allSatisfy { Self.owner($0) == Self.id })
        #expect(datagrams.contains { $0[0] & 0x80 != 0 } && datagrams.contains { $0[0] & 0x80 == 0 })
    }

    private func matches(_ tokens: QUICResetTokens?, _ datagram: [UInt8]) -> Bool { tokens?.match(datagram.span.bytes) ?? false }

    /// What says nothing of whose it is, or not in eight bytes.
    @Test func ownersOfNothing() {
        #expect(Self.owner([]) == nil && Self.owner([0x40]) == nil && Self.owner([0x40] + Self.idBytes.dropLast()) == nil)
        #expect(Self.owner([0x40] + Self.idBytes) == Self.id)
        let long: [UInt8] = [0xC0, 0, 0, 0, 1, 8] + Self.idBytes
        #expect(Self.owner(long) == Self.id && Self.owner(long.dropLast()) == nil)
        for count in [0, 7, 9, 20] as [UInt8] {
            var other = long + [UInt8](repeating: 0, count: 20)
            other[5] = count
            #expect(Self.owner(other) == nil)
        }
        // (A Version Negotiation packet has the same places.)
        #expect(Self.owner([0x80, 0, 0, 0, 0, 8] + Self.idBytes + [0]) == Self.id)
    }

    /// One connection's datagrams given to another are nothing to it, and both go on.
    @Test func neighbours() {
        let one = Self.link(id: 1, seed: 1), other = Self.link(id: 2, seed: 2), alone = Self.link(id: nil, seed: 3)
        for link in [one, other, alone] {
            link.recorded = []
            #expect(link.connect())
        }
        let links = [one, other, alone]
        for link in links {
            for neighbour in links where neighbour !== link {
                for datagram in neighbour.recorded! { link.deliver(datagram) }
                link.deliver(neighbour.server.packet([0x01], level: 2))
            }
        }
        for link in links {
            #expect(link.client.error == nil)
            let stream = link.client.openStream()!
            link.client.finish(stream)
            link.server.send([9], on: stream.rawValue, isFinal: true)
            #expect(link.run { $0.read[stream.rawValue] == [9] } && link.server.violations.isEmpty)
        }
    }

    /// Before the handshake too: an answer that names another ID isn't one.
    @Test func answersToOthers() {
        let link = Self.link()
        link.pump()
        #expect(link.run { $0.server.originalDestination != nil })
        let original = link.server.originalDestination!, versions: [UInt8] = [0x6B, 0x33, 0x43, 0xCF]
        func negotiation(_ id: [UInt8]) -> [UInt8] { [0x80, 0, 0, 0, 0, UInt8(id.count)] + id + [8] + original + versions }
        link.deliver(negotiation([]))
        link.deliver(negotiation([1] + Self.idBytes.dropFirst()))
        link.deliver(QUICTestServer.retry(originalDestination: original, source: [9], token: [1]))
        #expect(link.client.error == nil)
        #expect(link.connect() && link.server.initialTokens.allSatisfy(\.isEmpty))

        let told = Self.link()
        told.pump()
        #expect(told.run { $0.server.originalDestination != nil })
        told.deliver([0x80, 0, 0, 0, 0, 8] + Self.idBytes + [8] + told.server.originalDestination! + versions)
        #expect(told.client.error == .versionNegotiation([0x6B33_43CF]))
    }

    @Test func resetTokens() {
        var options = QUICTestServer.Options()
        options.editParameters = { $0.statelessResetToken = SIMD16(repeating: 0x5A) }
        let link = Self.link(options)
        #expect(link.client.takeResetTokens() == nil)
        #expect(link.connect())
        let first = link.client.takeResetTokens()
        #expect(first != nil && link.client.takeResetTokens() == nil)
        func datagram(_ byte: UInt8, _ first: UInt8 = 0x41, count: Int = 30) -> [UInt8] { [first] + [UInt8](repeating: 3, count: count) + [UInt8](repeating: byte, count: 16) }
        #expect(matches(first, datagram(0x5A)) && matches(first, datagram(0x5A, count: 4)))
        #expect(!matches(first, datagram(0x5B)) && !matches(first, datagram(0x5A, 0xC1)) && !matches(first, datagram(0x5A, count: 3)))
        for index in 31..<47 {
            var other = datagram(0x5A)
            other[index] ^= 0x10
            #expect(!matches(first, other))
        }
        // Another of the server's IDs has another token, and the first stays good.
        #expect(link.deliver(frames: [0x18, 1, 0, 8, 1, 2, 3, 4, 5, 6, 7, 8] + [UInt8](repeating: 0x77, count: 16)) == nil)
        let both = link.client.takeResetTokens()
        #expect(matches(both, datagram(0x5A)) && matches(both, datagram(0x77)) && !matches(both, datagram(0)))
        // It names no connection's ID, but by chance.
        link.deliver(datagram(0x5B))
        #expect(link.client.error == nil)
        link.deliver(datagram(0x77))
        #expect(link.client.error == .statelessReset)
    }

    /// No token is no token of zeros.
    @Test func noResetTokens() {
        let link = Self.link()
        #expect(link.connect())
        let tokens = link.client.takeResetTokens()
        #expect(!matches(tokens, [0x41] + [UInt8](repeating: 0, count: 40)))
    }

    /// Damaged and cut datagrams, with the ID there and without.
    @Test func fuzz() {
        let link = Self.link()
        #expect(link.connect())
        var random = SplitMix64(seed: 99)
        for round in 0..<4000 {
            var datagram = round & 1 == 0 ? link.server.packet([0x01] + [UInt8](repeating: 0, count: 30), level: 2) : [0x40 | UInt8(random.next() & 0x3F)] + Self.idBytes + random.bytes(60)
            if round & 2 == 0 { datagram[Int(random.next() % UInt64(datagram.count))] ^= 1 << (random.next() % 8) }
            if round & 4 == 0 { datagram.removeLast(Int(random.next() % UInt64(datagram.count + 1))) }
            link.deliver(datagram)
        }
        #expect(link.client.error == nil)
        let stream = link.client.openStream()!
        link.client.finish(stream)
        link.server.send([9], on: stream.rawValue, isFinal: true)
        #expect(link.run { $0.read[stream.rawValue] == [9] })
    }
}
