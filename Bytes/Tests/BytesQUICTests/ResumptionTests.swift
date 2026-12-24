import Bytes
import BytesCrypto
import BytesQUIC
import BytesQUICTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

// What one connection leaves for the next: tickets and address tokens, and servers that get them wrong.

private func tls() -> TLSClientConfiguration {
    var configuration = QUICTestLink.tlsConfiguration()
    configuration.requestsTickets = true
    return configuration
}

/// NEW_TOKEN with these bytes.
private func newToken(_ token: [UInt8]) -> [UInt8] { [0x07] + varint(UInt64(token.count)) + token }

struct ResumptionTests {
    /// A ticket from one connection, and the next resumed with it: one message in the server's flight that's a certificate less, and nothing asked.
    @Test(arguments: TLSCipherSuite.allCases, [nil, Array("a retry".utf8)] as [[UInt8]?]) func resumes(suite: TLSCipherSuite, retryToken: [UInt8]?) throws {
        var options = QUICTestServer.Options()
        options.tls.suite = suite
        let first = QUICTestLink(options, tls: tls())
        #expect(first.connect())
        #expect(first.client.isResumed == false)
        var ticket = TestServer.Ticket()
        ticket.earlyData = .max
        let session = first.server.give(ticket)
        first.server.inject(newToken(Array("old".utf8)) + newToken(Array("a token".utf8)))
        #expect(first.run { $0.client.hasTickets && $0.client.hasAddressToken && $0.server.hasDelivered })
        let tickets = first.client.takeTickets(at: first.now), token = first.client.takeAddressToken()
        #expect(tickets.count == 1 && tickets[0].quicTransportParameters != nil && tickets[0].maximumEarlyDataByteCount == .max)
        #expect(token == Array("a token".utf8))
        #expect(first.client.hasAddressToken == false)

        options.tls.sessions = [session]
        options.retryToken = retryToken
        var next = tls(), settings = QUICConfiguration()
        next.resume(tickets[0], now: first.now)
        settings.addressToken = token
        let second = QUICTestLink(options, settings, tls: next)
        second.acceptsCertificate = false // Never asked.
        #expect(second.connect())
        #expect(second.client.isResumed == true)
        #expect(second.client.certificateChain == first.client.certificateChain)
        #expect(second.server.violations.isEmpty)
        // The token in every Initial packet, until a Retry's takes its place.
        let tokens = second.server.initialTokens
        #expect(tokens.first == token)
        let last = try #require(tokens.last), isRetried = last.starts(with: Array("a retry".utf8))
        #expect(isRetried == (retryToken != nil))
        #expect(isRetried || last == token)
        #expect(tokens.allSatisfy { $0 == token || $0 == last })
    }

    /// A server that no longer knows the ticket, or whose token means nothing to it, goes on as if there were none.
    @Test func serverForgot() {
        let first = QUICTestLink(tls: tls())
        #expect(first.connect())
        _ = first.server.give(TestServer.Ticket())
        #expect(first.run { $0.client.hasTickets })
        let tickets = first.client.takeTickets(at: first.now)
        var next = tls()
        next.resume(tickets[0], now: first.now)
        let second = QUICTestLink(tls: next)
        #expect(second.connect())
        #expect(second.client.isResumed == false)
    }

    @Test func tooLong() {
        let link = QUICTestLink(tls: tls())
        #expect(link.connect())
        for _ in 0..<100 {
            _ = link.server.give(TestServer.Ticket())
        }
        link.server.inject(newToken([UInt8](repeating: 1, count: 1001)))
        #expect(link.run { $0.server.hasDelivered })
        #expect(link.client.takeTickets(at: 0).count == 4)
        #expect(link.client.hasAddressToken == false)
        #expect(link.client.error == nil)
        // One given to a connection by hand is ignored too.
        var settings = QUICConfiguration()
        settings.addressToken = [UInt8](repeating: 1, count: 1001)
        let second = QUICTestLink(QUICTestServer.Options(), settings)
        #expect(second.connect())
        #expect(second.server.initialTokens.allSatisfy { $0.isEmpty })
    }

    /// RFC 9001, 4.6.1: early data over QUIC has no limit of TLS's.
    @Test func earlyDataLimit() {
        let link = QUICTestLink(tls: tls())
        #expect(link.connect())
        var ticket = TestServer.Ticket()
        ticket.earlyData = 16384
        _ = link.server.give(ticket)
        #expect(link.run { $0.client.error != nil })
        #expect(link.client.error == .protocolError(.protocolViolation))
    }

    @Test func emptyToken() {
        let link = QUICTestLink(tls: tls())
        #expect(link.connect())
        link.server.inject(newToken([]))
        #expect(link.run { $0.client.error != nil })
        #expect(link.client.error == .protocolError(.frameEncodingError))
    }
}
