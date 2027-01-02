import Foundation
import HTTPBytes
import SwurlCore
import Testing

/// TLS sessions between a client's connections, against the Caddy that `mise run test` starts.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SWURL_HTTP3_PORT"] != nil && FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/caddy"), "Caddy isn't running (mise run test starts it)"))
struct SessionTests {
    private static let port = port("SWURL_HTTP3_PORT")

    private static func port(_ name: String) -> UInt16? { ProcessInfo.processInfo.environment[name].flatMap(UInt16.init) }

    /// Whether another connection, made after the last one is closed, goes on with a session.
    private func resumes(_ client: inout Client, at port: UInt16, _ configure: (inout TransferOptions) -> Void) throws -> Bool {
        client.closeIdleConnections()
        let response = try Firewalk.fetch("/get", at: port, using: &client) { options in
            options.tls.verifies = false
            configure(&options)
        }
        #expect(response.status == 200 && response.info.connectionCount == 1)
        return response.info.resumedSessionCount == 1
    }

    @Test(arguments: [false, true]) func overTCP(offersHTTP2: Bool) throws {
        var client = Client()
        for index in 0..<5 {
            #expect(try resumes(&client, at: Self.port!) { $0.tls.offersHTTP2 = offersHTTP2 } == (index > 0))
        }
        // Another client has none.
        var other = Client()
        #expect(try !resumes(&other, at: Self.port!) { $0.tls.offersHTTP2 = offersHTTP2 })
    }

    /// Firewalk gives tickets and takes none: each time it's a whole handshake.
    @Test(.enabled(if: Firewalk.isRunning && Firewalk.hasTLS, "Firewalk isn't running with TLS (mise run test starts it)")) func declined() throws {
        var client = Client()
        for _ in 0..<3 {
            #expect(try !resumes(&client, at: Self.port("SWURL_FIREWALK_TLS_PORT")!) { _ in })
        }
    }

    @Test func overQUIC() throws {
        var client = Client()
        for index in 0..<5 {
            #expect(try resumes(&client, at: Self.port!) { $0.http3 = .only } == (index > 0))
        }
        // TCP's sessions are others.
        #expect(try !resumes(&client, at: Self.port!) { _ in })
        #expect(try resumes(&client, at: Self.port!) { _ in })
    }

    /// Caddy doesn't take early data and Firewalk no sessions: asked to send some, what only asks still gets its answer, and what does more is never sent so.
    @Test(arguments: [false, true]) func earlyDataNotTaken(offersHTTP2: Bool) throws {
        for port in [Self.port, Self.port("SWURL_FIREWALK_TLS_PORT")].compactMap(\.self) {
            var client = Client()
            for index in 0..<4 {
                let resumed = try resumes(&client, at: port) {
                    $0.tls.offersHTTP2 = offersHTTP2
                    $0.sendsEarlyData = true
                }
                #expect(resumed == (index > 0 && port == Self.port))
            }
        }
    }

    /// A connection made with other rules has other sessions: above all one that checks the certificate never goes on with one made without checking.
    @Test func rulesDiffer() throws {
        let changes: [(inout TransferOptions) -> Void] = [
            { $0.tls.offersProtocols = false }, { $0.tls.minimumVersion = .tls1_3 }, { $0.tls.asksSystem = true }, { $0.tls.rootFiles = [Array("other".utf8)] },
            { $0.tls.rootDirectories = [Array("other".utf8)] },
        ]
        for change in changes {
            var client = Client()
            #expect(try !resumes(&client, at: Self.port!) { _ in })
            #expect(try !resumes(&client, at: Self.port!, change))
            #expect(try resumes(&client, at: Self.port!) { _ in })
            #expect(try resumes(&client, at: Self.port!, change))
        }
        // What the packets ask of the network is no such rule, though it has a connection of its own.
        var end = LocalEnd()
        let isEnd = end.setInterface(Array("host!127.0.0.1".utf8))
        #expect(isEnd)
        var other = Client()
        #expect(try !resumes(&other, at: Self.port!) { _ in })
        #expect(try resumes(&other, at: Self.port!) { $0.connection.trafficClass = 0x20 })
        #expect(try !resumes(&other, at: Self.port!) { $0.connection.localEnd = end })
        var client = Client()
        #expect(try !resumes(&client, at: Self.port!) { _ in })
        client.closeIdleConnections()
        #expect(throws: TransferError.self) { try Firewalk.fetch("/get", at: Self.port!, using: &client) }
        // Nor does one with a pin that nobody looked at before.
        #expect(throws: TransferError.self) { try resumes(&client, at: Self.port!) { $0.tls.pinnedKey = Array("sha256//x".utf8) } }
        // Asked not to, it neither takes nor leaves any.
        #expect(try !resumes(&client, at: Self.port!) { $0.tls.keepsSessions = false })
        #expect(try !resumes(&client, at: Self.port!) { $0.tls.keepsSessions = false })
        #expect(try resumes(&client, at: Self.port!) { _ in })
        // Lists are asked about a session's certificates (SessionJudgementTests), unless nobody is.
        #expect(try !resumes(&client, at: Self.port!) { $0.tls.revocationFile = Array("other".utf8) })
        #expect(try resumes(&client, at: Self.port!) { $0.tls.revocationFile = Array("other".utf8) })
    }
}
