import Bytes
import BytesQUICTestSupport
import BytesSockets
import BytesTesting
import Darwin
import HTTPBytes
import SwurlCore
import Synchronization
import Testing

private func text(_ text: String) -> [UInt8] { Array(text.utf8) }
private func answer(_ body: String) -> [UInt8] { text("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)") }
/// HTTP/3: a head (200, from the static table) and DATA.
private func answer3(_ body: String) -> [UInt8] { [1, 3, 0, 0, 0xC0 | 25, 0, UInt8(body.utf8.count)] + text(body) }
private func answer2(_ stream: UInt32, _ body: String) -> [UInt8] { HTTP2Script.head(stream) + HTTP2Script.data(stream, body) }

/// Connections that die without a word, and what becomes of their requests. When one is doubted ``SilenceWatchTests`` says; here most are doubted because the test says so.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct SilentConnectionTests {
    enum Version: CaseIterable { case http1, http2, http3 }

    typealias Step = ScriptedServer.Step
    typealias QUICStep = ScriptedQUICServer.Step
    typealias Gates = ScriptedServer.Gates

    /// How the client's connections are, whatever the system says: the first that's looked at is dead until it's told otherwise.
    private final class Paths: Sendable {
        private struct State {
            var first: Int32?, isDead = true, lookCount = 0
        }

        private let state = Mutex(State())
        /// Does something at so many looks at the first, on the client's thread.
        private let count: Int, action: @Sendable () -> Void

        init(at count: Int = .max, _ action: @escaping @Sendable () -> Void = {}) { (self.count, self.action) = (count, action) }

        func revive() { state.withLock { $0.isDead = false } }

        func look(at descriptor: Int32) -> SilenceWatch.Path? {
            let (isFirst, isDead, lookCount) = state.withLock { state in
                if state.first == nil { state.first = descriptor }
                state.lookCount += state.first == descriptor ? 1 : 0
                return (state.first == descriptor, state.isDead, state.lookCount)
            }
            if isFirst, lookCount == count { action() }
            return isFirst && isDead ? .unanswered(count: 2, roundTrip: 0) : .acknowledged
        }
    }

    /// Looked at as often as can be.
    private static func limits(_ paths: Paths?) -> AsyncClientLimits {
        var limits = AsyncClientLimits()
        limits.silence.shortestInterval = 1_000_000
        if let paths { limits.silence.pathLookup = { paths.look(at: $0) } }
        return limits
    }

    /// One server of each kind, of which the version's is asked: each connection has its own script.
    private struct Servers {
        let gates = Gates(), server: ScriptedServer, quicServer: ScriptedQUICServer, url: HTTPURL, options: TransferOptions

        init(_ version: Version, _ http1: (Gates) -> [[Step]], _ http2: (Gates) -> [[Step]], _ http3: (Gates) -> [[QUICStep]]) throws {
            server = try ScriptedServer(gates: gates)
            server.start(version == .http1 ? http1(gates) : http2(gates).map { [.readHead, .send(HTTP2Script.settings)] + $0 })
            quicServer = try ScriptedQUICServer(http3(gates).map { [.send([0, 4, 0], on: 3, isFinal: false)] + $0 })
            var options = TransferOptions()
            switch version {
            case .http1: break
            case .http2: options.assumesHTTP2 = true
            case .http3: (options.http3, options.tls.verifies) = (.only, false)
            }
            self.options = options
            url = try HTTPURL(parsing: text(version == .http3 ? "https://127.0.0.1:\(quicServer.port)/" : "http://127.0.0.1:\(server.port)/").span.bytes)
        }

        /// The first connection takes a request and is silent; the others answer theirs.
        static func dying(_ version: Version) throws -> Servers {
            try Servers(version, { _ in [[.readRequest, .waitForClose]] + [[Step]](repeating: [.readRequest, .send(answer("b")), .readRequest, .send(answer("c"))], count: 3) },
                        { _ in [[.readStream(1), .waitForClose]] + [[Step]](repeating: [.readStream(1), .send(answer2(1, "b")), .readStream(3), .send(answer2(3, "c"))], count: 3) },
                        { _ in
                            [[.waitForStreamEnd(0)]] + [[QUICStep]](repeating: [
                                .waitForStreamEnd(0), .send(answer3("b"), on: 0, isFinal: true), .waitForStreamEnd(4), .send(answer3("c"), on: 4, isFinal: true),
                            ], count: 3)
                        })
        }

        /// How many connections and requests came in all, once the client is gone.
        func requestCount(_ version: Version) -> (connections: Int, requests: Int) {
            if version == .http3 {
                let connections = quicServer.stop()
                return (connections.count, connections.reduce(0) { $0 + $1.streams.keys.count { $0 & 3 == 0 } })
            }
            let connections = server.stop()
            // (A request's head over HTTP/2 isn't counted: those tests ask for connections.)
            return (connections.count, connections.count { !$0.isEmpty })
        }
    }

    private static func failure(_ body: () async throws(TransferError) -> Void) async -> TransferErrorCode? {
        do throws(TransferError) { try await body() } catch { return error.code }
        return nil
    }

    /// Everybody who hasn't an answer goes to another connection, which is the next one's too.
    @Test(arguments: Version.allCases, [false, true]) func requestsMove(_ version: Version, isStreamed: Bool) async throws {
        let servers = try Servers.dying(version), client = AsyncClient(context: ConnectionContext(), limits: Self.limits(Paths()))
        if isStreamed {
            var body: [UInt8] = []
            for try await piece in try await client.open(servers.url, servers.options).body { body += piece }
            #expect(body == text("b"))
        } else {
            #expect(try await client.response(to: servers.url, servers.options).body == text("b"))
        }
        #expect(try await client.response(to: servers.url, servers.options).body == text("c"))
    }

    /// The old one doesn't count for the limit, and is closed once nobody is on it. (Its script goes on when the client has gone.)
    @Test(arguments: [Version.http1, .http2]) func oneConnectionAtATime(_ version: Version) async throws {
        let rest: (Gates) -> [[Step]] = { _ in
            version == .http1 ? [[.readRequest, .readHead, .open(1)], [.readRequest, .wait(1), .send(answer("b"))]]
                : [[.readStream(1), .readStream(99), .open(1)], [.readStream(1), .wait(1), .send(answer2(1, "b"))]]
        }
        let servers = try Servers(version, rest, rest) { _ in [] }
        defer { servers.gates.openAll() }
        var limits = Self.limits(Paths())
        limits.maximumConnectionsPerHost = 1
        let client = AsyncClient(context: ConnectionContext(), limits: limits)
        #expect(try await client.response(to: servers.url, servers.options).body == text("b"))
    }

    /// What may not be made twice stays, and fails in the end; no other connection is made for it.
    @Test(arguments: Version.allCases) func postFails(_ version: Version) async throws {
        let servers = try Servers.dying(version)
        var limits = Self.limits(Paths()), options = servers.options
        limits.silence.longestDoubt = 20_000_000
        options.request.kind = .post
        options.request.body = .bytes(text("a"))
        let posting = options, gates = Gates()
        var client: AsyncClient? = AsyncClient(context: ConnectionContext(), limits: limits) { gates.open(0) }
        let failure = await Self.failure { [client] () throws(TransferError) in _ = try await client!.response(to: servers.url, posting) }
        #expect(failure == .timedOut)
        client = nil
        await Self.wait(for: 0, gates)
        #expect(servers.requestCount(version) == (1, 1))
    }

    /// One of the test's threads waits.
    private static func wait(for gate: Int, _ gates: Gates) async { gates.wait(gate) }

    /// It speaks after all: the request has its answer from there, and so has the next.
    @Test(arguments: Version.allCases) func speaksAgain(_ version: Version) async throws {
        let servers = try Servers(version, { _ in [[.readRequest, .wait(1), .send(answer("a")), .readRequest, .send(answer("b"))]] },
                                  { _ in [[.readStream(1), .wait(1), .send(answer2(1, "a")), .readStream(3), .send(answer2(3, "b"))]] },
                                  { gates in
                                      [[.waitForStreamEnd(0), .call { gates.wait(1) }, .send(answer3("a"), on: 0, isFinal: true), .waitForStreamEnd(4), .send(answer3("b"), on: 4, isFinal: true)]]
                                  })
        defer { servers.gates.openAll() }
        let gates = servers.gates, paths = Paths(at: 5) { gates.open(1) }
        var options = servers.options
        options.request.kind = .post
        let client = AsyncClient(context: ConnectionContext(), limits: Self.limits(paths))
        #expect(try await client.response(to: servers.url, options).body == text("a"))
        paths.revive()
        #expect(try await client.response(to: servers.url, options).body == text("b"))
    }

    /// No other connection can be made either: that's tried again and again, with nobody's request ending for it, until the old one speaks.
    @Test func nobodyElseIsThere() async throws {
        let listener = try #require(Descriptors.openSocket(AF_INET, SOCK_STREAM)), gates = Gates()
        try #require(SocketAddress.loopback(v6: false, port: 0).bind(listener) && listen(listener, 1) == 0)
        let url = try HTTPURL(parsing: text("http://127.0.0.1:\(SocketAddress.described(listener, peer: false).port)/").span.bytes)
        let paths = Paths(at: 30) { gates.open(1) }
        var limits = Self.limits(nil)
        (limits.silence.shortestPause, limits.silence.longestPause) = (1_000_000, 4_000_000)
        // (Nobody doubts the first before the listener is gone: another connection would still be taken, and the request go there.)
        limits.silence.pathLookup = { descriptor in
            gates.wait(2)
            return paths.look(at: descriptor)
        }
        let client = AsyncClient(context: ConnectionContext(), limits: limits)
        async let answered = client.response(to: url)
        let descriptor = await Self.accept(listener)
        close(listener)
        gates.open(2)
        defer { close(descriptor) }
        await Self.wait(for: 1, gates)
        #expect(SocketCalls.send(answer("a").span.bytes, to: descriptor) > 0)
        #expect(try await answered.body == text("a"))
    }

    /// One of the test's threads waits.
    private static func accept(_ listener: Int32) async -> Int32 { Darwin.accept(listener, nil, nil) }

    /// Whoever is cancelled while another connection is made isn't sent there.
    @Test(arguments: Version.allCases) func cancelledMeanwhile(_ version: Version) async throws {
        let servers = try Servers.dying(version), gates = servers.gates
        defer { gates.openAll() }
        let paths = Paths(at: 1) {
            gates.open(1)
            gates.wait(2)
        }
        let ended = Gates()
        var client: AsyncClient? = AsyncClient(context: ConnectionContext(), limits: Self.limits(paths)) { ended.open(0) }
        let (url, options) = (servers.url, servers.options)
        let task = Task.immediate(executorPreference: OwnThreads.executor) { [client] in
            await Self.failure { () throws(TransferError) in _ = try await client!.response(to: url, options) }
        }
        await Self.wait(for: 1, gates)
        task.cancel()
        gates.open(2)
        #expect(await task.value == .cancelled)
        client = nil
        await Self.wait(for: 0, ended)
        // (None, if the server on a busy machine hadn't come to it yet.)
        #expect(servers.requestCount(version).requests <= 1)
    }

    /// Its head hadn't all left yet: the rest isn't sent on the other connection, which gets the request from its start.
    @Test func partlySentHead() async throws {
        let servers = try Servers(.http1, { _ in [[.readRequest, .wait(1), .send(answer("a")), .goSilent, .open(2)], [.readRequest, .send(answer("b"))]] }, { _ in [] }, { _ in [] }), gates = servers.gates
        defer { gates.openAll() }
        let state = Mutex<(first: Int32?, isDead: Bool)>((nil, false))
        var limits = Self.limits(nil), options = servers.options
        limits.silence.pathLookup = { descriptor in
            state.withLock { state in
                if state.first == nil {
                    state.first = descriptor
                    // (Without acknowledgements it takes no more than that.)
                    var room: Int32 = 8192
                    // Unsafe: the call reads a number of the size it's told. Safe: it's a local.
                    _ = unsafe setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &room, 4)
                    gates.open(1)
                }
                return state.first == descriptor && state.isDead ? .unanswered(count: 2, roundTrip: 0) : .acknowledged
            }
        }
        let client = AsyncClient(context: ConnectionContext(), limits: limits)
        #expect(try await client.response(to: servers.url, options).body == text("a"))
        await Self.wait(for: 2, gates)
        state.withLock { $0.isDead = true }
        options.connection.transferTimeout = .seconds(20)
        options.request.headers = try [#require(CustomHeader("X-Large", String(repeating: "x", count: 120_000)))]
        #expect(try await client.response(to: servers.url, options).body == text("b"))
    }

    /// The connection made for one request is that one's, however few may be idle, though others that had waited for any come from the old one at the same moment.
    @Test(arguments: [64, 0]) func newOneIsItsOwners(_ idleCount: Int) async throws {
        let listener = try Self.listener(), port = UInt16(SocketAddress.described(listener, peer: false).port), gates = Gates()
        var limits = Self.limits(Paths(at: 100) { gates.open(1) })
        limits.maximumIdleCount = idleCount
        // (The one in its place is refused, and isn't tried again.)
        (limits.silence.shortestPause, limits.silence.longestPause) = (3_600_000_000_000, 3_600_000_000_000)
        limits.silence.longestDoubt = 3_600_000_000_000
        let client = AsyncClient(context: ConnectionContext(), limits: limits), url = try HTTPURL(parsing: text("http://127.0.0.1:\(port)/").span.bytes)
        var options = TransferOptions()
        options.connection.transferTimeout = .seconds(20)
        let given = options
        async let first = client.response(to: url, given)
        let old = await Self.accept(listener)
        close(listener)
        await Self.wait(for: 1, gates)
        let another = try Self.listener(on: port)
        async let second = client.response(to: url, given)
        for _ in 0..<2 {
            let descriptor = await Self.accept(another)
            await Self.respond(on: descriptor, "b")
            close(descriptor)
        }
        let bodies = try await [first.body, second.body]
        #expect(bodies == [text("b"), text("b")])
        for descriptor in [old, another] { close(descriptor) }
    }

    /// It speaks again while the other's handshake gets no answer: who came in between, and waited for that one, goes back.
    @Test func recoversBesideAHangingHandshake() async throws {
        let gates = Gates(), server = try ScriptedQUICServer([[.send([0, 4, 0], on: 3, isFinal: false), .waitForStreamEnd(0), .call { gates.wait(1) }, .send(answer3("a"), on: 0, isFinal: true),
                                                               .waitForStreamEnd(4), .send(answer3("b"), on: 4, isFinal: true)]])
        defer { gates.openAll() }
        let relay = try DatagramRelay(from: 0, to: server.port, clients: 1) { gates.open(2) }
        defer { relay.stop() }
        /// Looks at the old one since the second request was made.
        let looks = Mutex<Int?>(nil), first = Mutex<Int32?>(nil)
        var limits = Self.limits(nil)
        limits.silence.longestConnecting = .seconds(3600)
        limits.silence.longestDoubt = 3_600_000_000_000
        limits.silence.pathLookup = { descriptor in
            guard first.withLock({ $0 = $0 ?? descriptor; return $0 == descriptor }) else { return .acknowledged }
            looks.withLock { looks in
                if looks != nil { looks! += 1 }
                // (The loop has taken the request by then.)
                if looks == 3 { gates.open(1) }
            }
            return .unanswered(count: 2, roundTrip: 0)
        }
        let client = AsyncClient(context: ConnectionContext(), limits: limits), url = try HTTPURL(parsing: text("https://127.0.0.1:\(relay.port)/").span.bytes)
        var options = TransferOptions()
        (options.http3, options.tls.verifies, options.connection.transferTimeout) = (.only, false, .seconds(20))
        let given = options
        async let one = client.response(to: url, given)
        // The other's handshake has begun, and gets nowhere.
        await Self.wait(for: 2, gates)
        let two = Task.immediate(executorPreference: OwnThreads.executor) { try await client.response(to: url, given).body }
        looks.withLock { $0 = 0 }
        #expect(try await one.body == text("a"))
        #expect(try await two.value == text("b"))
    }

    /// The server resets it after all: it may have had the request, so one that does something isn't made again, as it is on a kept connection that nobody had doubted.
    @Test(arguments: [false, true]) func resetAfterDoubt(isDoubted: Bool) async throws {
        let servers = try Servers(.http1, { _ in [[.readRequest, .send(answer("a")), .readRequest, .open(2), .wait(1), .reset], [.readRequest, .send(answer("b"))]] }, { _ in [] }, { _ in [] })
        let gates = servers.gates, ended = Gates(), looks = Mutex<Int?>(nil)
        defer { gates.openAll() }
        var limits = Self.limits(nil), options = servers.options
        limits.silence.longestDoubt = 3_600_000_000_000
        limits.silence.pathLookup = { _ in
            looks.withLock { looks in
                guard looks != nil else { return .acknowledged }
                looks! += 1
                if looks == 3 { gates.open(1) }
                return .unanswered(count: 2, roundTrip: 0)
            }
        }
        var client: AsyncClient? = AsyncClient(context: ConnectionContext(), limits: limits) { ended.open(0) }
        #expect(try await client!.response(to: servers.url, options).body == text("a"))
        if isDoubted { looks.withLock { $0 = 0 } }
        options.request.kind = .post
        options.request.body = .bytes(text("a"))
        let posting = options, posted = Task.immediate(executorPreference: OwnThreads.executor) { [client] in try await client!.response(to: servers.url, posting).body }
        await Self.wait(for: 2, gates)
        if !isDoubted { gates.open(1) }
        let result = await posted.result
        #expect((try? result.get()) == (isDoubted ? nil : text("b")))
        client = nil
        await Self.wait(for: 0, ended)
        #expect(servers.requestCount(.http1) == (isDoubted ? (1, 1) : (2, 2)))
    }

    private static func listener(on port: UInt16 = 0) throws -> Int32 {
        let listener = try #require(Descriptors.openSocket(AF_INET, SOCK_STREAM))
        var isReused: Int32 = 1
        // Unsafe: the call reads a number of the size it's told. Safe: it's a local.
        #expect(unsafe setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &isReused, 4) == 0)
        try #require(SocketAddress.loopback(v6: false, port: port).bind(listener) && listen(listener, 8) == 0)
        return listener
    }

    /// Reads a head, however long, and answers.
    private static func respond(on descriptor: Int32, _ body: String) async {
        var bytes = [UInt8](repeating: 0, count: 65536), tail: [UInt8] = []
        while tail != text("\r\n\r\n") {
            let count = recv(descriptor, &bytes, bytes.count, 0)
            if count <= 0 { return }
            tail = Array((tail + bytes[..<count]).suffix(4))
        }
        _ = SocketCalls.send(answer(body).span.bytes, to: descriptor)
    }

    // MARK: By what the system says

    /// A server that reads nothing for long, or thinks, acknowledges all the same: it's looked at again and again, and nobody goes anywhere.
    @Test(arguments: [Version.http1, .http2]) func slowReader(_ version: Version) async throws {
        let count = 8 << 20, looks = Mutex(0), gates = Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        // (HTTP/2's window is 65,535 bytes: the client waits for more room.)
        server.start([version == .http1 ? [.readHead, .wait(1), .readBody, .send(answer("a"))]
                : [.readHead, .send(HTTP2Script.settings), .wait(1), .send(HTTP2Script.frame(8, 0, 0, [0x40, 0, 0, 0]) + HTTP2Script.frame(8, 0, 1, [0x40, 0, 0, 0])), .readStream(1), .send(answer2(1, "a"))]])
        var limits = Self.limits(nil), options = TransferOptions()
        // (Whoever is doubted at all is given up.)
        limits.silence.longestDoubt = 5_000_000
        limits.silence.pathLookup = { _ in
            if looks.withLock({ $0 += 1; return $0 == 50 }) { gates.open(1) }
            return nil
        }
        options.assumesHTTP2 = version == .http2
        options.request.kind = .put
        options.request.body = .bytes([UInt8](repeating: 0x61, count: count))
        let client = AsyncClient(context: ConnectionContext(), limits: limits)
        #expect(try await client.response(to: HTTPURL(parsing: text("http://127.0.0.1:\(server.port)/").span.bytes), options).body == text("a"))
    }

    /// A server that has all of the request at once, and thinks for longer than it takes to doubt a connection: its system acknowledges, over HTTP/2 the pings too, and nobody goes anywhere.
    /// (Not over HTTP/3: there the server itself acknowledges, and one that's late by itself, on a busy machine, is rightly doubted at these times.)
    @Test(arguments: [Version.http1, .http2]) func longThought(_ version: Version) async throws {
        let servers = try Servers(version, { _ in [[Step]](repeating: [.readRequest, .wait(1), .send(answer("a"))], count: 2) },
                                  { _ in [[Step]](repeating: [.readStream(1), .wait(1), .send(answer2(1, "a"))], count: 2) }, { _ in [] })
        defer { servers.gates.openAll() }
        // (Once everything is acknowledged it's looked at only after something else was sent: a ping, of which there are three.)
        let looks = Mutex(0), last = version == .http1 ? 1 : 3, gates = servers.gates, ended = Gates()
        var limits = Self.limits(nil)
        limits.silence.pingDelay = 1_000_000
        limits.silence.longestDoubt = 5_000_000
        limits.silence.pathLookup = { _ in
            if looks.withLock({ $0 += 1; return $0 == last }) { gates.open(1) }
            return nil
        }
        var client: AsyncClient? = AsyncClient(context: ConnectionContext(), limits: limits) { ended.open(0) }
        #expect(try await client!.response(to: servers.url, servers.options).body == text("a"))
        client = nil
        await Self.wait(for: 0, ended)
        #expect(servers.requestCount(version) == (1, 1))
    }

    /// The network goes away between two requests: the system sends the second again and again, and has no answer. (It takes 0.4 s to have done so twice.)
    @Test(arguments: [Version.http1, .http2]) func networkIsGone(_ version: Version) async throws {
        let servers = try Servers(version, { _ in [[.readRequest, .send(answer("a")), .goSilent, .open(1)], [.readRequest, .send(answer("b"))]] },
                                  { _ in [[.readStream(1), .send(answer2(1, "a")), .goSilent, .open(1)], [.readStream(1), .send(answer2(1, "b"))]] }, { _ in [] })
        let client = AsyncClient(context: ConnectionContext(), limits: Self.limits(nil))
        #expect(try await client.response(to: servers.url, servers.options).body == text("a"))
        await Self.wait(for: 1, servers.gates)
        #expect(try await client.response(to: servers.url, servers.options).body == text("b"))
    }

    /// Asked as often as it may be, and all of that acknowledged, a connection isn't looked at any more; but once its server has spoken it is again, as its network may go away then.
    @Test func looksAgainAfterAWord() async throws {
        let ping: Step = .send([0, 0, 8, 6, 0, 0, 0, 0, 0] + [UInt8](repeating: 1, count: 8))
        let servers = try Servers(.http2, { _ in [] }, { _ in [[
            // (A request before it: after that the connection's own first words are over, which would count as the server's, and there are three pings, no more.)
            .readStream(1), .send(answer2(1, "b")), .readStream(3), .readPing(), .readPing(), .readPing(), .open(1),
            // (The first is taken for an answer, and so are both if they come between two looks.)
            ping, .untilArrived, .open(2), .readPing(isAnswer: true), .wait(3), ping, .readPing(isAnswer: true), .readPing(), .send(answer2(3, "a")),
        ]] }, { _ in [] })
        defer { servers.gates.openAll() }
        var limits = Self.limits(nil), options = servers.options
        let gates = servers.gates
        limits.silence.pingDelay = 1_000_000
        limits.silence.pathLookup = { descriptor in
            guard gates.isOpen(1) else { return nil }
            // (The last look before the first word may come this late: then that's still to be read.)
            gates.wait(2)
            var byte: UInt8 = 0
            if recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT) < 0 { gates.open(3) }
            return nil
        }
        // (Should nobody ask again.)
        options.connection.transferTimeout = .seconds(20)
        let client = AsyncClient(context: ConnectionContext(), limits: limits)
        #expect(try await client.response(to: servers.url, options).body == text("b"))
        #expect(try await client.response(to: servers.url, options).body == text("a"))
    }

    /// It goes away when the request has arrived: only a ping finds out.
    @Test(arguments: [Version.http2, .http3]) func networkIsGoneMeanwhile(_ version: Version) async throws {
        let servers = try Servers(version, { _ in [] }, { _ in [[.readStream(1), .goSilent], [.readStream(1), .send(answer2(1, "b"))]] },
                                  { _ in [[.waitForStreamEnd(0), .vanish]] + [[QUICStep]](repeating: [.waitForStreamEnd(0), .send(answer3("b"), on: 0, isFinal: true)], count: 3) })
        var limits = Self.limits(nil)
        // (Not all three before a server on a busy machine has read the request.)
        limits.silence.pingDelay = 50_000_000
        let client = AsyncClient(context: ConnectionContext(), limits: limits)
        #expect(try await client.response(to: servers.url, servers.options).body == text("b"))
    }
}
