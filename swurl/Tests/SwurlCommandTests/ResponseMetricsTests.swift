import Bytes
import BytesQUICTestSupport
import BytesTesting
import Foundation
import HTTPBytes
import SwurlCore
import Testing

/// What an ``AsyncClient`` says of a response besides the response: where it came from, how it went, and how far it is. Servers wait for each other by gates, never for time.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct ResponseMetricsTests {
    private static func url(_ port: UInt16, _ path: String = "/", user: String = "") throws -> HTTPURL { try HTTPURL(parsing: Array("http://\(user)127.0.0.1:\(port)\(path)".utf8).span.bytes) }
    private static func answer(_ body: String, _ fields: String = "") -> [UInt8] { Array("HTTP/1.1 200 OK\r\n\(fields)Content-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8) }
    private static func redirect(to target: String) -> [UInt8] { Array("HTTP/1.1 302 Found\r\nLocation: \(target)\r\nContent-Length: 5\r\n\r\nmoved".utf8) }
    private static func wait(for gate: Int, _ gates: ScriptedServer.Gates) async { gates.wait(gate) }

    private static var following: TransferOptions {
        var options = TransferOptions()
        options.redirects.follows = true
        return options
    }

    // MARK: Metrics and the URL

    /// A connection's parts for the first request, none for the second.
    @Test(arguments: [false, true]) func newAndReused(isStreamed: Bool) async throws {
        let server = try ScriptedServer(), client = AsyncClient(), url = try Self.url(server.port, "/a?b#c", user: "me:secret@")
        server.start([[.readRequest, .send(Self.answer("one")), .readRequest, .send(Self.answer("three"))]])
        var options = TransferOptions()
        options.wantsAddresses = true
        var all: [TransferMetrics] = []
        for text in ["one", "three"] {
            if isStreamed {
                let response = try await client.open(url, options)
                #expect(response.url.description == "http://127.0.0.1:\(server.port)/a?b#c")
                #expect(response.metrics.total == nil && response.metrics.firstByte > .zero)
                var body: [UInt8] = []
                for try await piece in response.body { body += piece }
                #expect(body == Array(text.utf8))
                try all.append(#require(response.body.metrics))
            } else {
                let response = try await client.response(to: url, options)
                #expect(response.url.description == "http://127.0.0.1:\(server.port)/a?b#c" && response.body == Array(text.utf8))
                all.append(response.metrics)
            }
        }
        #expect(all.map(\.isConnectionReused) == [false, true] && all.map(\.receivedByteCount) == [3, 5])
        #expect(all.allSatisfy { $0.total! >= $0.firstByte && $0.redirecting < $0.total! && $0.redirectCount == 0 && !$0.isSessionResumed && $0.sentByteCount == 0 })
        #expect(all.allSatisfy { $0.remoteAddress == "127.0.0.1" && $0.remotePort == Int(server.port) })
        // (Without TLS there's no handshake.)
        #expect(all[0].nameLookup != nil && all[0].connecting! > .zero && all[0].securing == nil)
        #expect(all[1].nameLookup == nil && all[1].connecting == nil && all[1].securing == nil)
    }

    /// The last hop's URL and counts. The first one's fragment stays behind, as it does in curl.
    @Test(arguments: [("/b", "/b"), ("/b#new", "/b#new")], [false, true]) func redirected(_ target: (location: String, path: String), isStreamed: Bool) async throws {
        let server = try ScriptedServer(), client = AsyncClient(), url = try Self.url(server.port, "/a#left")
        server.start([[.readRequest, .send(Self.redirect(to: target.location)), .readRequest, .send(Self.answer("there"))]])
        let last: HTTPURL, metrics: TransferMetrics
        if isStreamed {
            let response = try await client.open(url, Self.following)
            // (An earlier hop has ended: this one hasn't.)
            #expect(response.metrics.total == nil && response.metrics.redirectCount == 1)
            for try await _ in response.body {}
            (last, metrics) = try (response.url, #require(response.body.metrics))
        } else {
            let response = try await client.response(to: url, Self.following)
            (last, metrics) = (response.url, response.metrics)
        }
        #expect(last.description == "http://127.0.0.1:\(server.port)\(target.path)")
        #expect(metrics.redirectCount == 1 && metrics.receivedByteCount == 5 && metrics.redirecting > .zero && metrics.isConnectionReused && metrics.connecting == nil)
        #expect(metrics.total! >= metrics.redirecting + metrics.firstByte)
    }

    /// The blocking client says the same.
    @Test func blocking() throws {
        let server = try ScriptedServer(), url = try Self.url(server.port, "/a")
        server.start([[.readRequest, .send(Self.redirect(to: "/b")), .readRequest, .send(Self.answer("there"))]])
        let response = try Client().response(to: url, Self.following, atMost: 100)
        #expect(response.url.description == "http://127.0.0.1:\(server.port)/b" && response.metrics.redirectCount == 1 && response.metrics.isConnectionReused && response.metrics.total != nil)
    }

    @Test func overHTTP3() async throws {
        let server = try ScriptedQUICServer([[.send([0, 4, 0], on: 3, isFinal: false), .waitForStreamEnd(0), .send([1, 3, 0, 0, 0xC0 | 25, 0, 1, 0x61], on: 0, isFinal: true)]])
        var options = TransferOptions()
        options.tls.verifies = false
        options.http3 = .only
        let response = try await AsyncClient().response(to: HTTPURL(parsing: Array("https://127.0.0.1:\(server.port)/".utf8).span.bytes), options), metrics = response.metrics
        #expect(response.version == .http3 && metrics.connecting! > .zero && metrics.securing == .zero && metrics.receivedByteCount == 1 && !metrics.isConnectionReused)
    }

    /// A body that's cancelled halfway has metrics up to there; before it's over it has none.
    @Test func cancelledBody() async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates), client = AsyncClient()
        defer { gates.openAll() }
        server.start([[.readRequest, .send(Array("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nabc".utf8)), .waitForClose]])
        let body = try await client.open(Self.url(server.port)).body
        #expect(body.metrics == nil)
        let task = Task(executorPreference: OwnThreads.executor) {
            var iterator = body.makeAsyncIterator()
            _ = try await iterator.next()
            gates.open(1)
            while try await iterator.next() != nil {}
        }
        await Self.wait(for: 1, gates)
        task.cancel()
        await #expect(throws: TransferError.self) { try await task.value }
        let metrics = try #require(body.metrics)
        #expect(metrics.receivedByteCount == 3 && metrics.total! >= metrics.firstByte)
    }

    /// A connection that was prepared, by itself and after a redirect from another server: it was there for another, and its other end is its own.
    @Test(arguments: [false, true]) func prepared(isRedirected: Bool) async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates), first = try ScriptedServer(), client = AsyncClient()
        defer { gates.openAll() }
        server.start([[.open(1), .readRequest, .send(Self.answer("there"))]])
        first.start([[.readRequest, .send(Self.redirect(to: "http://127.0.0.1:\(server.port)/"))]])
        var options = Self.following
        options.wantsAddresses = true
        try client.prepareConnection(to: Self.url(server.port), options)
        await Self.wait(for: 1, gates)
        let metrics = try await client.response(to: Self.url(isRedirected ? first.port : server.port), options).metrics
        #expect(metrics.isConnectionReused && metrics.nameLookup == nil && metrics.connecting == nil && metrics.remotePort == Int(server.port))
        #expect(metrics.redirectCount == (isRedirected ? 1 : 0))
    }

    /// What a refused try's answer had doesn't count for the next: not as received, and not towards the most that's taken.
    @Test func madeAgain() async throws {
        let server = try ScriptedServer(), progress = TransferProgress()
        server.start([[.readHead, .send(Array("HTTP/1.1 417 Expectation Failed\r\nContent-Length: 4\r\n\r\nnope".utf8)), .readRequest, .send(Self.answer("yes"))]])
        var options = TransferOptions()
        options.request.kind = .post
        options.request.body = .bytes([UInt8](repeating: 65, count: 2 << 20))
        options.request.headers = [CustomHeader("Expect", "100-continue")!]
        let response = try await AsyncClient().response(to: Self.url(server.port), options, atMost: 5, progress: progress)
        #expect(response.body == Array("yes".utf8) && response.metrics.receivedByteCount == 3 && progress.receivedByteCount == 3 && progress.fractionReceived == 1)
    }

    // MARK: Progress

    /// Between a redirect and its target's head nothing is known of the answer, whatever the redirect said of its own.
    @Test func progressOfARedirect() async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates), progress = TransferProgress(), client = AsyncClient(), url = try Self.url(server.port)
        defer { gates.openAll() }
        server.start([[
            .readRequest, .send(Array("HTTP/1.1 302 Found\r\nLocation: /b\r\nContent-Length: 0\r\n\r\n".utf8)), .readRequest, .open(1), .wait(2), .send(Self.answer("there")),
        ]])
        async let answer = client.response(to: url, Self.following, progress: progress)
        await Self.wait(for: 1, gates)
        #expect(progress.expectedByteCount == nil && progress.fractionReceived == nil)
        gates.open(2)
        _ = try await answer
        #expect(progress.fractionReceived == 1 && progress.expectedByteCount == 5)
    }

    /// Both ways, as sizes are known, and compressed bytes as they came.
    @Test func progress() async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates), client = AsyncClient(), url = try Self.url(server.port), progress = TransferProgress()
        defer { gates.openAll() }
        #expect(progress.expectedByteCount == nil && progress.fractionReceived == nil && progress.receivedByteCount == 0)
        server.start([[.readRequest, .send(Array("HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nab".utf8)), .wait(1), .send(Array("cdefgh".utf8))]])
        var options = TransferOptions()
        options.request.kind = .post
        options.request.body = .bytes(Array("12345".utf8))
        let response = try await client.open(url, options, progress: progress)
        // (With the head that's there: what came with it has been counted.)
        #expect(progress.sentByteCount == 5 && progress.expectedByteCountToSend == 5 && progress.fractionSent == 1)
        #expect(progress.expectedByteCount == 8 && progress.receivedByteCount < 8)
        gates.open(1)
        for try await _ in response.body {}
        #expect(progress.receivedByteCount == 8 && progress.fractionReceived == 1)
    }

    /// One in one piece ends with all of its counts, one without a size too, and one that's empty is whole.
    @Test(arguments: [("Content-Length: 3\r\n\r\nabc", 3, 3), ("Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n", 3, nil), ("Content-Length: 0\r\n\r\n", 0, 0)])
    func progressOfWhole(_ rest: String, _ count: Int, _ expected: Int?) async throws {
        let server = try ScriptedServer(), progress = TransferProgress()
        server.start([[.readRequest, .send(Array("HTTP/1.1 200 OK\r\n\(rest)".utf8))]])
        let response = try await AsyncClient().response(to: Self.url(server.port), progress: progress)
        #expect(response.body.count == count && progress.receivedByteCount == count && progress.expectedByteCount == expected)
        #expect(progress.fractionReceived == expected.map { _ in 1 })
    }
}
