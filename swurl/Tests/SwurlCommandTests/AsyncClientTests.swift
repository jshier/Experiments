import Bytes
import BytesQUICTestSupport
import BytesTesting
import Foundation
import HTTPBytes
import SwurlCore
import Synchronization
import Testing

/// ``AsyncClient``: responses in one piece, requests that end early, and the client's own end. Servers wait for each other by gates, never for time.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct AsyncClientTests {
    private static func url(_ port: UInt16, _ path: String = "/", scheme: String = "http") throws -> HTTPURL { try HTTPURL(parsing: Array("\(scheme)://127.0.0.1:\(port)\(path)".utf8).span.bytes) }
    private static func answer(_ body: String) -> [UInt8] { Array("HTTP/1.1 200 OK\r\nX: y\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8) }

    private static var prior: TransferOptions {
        var options = TransferOptions()
        options.assumesHTTP2 = true
        return options
    }

    private static var overQUIC: TransferOptions {
        var options = TransferOptions()
        options.tls.verifies = false
        options.http3 = .only
        return options
    }

    /// Waits on one of the test's threads.
    private static func wait(for gate: Int, _ gates: ScriptedServer.Gates) async { gates.wait(gate) }

    /// A client whose end opens gate 0.
    private static func client(_ gates: ScriptedServer.Gates, _ limits: AsyncClientLimits = AsyncClientLimits()) -> AsyncClient {
        AsyncClient(context: ConnectionContext(), limits: limits) { gates.open(0) }
    }

    /// The code of the error a request ended with.
    private static func code(_ body: () async throws(TransferError) -> Response) async -> TransferErrorCode? {
        do throws(TransferError) { _ = try await body() } catch { return error.code }
        return nil
    }

    // MARK: Responses

    /// 40 tasks at once, on as many connections to their host as there may be.
    @Test func overHTTP1() async throws {
        let server = try ScriptedServer(), count = 40, connections = 2, gates = ScriptedServer.Gates()
        server.start((0..<connections).map { _ in [.readRequest, .send(Self.answer("a")), .readRequest, .send(Self.answer("a"))] + (2..<count).flatMap { _ in [.readRequest, .send(Self.answer("a"))] } })
        var limits = AsyncClientLimits()
        limits.maximumConnectionsPerHost = connections
        var client: AsyncClient? = Self.client(gates, limits)
        let url = try Self.url(server.port)
        try await withThrowingTaskGroup(of: Response.self) { [client] group in
            for _ in 0..<count { group.addTask { try await client!.response(to: url) } }
            for try await response in group {
                #expect(response.status == .ok && response.version == .http1_1 && response.body == Array("a".utf8) && response.fields.count == 2)
            }
        }
        client = nil
        await Self.wait(for: 0, gates)
        let records = server.stop()
        #expect((1...connections).contains(records.count))
    }

    /// Requests that share one connection, and the first response comes last.
    @Test func overHTTP2() async throws {
        let server = try ScriptedServer(), client = AsyncClient(), url = try Self.url(server.port)
        server.start([[.readHead, .send(HTTP2Script.settings), .readStream(3), .send(HTTP2Script.head(3) + HTTP2Script.data(3, "b") + HTTP2Script.head(1) + HTTP2Script.data(1, "a"))]])
        async let first = client.response(to: url, Self.prior), second = client.response(to: url, Self.prior)
        let bodies = try await [first, second].map { String(decoding: $0.body, as: UTF8.self) }
        #expect(bodies.sorted() == ["a", "b"])
    }

    @Test func overHTTP3() async throws {
        let head: [UInt8] = [1, 3, 0, 0, 0xC0 | 25], client = AsyncClient()
        let server = try ScriptedQUICServer([[
            .send([0, 4, 0], on: 3, isFinal: false), .waitForStreamEnd(0), .waitForStreamEnd(4), .send(head + [0, 1, 0x62], on: 4, isFinal: true), .send(head + [0, 1, 0x61], on: 0, isFinal: true),
        ]])
        let url = try Self.url(server.port, scheme: "https")
        async let first = client.response(to: url, Self.overQUIC), second = client.response(to: url, Self.overQUIC)
        let bodies = try await [first, second].map { String(decoding: $0.body, as: UTF8.self) }
        #expect(bodies.sorted() == ["a", "b"])
    }

    @Test func failures() async throws {
        let server = try ScriptedServer(), client = AsyncClient()
        server.start([[.readRequest, .send(Self.answer("abc"))], [.readRequest, .close]])
        // (Nobody listens at port 1. One that was a server's until now may be another test's.)
        let url = try Self.url(server.port), nobody = try Self.url(1)
        await #expect(Self.code { () throws(TransferError) in try await client.response(to: url, atMost: 2) } == .fileSizeExceeded)
        await #expect(Self.code { () throws(TransferError) in try await client.response(to: url) } == .gotNothing)
        await #expect(Self.code { () throws(TransferError) in try await client.response(to: nobody) } == .couldNotConnect)
    }

    // MARK: Cancelling

    private enum Version: CaseIterable { case http1, http2, http3 }

    /// A request the server has and doesn't answer: its task hears of it, and so does the server.
    @Test(arguments: Version.allCases) private func cancelledUnderWay(_ version: Version) async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates), client = AsyncClient()
        defer { gates.openAll() }
        server.start(version == .http1
            // (There's no more to read once the connection is closed.)
            ? [[.readRequest, .open(1), .readHead, .open(2)], [.readRequest, .send(Self.answer("a"))]]
            : [[.readHead, .send(HTTP2Script.settings), .readStream(1), .open(1), .readReset(1), .open(2), .readStream(3), .send(HTTP2Script.head(3) + HTTP2Script.data(3, "a"))]])
        let quicServer = try ScriptedQUICServer([[
            .send([0, 4, 0], on: 3, isFinal: false), .waitForStreamEnd(0), .call {
                gates.open(1)
                gates.open(2)
            }, .waitForStreamEnd(4), .send([1, 3, 0, 0, 0xC0 | 25, 0, 1, 0x61], on: 4, isFinal: true),
        ]])
        let url = try version == .http3 ? Self.url(quicServer.port, scheme: "https") : Self.url(server.port)
        let options = version == .http1 ? TransferOptions() : version == .http2 ? Self.prior : Self.overQUIC
        let task = Task(executorPreference: OwnThreads.executor) { await Self.code { () throws(TransferError) in try await client.response(to: url, options) } }
        await Self.wait(for: 1, gates)
        task.cancel()
        #expect(await task.value == .cancelled)
        await Self.wait(for: 2, gates)
        #expect(try await client.response(to: url, options).body == [0x61])
        // (Whether what it asks is ever answered or not, the server is told that nobody wants it.)
        if version == .http3 { #expect(quicServer.stop().first?.streams[0]?.stopCode != nil) }
    }

    /// While they wait for their turn, which another keeps from them: by the client's limit, and by their host's. The server never hears of them.
    @Test(arguments: [false, true]) func cancelledBeforeItsTurn(isHostFull: Bool) async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        server.start([[.readRequest, .open(1), .wait(2), .send(Self.answer("a")), .readRequest, .send(Self.answer("b")), .readRequest]])
        var limits = AsyncClientLimits()
        if isHostFull { limits.maximumConnectionsPerHost = 1 } else { limits.maximumCount = 1 }
        var client: AsyncClient? = Self.client(gates, limits)
        let url = try Self.url(server.port)
        func start() -> Task<TransferErrorCode?, Never> {
            Task.immediate(executorPreference: OwnThreads.executor) { [client] in await Self.code { () throws(TransferError) in try await client!.response(to: url) } }
        }
        let first = start()
        await Self.wait(for: 1, gates)
        // (The last first: what's done with it says that the client's thread has all of them.)
        for task in (0..<3).map({ _ in start() }).reversed() {
            task.cancel()
            #expect(await task.value == .cancelled)
        }
        gates.open(2)
        #expect(await first.value == nil)
        #expect(try await client!.response(to: url).body == [0x62])
        client = nil
        await Self.wait(for: 0, gates)
        #expect(server.stop().map { String(decoding: $0, as: UTF8.self).components(separatedBy: "GET ").count - 1 } == [2])
    }

    /// Their time is over before their turn comes: it counts from when they were asked for, wherever they wait, and those without a limit wait on.
    @Test(arguments: [false, true]) func lateBeforeItsTurn(isHostFull: Bool) async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        server.start([[.readRequest, .open(1), .wait(2), .send(Self.answer("a")), .readRequest, .send(Self.answer("b"))]])
        defer { gates.openAll() }
        var limits = AsyncClientLimits(), late = TransferOptions()
        if isHostFull { limits.maximumConnectionsPerHost = 1 } else { limits.maximumCount = 1 }
        late.connection.transferTimeout = .nanoseconds(1)
        var client: AsyncClient? = Self.client(gates, limits)
        let url = try Self.url(server.port)
        func start(_ options: TransferOptions) -> Task<Response, any Error> {
            Task.immediate(executorPreference: OwnThreads.executor) { [client] in try await client!.response(to: url, options) }
        }
        let first = start(TransferOptions())
        await Self.wait(for: 1, gates)
        // (One is the client's next, the others are in its list; and then one that waits for as long as it takes.)
        for task in (0..<3).map({ _ in start(late) }) { await #expect { try await task.value } throws: { ($0 as? TransferError)?.code == .timedOut } }
        let last = start(TransferOptions())
        gates.open(2)
        #expect(try await first.value.body == [0x61])
        let answer = try await last.value
        #expect(answer.body == [0x62] && answer.metrics.total! >= answer.metrics.queued + answer.metrics.redirecting && answer.metrics.redirecting < .milliseconds(500))
        client = nil
        await Self.wait(for: 0, gates)
        #expect(server.stop().map { String(decoding: $0, as: UTF8.self).components(separatedBy: "GET ").count - 1 } == [2])
    }

    /// A handshake that nobody answers ends with the only one who waits for it, and its host's one place is another's at once.
    @Test func cancelledWhileConnecting() async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        // (The first bytes of a ClientHello.)
        server.start([[.read(5), .open(1), .waitForClose], [.readRequest, .send(Self.answer("a"))]])
        var limits = AsyncClientLimits()
        limits.maximumConnectionsPerHost = 1
        let client = AsyncClient(limits: limits), secure = try Self.url(server.port, scheme: "https"), plain = try Self.url(server.port)
        let task = Task(executorPreference: OwnThreads.executor) { await Self.code { () throws(TransferError) in try await client.response(to: secure) } }
        await Self.wait(for: 1, gates)
        async let other = client.response(to: plain)
        task.cancel()
        #expect(await task.value == .cancelled)
        #expect(try await other.body == [0x61])
    }

    /// It goes on as long as another waits for it too, and ends with that one.
    @Test func connectingForAnother() async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        server.start([[.read(5), .open(1), .wait(2), .reset], [.read(5), .open(3), .readHead, .open(4)], [.read(5), .open(5), .readHead, .open(6)]])
        let client = AsyncClient(), url = try Self.url(server.port, scheme: "https")
        // (Where HTTP/2 isn't offered there's nothing to share.)
        var offering = TransferOptions()
        offering.tls.offersHTTP2 = true
        let options = offering
        // (At once, up to its wait: they're asked for in this order.)
        let tasks = (0..<3).map { _ in
            Task.immediate(executorPreference: OwnThreads.executor) { await Self.code { () throws(TransferError) in try await client.response(to: url, options) } }
        }
        await Self.wait(for: 1, gates)
        tasks[0].cancel()
        #expect(await tasks[0].value == .cancelled)
        // (The others hear that it failed, and try it themselves.)
        gates.open(2)
        for gate in [3, 5] { await Self.wait(for: gate, gates) }
        for task in tasks[1...] { task.cancel() }
        for task in tasks[1...] { #expect(await task.value == .cancelled) }
        for gate in [4, 6] { await Self.wait(for: gate, gates) }
    }

    // MARK: The end

    /// Nobody has the client any more: its connections are closed, and its thread goes.
    @Test func clientGoes() async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.answer("a"))]])
        let url = try Self.url(server.port)
        #expect(try await Self.client(gates).response(to: url).body == [0x61])
        await Self.wait(for: 0, gates)
        #expect(server.stop().count == 1)
    }

    /// Nor one that never did anything.
    @Test func unusedClientGoes() async {
        let gates = ScriptedServer.Gates()
        _ = Self.client(gates)
        await Self.wait(for: 0, gates)
    }
}
