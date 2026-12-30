import Bytes
import BytesQUICTestSupport
import BytesTesting
import Darwin
import HTTPBytes
import SwurlCore
import Testing

private func text(_ text: String) -> [UInt8] { Array(text.utf8) }
private func answer(_ body: String) -> [UInt8] { text("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)") }
/// HTTP/3: a head (200, from the static table) and DATA.
private func answer3(_ body: String) -> [UInt8] { [1, 3, 0, 0, 0xC0 | 25, 0, UInt8(body.utf8.count)] + text(body) }

/// Connections that nobody needs yet (``AsyncClient/prepareConnection(to:_:)``).
@Suite(.ownThreads(timeLimit: .minutes(1))) struct PreparedConnectionTests {
    enum Version: CaseIterable { case http1, http2, http3 }

    typealias Step = ScriptedServer.Step
    typealias QUICStep = ScriptedQUICServer.Step
    typealias Gates = ScriptedServer.Gates

    /// Each connection opens gate 1 once it's there, and answers two requests, the second behind gate 2.
    private struct Servers {
        let gates = Gates(), ended = Gates(), server: ScriptedServer, quicServer: ScriptedQUICServer, url: HTTPURL, options: TransferOptions
        private let version: Version

        init(_ version: Version) throws {
            let gates = gates
            self.version = version
            server = try ScriptedServer(gates: gates)
            let first: [Step] = version == .http1 ? [.open(1), .readRequest, .send(answer("a")), .readRequest, .wait(2), .send(answer("b"))]
                : [.open(1), .readHead, .send(HTTP2Script.settings), .readStream(1), .send(HTTP2Script.head(1) + HTTP2Script.data(1, "a")), .readStream(3), .open(3), .wait(2),
                   .send(HTTP2Script.head(3) + HTTP2Script.data(3, "b"))]
            server.start([[Step]](repeating: first, count: 3))
            quicServer = try ScriptedQUICServer([[QUICStep]](repeating: [
                .call { gates.open(1) }, .send([0, 4, 0], on: 3, isFinal: false), .waitForStreamEnd(0), .send(answer3("a"), on: 0, isFinal: true), .waitForStreamEnd(4), .call {
                    gates.open(3)
                    gates.wait(2)
                }, .send(answer3("b"), on: 4, isFinal: true),
            ], count: 3))
            var options = TransferOptions()
            switch version {
            case .http1: break
            case .http2: options.assumesHTTP2 = true
            case .http3: (options.http3, options.tls.verifies) = (.only, false)
            }
            self.options = options
            url = try HTTPURL(parsing: text(version == .http3 ? "https://127.0.0.1:\(quicServer.port)/" : "http://127.0.0.1:\(server.port)/").span.bytes)
        }

        func client(_ limits: AsyncClientLimits = AsyncClientLimits()) -> AsyncClient { AsyncClient(context: ConnectionContext(), limits: limits) { [ended] in ended.open(0) } }

        /// How many connections there were, once the client is gone.
        func connectionCount() async -> Int {
            await PreparedConnectionTests.wait(for: 0, ended)
            gates.openAll()
            return version == .http3 ? quicServer.stop().count : server.stop().count
        }
    }

    /// One of the test's threads waits.
    private static func wait(for gate: Int, _ gates: Gates) async { gates.wait(gate) }

    /// Whether the request comes once the connection is there, or before: it's the one that was prepared, however often.
    @Test(arguments: Version.allCases, [false, true]) func isTheNextOnes(_ version: Version, waits: Bool) async throws {
        let servers = try Servers(version)
        var client: AsyncClient? = servers.client()
        for _ in 0..<3 { client!.prepareConnection(to: servers.url, servers.options) }
        if waits { await Self.wait(for: 1, servers.gates) }
        #expect(try await client!.response(to: servers.url, servers.options).body == text("a"))
        // (There's one that nobody uses.)
        client!.prepareConnection(to: servers.url, servers.options)
        servers.gates.open(2)
        #expect(try await client!.response(to: servers.url, servers.options).body == text("b"))
        client = nil
        #expect(await servers.connectionCount() == 1)
    }

    /// Where requests share one, there's nothing to prepare beside them.
    @Test(arguments: [Version.http2, .http3]) func besideARequest(_ version: Version) async throws {
        let servers = try Servers(version)
        var client: AsyncClient? = servers.client()
        #expect(try await client!.response(to: servers.url, servers.options).body == text("a"))
        let (url, options) = (servers.url, servers.options)
        let task = Task.immediate(executorPreference: OwnThreads.executor) { [client] in try await client!.response(to: url, options).body }
        await Self.wait(for: 3, servers.gates)
        client!.prepareConnection(to: servers.url, servers.options)
        servers.gates.open(2)
        #expect(try await task.value == text("b"))
        client = nil
        #expect(await servers.connectionCount() == 1)
    }

    /// Over HTTP/1.1 another is made beside one that's in use, unless its host has as many as it may.
    @Test(arguments: [1, 2]) func hostLimit(_ limit: Int) async throws {
        let gates = Gates(), ended = Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        // (The second is there before the first is answered, or never.)
        server.start([[.readRequest, .open(1)] + (limit == 2 ? [.wait(2)] : [.wait(3)]) + [.send(answer("a")), .readRequest, .send(answer("b"))], [.open(2), .readRequest, .send(answer("b"))]])
        var limits = AsyncClientLimits()
        limits.maximumConnectionsPerHost = limit
        var client: AsyncClient? = AsyncClient(context: ConnectionContext(), limits: limits) { ended.open(0) }
        let url = try HTTPURL(parsing: text("http://127.0.0.1:\(server.port)/").span.bytes)
        let task = Task.immediate(executorPreference: OwnThreads.executor) { [client] in try await client!.response(to: url).body }
        await Self.wait(for: 1, gates)
        client!.prepareConnection(to: url)
        gates.open(3)
        #expect(try await task.value == text("a"))
        #expect(try await client!.response(to: url).body == text("b"))
        client = nil
        await Self.wait(for: 0, ended)
        #expect(server.stop().count == limit)
    }

    /// Who waited for it and is cancelled leaves it to the others. And a client that's gone has no use for one: it's closed, whoever still makes it.
    @Test func cancelledWaiting() async throws {
        let gates = Gates(), ended = Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        // (It never answers TLS' first message.)
        server.start([[.read(5), .open(1)]])
        var client: AsyncClient? = AsyncClient(context: ConnectionContext(), limits: AsyncClientLimits()) { ended.open(0) }
        let url = try HTTPURL(parsing: text("https://127.0.0.1:\(server.port)/").span.bytes)
        client!.prepareConnection(to: url)
        await Self.wait(for: 1, gates)
        let task = Task.immediate(executorPreference: OwnThreads.executor) { [client] () -> TransferErrorCode? in
            do throws(TransferError) { _ = try await client!.response(to: url) } catch { return error.code }
            return nil
        }
        task.cancel()
        #expect(await task.value == .cancelled)
        client = nil
        await Self.wait(for: 0, ended)
        #expect(server.stop().count == 1)
    }

    /// Nobody's there: only the request says so, and others go on.
    @Test func nobodyIsThere() async throws {
        let closed = try ScriptedServer(), server = try ScriptedServer(), client = AsyncClient()
        closed.start([])
        _ = closed.stop()
        server.start([[.readRequest, .send(answer("a"))]])
        let nowhere = try HTTPURL(parsing: text("http://127.0.0.1:\(closed.port)/").span.bytes)
        client.prepareConnection(to: nowhere)
        await #expect(throws: TransferError.self) { _ = try await client.response(to: nowhere) }
        // (Nor can anything be asked of this.)
        var options = TransferOptions()
        options.refusesUserInfo = true
        try client.prepareConnection(to: HTTPURL(parsing: text("http://me@127.0.0.1:\(server.port)/").span.bytes), options)
        #expect(try await client.response(to: HTTPURL(parsing: text("http://127.0.0.1:\(server.port)/").span.bytes)).body == text("a"))
    }
}
