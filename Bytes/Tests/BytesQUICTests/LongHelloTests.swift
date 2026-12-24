import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTesting
import BytesTLS
import BytesTLSTestSupport
import Testing

/// A ClientHello with an ML-KEM-768 share takes two Initial packets, in a datagram each: any of them lost, late, or alone in being
/// acknowledged.
struct LongHelloTests {
    static func link(retries: Bool = false, asksAgain: Bool = false) -> QUICTestLink {
        var options = QUICTestServer.Options()
        options.tls.group = asksAgain ? .secp384r1 : .x25519MLKEM768
        options.asksAgain = asksAgain
        if retries { options.retryToken = [7, 7, 7] }
        return QUICTestLink(options)
    }

    private func isInitial(_ datagram: [UInt8]) -> Bool { QUICTestServer.header(datagram)?.type == .initial }

    /// Two full datagrams at once, before anything has come back, each an Initial packet and nothing else.
    @Test func twoDatagrams() {
        let link = Self.link()
        var first: [[UInt8]] = []
        link.delay = { datagram, isToClient, _ in
            if !isToClient { first.append(datagram) }
            return 0
        }
        link.pump()
        #expect(first.map(\.count) == [1200, 1200])
        #expect(first.allSatisfy { QUICTestServer.header($0)?.type == .initial && QUICTestServer.header($0)?.end == 1200 })
        #expect(link.connect() && link.server.violations.isEmpty)
        // As many round trips as with a short one.
        #expect(link.now == 1_000_000_000 + 4 * 5_000_000)
    }

    /// The second datagram lost: the server acknowledges the first alone, and has nothing else to say until the rest comes.
    @Test func secondLost() {
        let link = Self.link()
        var answers = 0
        link.delay = { _, isToClient, index in
            if isToClient { answers += 1 }
            return !isToClient && index == 1 ? nil : 0
        }
        #expect(link.run { _ in answers == 1 })
        #expect(!link.server.isHandshakeComplete && link.now == 1_005_000_000)
        #expect(link.connect() && link.server.violations.isEmpty)
        // The first's acknowledgement measured the path: the rest goes again after a few round trips, not after the first second.
        #expect(link.now < 1_100_000_000)
    }

    @Test func reordered() {
        for (retries, asksAgain) in [(false, false), (true, false), (false, true), (true, true)] {
            for late in 0..<4 {
                let link = Self.link(retries: retries, asksAgain: asksAgain)
                link.delay = { _, isToClient, index in !isToClient && index == late ? 2_000_000 : 0 }
                #expect(link.connect() && link.server.violations.isEmpty, "\(late) late, Retry \(retries), HelloRetryRequest \(asksAgain)")
            }
        }
    }

    /// Every token's Initial packets carry the hello from its start, in two datagrams again.
    @Test func retry() {
        let link = Self.link(retries: true)
        var sent: [[UInt8]] = []
        link.delay = { datagram, isToClient, _ in
            if !isToClient { sent.append(datagram) }
            return 0
        }
        #expect(link.connect() && link.server.violations.isEmpty)
        #expect(sent.prefix(4).allSatisfy { $0.count == 1200 && isInitial($0) })
        #expect(sent.prefix(4).map { QUICTestServer.header($0)?.token.isEmpty } == [true, true, false, false])
    }

    /// Any of the first two datagrams from the client lost, with any of the server's first two.
    @Test(arguments: [false, true]) func lost(asksTwice: Bool) {
        for lost in 0..<16 {
            Self.connect(losing: lost, of: 2, retries: asksTwice, asksAgain: asksTwice)
        }
    }

    /// Connects while losing those of the first `count` datagrams each way whose bits are set in `lost`, the client's first.
    static func connect(losing lost: Int, of count: Int, retries: Bool, asksAgain: Bool) {
        let link = link(retries: retries, asksAgain: asksAgain)
        link.delay = { _, isToClient, index in index < count && lost & 1 << (index + (isToClient ? count : 0)) != 0 ? nil : 0 }
        #expect(link.connect() && link.server.violations.isEmpty, "\(lost) lost: \(String(describing: link.client.error)) \(link.server.violations)")
    }

    /// Without the hybrid, the hello fits one datagram, as before.
    @Test func shortHello() {
        let link = QUICTestLink(tls: QUICTestLink.tlsConfiguration(offersPostQuantumKeyExchange: false))
        var sent = 0
        link.delay = { _, isToClient, _ in
            if !isToClient { sent += 1 }
            return 0
        }
        link.pump()
        #expect(sent == 1)
        #expect(link.connect() && link.server.violations.isEmpty)
    }
}

@Suite(.bulk) struct LongHelloBulkTests {
    /// Of the first four datagrams each way, every set lost.
    @Test(arguments: 0..<256) func lost(set: Int) {
        for (retries, asksAgain) in [(false, false), (true, false), (false, true), (true, true)] {
            LongHelloTests.connect(losing: set, of: 4, retries: retries, asksAgain: asksAgain)
        }
    }
}
