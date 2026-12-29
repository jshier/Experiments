import Bytes
import BytesQUICTestSupport
import BytesTesting
import BytesTestSupport
import Darwin
import Foundation
import HTTPBytes
import SwurlCore
import Synchronization
import Testing

private let earlyDataPort = ProcessInfo.processInfo.environment["SWURL_EARLY_DATA_PORT"].flatMap(UInt16.init)

// MARK: What the servers say, and how they are asked

private func text(_ text: String) -> [UInt8] { Array(text.utf8) }
private func address(_ port: UInt16, _ path: String = "/", scheme: String = "http") throws -> HTTPURL { try HTTPURL(parsing: text("\(scheme)://127.0.0.1:\(port)\(path)").span.bytes) }
/// HTTP/1.1: a head, and as much of a body as there is.
private func answer(_ body: String, announcing byteCount: Int? = nil, _ status: String = "200 OK", _ fields: String = "") -> [UInt8] {
    text("HTTP/1.1 \(status)\r\n\(fields)Content-Length: \(byteCount ?? body.utf8.count)\r\n\r\n\(body)")
}

/// HTTP/3: a head (200, from the static table), with a length if there's one of one digit to 63, and DATA.
private func head3(_ byteCount: Int? = nil) -> [UInt8] {
    let length = byteCount.map { [0x54, UInt8("\($0)".utf8.count)] + text("\($0)") } ?? []
    return [1, UInt8(3 + length.count), 0, 0, 0xC0 | 25] + length
}

private func data3(_ body: [UInt8]) -> [UInt8] { [0] + (0..<4).map { UInt8(truncatingIfNeeded: body.count >> (24 - 8 * $0)) | ($0 == 0 ? 0x80 : 0) } + body }
private func data3(_ body: String) -> [UInt8] { data3(text(body)) }
private let settings3 = ScriptedQUICServer.Step.send([0, 4, 0], on: 3, isFinal: false)
/// HTTP/2: DATA of any size.
private func data2(_ stream: UInt32, _ body: [UInt8], ends: Bool = true) -> [UInt8] {
    stride(from: 0, to: body.count, by: 16384).flatMap { HTTP2Script.frame(0, ends && $0 + 16384 >= body.count ? 1 : 0, stream, Array(body[$0..<min($0 + 16384, body.count)])) }
}

private func requesting(_ version: AsyncClientHostileTests.Version) -> TransferOptions {
    var options = TransferOptions()
    switch version {
    case .http1: break
    case .http2: options.assumesHTTP2 = true
    case .http3: (options.http3, options.tls.verifies) = (.only, false)
    }
    return options
}

/// ``AsyncClient`` as its design describes it, written without a look at how it's made: requests cancelled wherever they are, clients that go, and servers that mean harm.
/// Everybody waits for gates, never for time.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct AsyncClientHostileTests {
    enum Version: CaseIterable { case http1, http2, http3 }

    typealias Step = ScriptedServer.Step
    typealias QUICStep = ScriptedQUICServer.Step
    typealias Gates = ScriptedServer.Gates

    // MARK: What the client does

    /// A client whose end opens gate 0.
    private static func client(_ gates: Gates, _ limits: AsyncClientLimits = AsyncClientLimits()) -> AsyncClient { AsyncClient(context: ConnectionContext(), limits: limits) { gates.open(0) } }

    /// Until there are no more sockets to `port`: a helper that was making a connection closes it after its client is gone. (One that never does is found by the time limit.)
    private static func waitUntilClosed(_ kind: Int32, peerPort port: UInt16) async {
        while !OpenSockets.closedOnExec(kind, peerPort: port).isEmpty { await pass(.microseconds(100)) }
    }

    /// One of the test's threads waits.
    private static func wait(for gate: Int, _ gates: Gates) async { gates.wait(gate) }

    /// How something ended, if not well.
    private static func failure(_ body: () async throws(TransferError) -> Void) async -> TransferErrorCode? {
        do throws(TransferError) { try await body() } catch { return error.code }
        return nil
    }

    private static func start(_ body: @escaping @Sendable () async throws(TransferError) -> Void) -> Task<TransferErrorCode?, Never> {
        Task.immediate(executorPreference: OwnThreads.executor) { await failure(body) }
    }

    /// Everything that came, and how it ended.
    private static func read(_ body: ResponseBody) async -> (text: String, failure: TransferErrorCode?) {
        var bytes: [UInt8] = []
        let code = await failure { () throws(TransferError) in for try await piece in body { bytes += piece } }
        return (String(decoding: bytes, as: UTF8.self), code)
    }

    /// One server of each kind; only the version's is asked.
    private struct Servers {
        let gates = Gates(), server: ScriptedServer, quicServer: ScriptedQUICServer, url: HTTPURL, options: TransferOptions

        init(_ version: Version, _ http1: [[Step]], _ http2: [Step], _ http3: (Gates) -> [QUICStep], path: String = "/", streamCount: UInt64? = nil) throws {
            server = try ScriptedServer(gates: gates)
            server.start(version == .http1 ? http1 : [[.readHead, .send(HTTP2Script.settings)] + http2])
            var quicOptions = ScriptedQUICServer.Options()
            quicOptions.streamCount = streamCount
            quicServer = try ScriptedQUICServer([[settings3] + http3(gates)], options: quicOptions)
            url = try version == .http3 ? address(quicServer.port, path, scheme: "https") : address(server.port, path)
            options = requesting(version)
        }
    }

    // MARK: Cancelling

    /// A task that was cancelled before it asked: nothing is sent, or even connected to.
    @Test(arguments: [false, true]) func cancelledFirst(isStreamed: Bool) async throws {
        let gates = Gates(), server = try ScriptedServer(gates: gates)
        server.start([[.readRequest, .send(answer("a"))]])
        var client: AsyncClient? = Self.client(gates)
        let url = try address(server.port)
        let task = Self.start { [client] () throws(TransferError) in
            withUnsafeCurrentTask { $0?.cancel() }
            if isStreamed { _ = try await client!.open(url) } else { _ = try await client!.response(to: url) }
        }
        #expect(await task.value == .cancelled)
        client = nil
        await Self.wait(for: 0, gates)
        #expect(server.stop().isEmpty)
    }

    /// A connection that takes one request at a time: the others wait for their streams, and leave without them.
    @Test(arguments: [Version.http2, .http3]) func cancelledWaitingForAStream(_ version: Version) async throws {
        let servers = try Servers(version, [], [
            .send(HTTP2Script.frame(4, 0, 0, [0, 3, 0, 0, 0, 1])), .readStream(1), .send(HTTP2Script.head(1) + HTTP2Script.data(1, "0")),
            .readStream(3), .open(1), .wait(2), .send(HTTP2Script.head(3) + HTTP2Script.data(3, "a")), .readStream(5), .send(HTTP2Script.head(5) + HTTP2Script.data(5, "b")),
        ], { gates in
            [.waitForStreamEnd(0), .send(head3() + data3("0"), on: 0, isFinal: true), .waitForStreamEnd(4), .call {
                gates.open(1)
                gates.wait(2)
            }, .send(head3() + data3("a"), on: 4, isFinal: true), .frames([0x12, 3]), .waitForStreamEnd(8), .send(head3() + data3("b"), on: 8, isFinal: true)]
        }, streamCount: 2)
        defer { servers.gates.openAll() }
        var limits = AsyncClientLimits()
        limits.maximumConnectionsPerHost = 1
        var client: AsyncClient? = Self.client(servers.gates, limits)
        let (url, options) = (servers.url, servers.options)
        func ask(_ expected: String) -> Task<TransferErrorCode?, Never> {
            Self.start { [client] () throws(TransferError) in
                let body = try await client!.response(to: url, options).body
                #expect(body == text(expected))
            }
        }
        // (After this one the client knows how many the server takes.)
        #expect(await ask("0").value == nil)
        let first = ask("a")
        await Self.wait(for: 1, servers.gates)
        for task in (0..<3).map({ _ in ask("nothing") }).reversed() {
            task.cancel()
            #expect(await task.value == .cancelled)
        }
        servers.gates.open(2)
        #expect(await first.value == nil)
        #expect(await ask("b").value == nil)
        client = nil
        await Self.wait(for: 0, servers.gates)
        if version == .http3 { #expect(servers.quicServer.stop().map { $0.streams.keys.filter { $0 & 3 == 0 }.sorted() } == [[0, 4, 8]]) }
    }

    /// The tests' own server: a datagram for whoever had its port before is no connection, and takes nobody's script.
    @Test func strayDatagram() async throws {
        let server = try ScriptedQUICServer([[settings3, .waitForStreamEnd(0), .send(head3() + data3("a"), on: 0, isFinal: true)]])
        let stranger = socket(AF_INET, SOCK_DGRAM, 0), stray = [UInt8](repeating: 0x51, count: 22)
        defer { close(stranger) }
        var name = sockaddr_in()
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        (name.sin_len, name.sin_family, name.sin_port) = (UInt8(length), sa_family_t(AF_INET), server.port.bigEndian)
        name.sin_addr.s_addr = inet_addr("127.0.0.1")
        // Unsafe: an IPv4 address seen as any family's. Safe: the call is told its size, and it outlives it.
        let count = withUnsafePointer(to: &name) { unsafe $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { unsafe sendto(stranger, stray, stray.count, 0, $0, length) } }
        #expect(count == stray.count)
        #expect(try await AsyncClient().response(to: address(server.port, scheme: "https"), requesting(.http3)).body == text("a"))
    }

    /// A server that never says a word over QUIC: whoever waits for it is let go, and its socket too.
    @Test func cancelledHandshakeOverQUIC() async throws {
        let silent = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(silent) }
        var name = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        (name.sin_len, name.sin_family, name.sin_addr.s_addr) = (UInt8(length), sa_family_t(AF_INET), inet_addr("127.0.0.1"))
        // Unsafe: an IPv4 address seen as any family's. Safe: the calls are told its size, and it outlives them.
        let isBound = withUnsafeMutablePointer(to: &name) { unsafe $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { unsafe bind(silent, $0, length) == 0 && getsockname(silent, $0, &length) == 0 } }
        try #require(isBound)
        let port = UInt16(bigEndian: name.sin_port), url = try address(port, scheme: "https"), gates = Gates()
        var client: AsyncClient? = Self.client(gates)
        let tasks = (0..<2).map { _ in Self.start { [client] () throws(TransferError) in _ = try await client!.response(to: url, requesting(.http3)) } }
        // (Its first datagram.)
        var byte: UInt8 = 0
        // Unsafe: a datagram's first byte is written to `byte`. Safe: there's room for one, which is what the call is told.
        _ = await Self.receive { unsafe recv(silent, &byte, 1, 0) }
        for task in tasks {
            task.cancel()
            #expect(await task.value == .cancelled)
        }
        client = nil
        await Self.wait(for: 0, gates)
        await Self.waitUntilClosed(SOCK_DGRAM, peerPort: port)
    }

    private static func receive(_ body: () -> Int) async -> Int { body() }

    /// There's room for one handshake in all, and its server says nothing: another server's client has the room as soon as nobody waits for that one.
    @Test(arguments: [false, true]) func silentServersPlace(isStreamed: Bool) async throws {
        let gates = Gates(), silent = try ScriptedServer(gates: gates), other = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        silent.start([[.read(5), .open(1), .readHead, .open(2)]])
        other.start([[.readRequest, .send(answer("a"))]])
        var limits = AsyncClientLimits()
        limits.maximumConnecting = 1
        let client = AsyncClient(limits: limits), url = try address(silent.port, scheme: "https"), otherURL = try address(other.port)
        let task = Self.start { () throws(TransferError) in
            if isStreamed { _ = try await client.open(url) } else { _ = try await client.response(to: url) }
        }
        await Self.wait(for: 1, gates)
        async let answer = client.response(to: otherURL)
        task.cancel()
        #expect(await task.value == .cancelled)
        #expect(try await answer.body == text("a"))
        await Self.wait(for: 2, gates)
    }

    /// A reader that waits for more is cancelled: its server hears of it, and another body on the way isn't touched.
    @Test(arguments: Version.allCases) func cancelledReading(_ version: Version) async throws {
        let servers = try Servers(version, [
            [.readRequest, .send(answer("a", announcing: 9)), .readHead, .open(1)],
            [.readRequest, .send(answer("b", announcing: 2)), .wait(1), .send(text("c"))],
        ], [
            .readStream(1), .send(HTTP2Script.head(1) + HTTP2Script.data(1, "a", ends: false)), .readStream(3), .send(HTTP2Script.head(3) + HTTP2Script.data(3, "b", ends: false)),
            .readReset(1), .send(HTTP2Script.data(3, "c")),
        ]) { _ in
            [
                .waitForStreamEnd(0), .send(head3() + data3("a"), on: 0, isFinal: false), .waitForStreamEnd(4), .send(head3() + data3("b"), on: 4, isFinal: false),
                .waitForStreamEnd(8), .send(head3() + data3("d"), on: 8, isFinal: true), .send(data3("c"), on: 4, isFinal: true),
            ]
        }
        defer { servers.gates.openAll() }
        var client: AsyncClient? = Self.client(servers.gates)
        let (url, options) = (servers.url, servers.options), first = try await client!.open(url, options).body, second = try await client!.open(url, options).body
        #expect(try await first.first { _ in true } == text("a"))
        #expect(try await second.first { _ in true } == text("b"))
        let task = Self.start { () throws(TransferError) in
            var iterator = first.makeAsyncIterator()
            while try await iterator.next() != nil {}
        }
        task.cancel()
        #expect(await task.value == .cancelled)
        // (Whoever asks again hears that it's over, rather than nothing.)
        #expect(await Self.read(first).failure == .cancelled)
        // (A server without a step for it: another request says that it's time.)
        if version == .http3 { #expect(try await client!.response(to: url, options).body == text("d")) }
        let rest = await Self.read(second)
        #expect(rest.text == "c" && rest.failure == nil)
        client = nil
        guard version == .http3 else { return }
        let connection = try #require(servers.quicServer.stop().first)
        #expect(connection.streams[0]?.stopCode != nil && connection.streams[4]?.stopCode == nil)
    }

    /// Somebody else would be asked next: not any more. (Whether the first answer is there already when the task is cancelled, nobody knows: it's all the same.)
    @Test(arguments: Version.allCases, [false, true]) func cancelledOnTheWayElsewhere(_ version: Version, isWhole: Bool) async throws {
        let fields = [("location", "/there"), ("content-length", "2")]
        let servers = try Servers(version, [
            [.readRequest, .send(answer(isWhole ? "ab" : "a", announcing: 2, "302 Found", "Location: /there\r\n")), .open(1), .readHead],
            [.readHead],
        ], [.readStream(1), .send(HTTP2Script.head(1, 302, fields) + HTTP2Script.data(1, isWhole ? "ab" : "a", ends: isWhole)), .open(1)]) { gates in
            // (302: `:status` by its name; `location` by its.)
            let head: [UInt8] = [1, 0, 0, 0, 0x5F, 0x09, 3] + text("302") + [0x5C, 6] + text("/there")
            return [.waitForStreamEnd(0), .send([1, UInt8(head.count - 2)] + head[2...] + data3("a"), on: 0, isFinal: isWhole), .call { gates.open(1) }]
        }
        defer { servers.gates.openAll() }
        var client: AsyncClient? = Self.client(servers.gates), options = servers.options
        options.redirects.follows = true
        let (url, following) = (servers.url, options)
        let task = Self.start { [client] () throws(TransferError) in _ = try await client!.response(to: url, following) }
        await Self.wait(for: 1, servers.gates)
        task.cancel()
        #expect(await task.value == .cancelled)
        client = nil
        await Self.wait(for: 0, servers.gates)
        guard version == .http1, !isWhole else { return }
        #expect(servers.server.stop().count == 1)
    }

    /// A request that's over isn't cancelled any more: its connection is the next one's.
    @Test(arguments: Version.allCases) func cancelledAfterwards(_ version: Version) async throws {
        let servers = try Servers(version, [[.readRequest, .send(answer("a")), .readRequest, .send(answer("a"))]], [1, 3].flatMap { stream -> [Step] in
            [.readStream(stream), .send(HTTP2Script.head(stream) + HTTP2Script.data(stream, "a"))]
        }, { _ in [0, 4].flatMap { [.waitForStreamEnd($0), .send(head3() + data3("a"), on: $0, isFinal: true)] } })
        let client = AsyncClient(), (url, options) = (servers.url, servers.options)
        let task = Task(executorPreference: OwnThreads.executor) {
            let response = try await client.response(to: url, options)
            withUnsafeCurrentTask { $0?.cancel() }
            await #expect(Self.failure { () throws(TransferError) in _ = try await client.response(to: url, options) } == .cancelled)
            return response.body
        }
        #expect(try await task.value == text("a"))
        #expect(try await client.response(to: url, options).body == text("a"))
    }

    /// A body without a byte, whose first reading waits for a gate, and the client's thread with it: what happens meanwhile, it finds at once.
    private final class Stopper: BodySource {
        private let gates: Gates

        init(_ gates: Gates) { self.gates = gates }
        func read(into _: inout OutputRawSpan) throws(BodySourceFailure) -> BodySourceState {
            gates.open(4)
            gates.wait(5)
            return .end
        }

        func rewind() -> Bool { true }
        func attach(_: BodyWaker) -> Bool { true }
        func didEnd() {}
    }

    /// The cancelling and the whole redirect are there at the same time: nobody is asked for what it leads to.
    @Test func cancelledWithTheRedirect() async throws {
        let gates = Gates(), server = try ScriptedServer(gates: gates), other = try ScriptedServer()
        defer { gates.openAll() }
        server.start([[.readRequest, .open(1), .wait(2), .send(answer("", "302 Found", "Location: /there\r\n")), .open(3), .readRequest, .send(answer("evil"))]])
        other.start([[.readRequest, .send(answer("a"))]])
        let ended = Gates(), url = try address(server.port), otherURL = try address(other.port)
        var client: AsyncClient? = Self.client(ended), options = TransferOptions()
        options.redirects.follows = true
        let following = options
        let task = Self.start { [client] () throws(TransferError) in _ = try await client!.response(to: url, following) }
        await Self.wait(for: 1, gates)
        options.request.kind = .post
        options.request.body = .source(Stopper(gates), byteCount: nil)
        let stopping = options
        let stopper = Self.start { [client] () throws(TransferError) in _ = try await client!.response(to: otherURL, stopping) }
        await Self.wait(for: 4, gates)
        gates.open(2)
        await Self.wait(for: 3, gates)
        task.cancel()
        gates.open(5)
        #expect(await task.value == .cancelled)
        #expect(await stopper.value == nil)
        client = nil
        await Self.wait(for: 0, ended)
        #expect(server.stop().map { String(decoding: $0, as: UTF8.self).contains("/there") } == [false])
    }

    /// There's room for one body that waits for its reader. Once that's read as far as it has come, the room is another's, though it hasn't ended.
    @Test func roomOfABodyThatGoesOn() async throws {
        let gates = Gates(), server = try ScriptedServer(gates: gates), other = try ScriptedServer(), size = 100_000
        defer { gates.openAll() }
        server.start([[.readRequest, .send(answer(String(repeating: "a", count: size), announcing: size + 1)), .wait(1), .send(text("b"))]])
        other.start([[Step]](repeating: [.readRequest, .send(answer("a"))], count: 1000))
        var limits = AsyncClientLimits()
        (limits.maximumPausedCount, limits.bodyBufferSize) = (1, 64 << 10)
        let client = AsyncClient(limits: limits), otherURL = try address(other.port), body = try await client.open(address(server.port)).body
        // (Until it's held back.)
        var code: TransferErrorCode?
        while code == nil, !Task.isCancelled { code = await Self.failure { () throws(TransferError) in _ = try await client.open(otherURL) } }
        #expect(code == .outOfMemory)
        var iterator = body.makeAsyncIterator(), byteCount = 0
        while byteCount < size, let piece = try await iterator.next() { byteCount += piece.count }
        #expect(try await Self.read(client.open(otherURL).body).text == "a")
        gates.open(1)
        #expect(try await iterator.next() == text("b"))
        #expect(try await iterator.next() == nil)
    }

    // MARK: The end

    /// Nobody has the client any more, but one of its requests is under way, and one of its bodies half read: it's there for both, and goes with the last.
    @Test(arguments: Version.allCases) func droppedInTheMiddle(_ version: Version) async throws {
        let servers = try Servers(version, [
            [.readRequest, .send(answer("a", announcing: 2)), .wait(2), .send(text("b"))],
            [.readRequest, .open(1), .wait(2), .send(answer("c"))],
        ], [
            .readStream(1), .send(HTTP2Script.head(1) + HTTP2Script.data(1, "a", ends: false)), .readStream(3), .open(1), .wait(2),
            .send(HTTP2Script.data(1, "b") + HTTP2Script.head(3) + HTTP2Script.data(3, "c")),
        ]) { gates in
            [
                .waitForStreamEnd(0), .send(head3() + data3("a"), on: 0, isFinal: false), .waitForStreamEnd(4), .call {
                    gates.open(1)
                    gates.wait(2)
                }, .send(data3("b"), on: 0, isFinal: true), .send(head3() + data3("c"), on: 4, isFinal: true),
            ]
        }
        defer { servers.gates.openAll() }
        // (The end's gate is one of its own: the servers' are all opened by `stop`.)
        let gates = Gates(), (url, options) = (servers.url, servers.options)
        var client: AsyncClient? = Self.client(gates), body: ResponseBody? = try await client!.open(url, options).body
        #expect(try await body!.first { _ in true } == text("a"))
        let task = Self.start { [client] () throws(TransferError) in
            let response = try await client!.response(to: url, options)
            #expect(response.body == text("c"))
        }
        await Self.wait(for: 1, servers.gates)
        client = nil
        servers.gates.open(2)
        #expect(await task.value == nil)
        let rest = await Self.read(body!)
        #expect(rest.text == "b" && rest.failure == nil)
        body = nil
        await Self.wait(for: 0, gates)
        if version != .http3 { await Self.waitUntilClosed(SOCK_STREAM, peerPort: servers.server.port) }
    }

    /// A body half read is all that's left of its client, and is let go of: both end, and nothing stays open.
    @Test(arguments: Version.allCases) func halfReadAndDropped(_ version: Version) async throws {
        let servers = try Servers(version, [[.readRequest, .send(answer("a", announcing: 9))]], [.readStream(1), .send(HTTP2Script.head(1) + HTTP2Script.data(1, "a", ends: false))]) { _ in
            [.waitForStreamEnd(0), .send(head3() + data3("a"), on: 0, isFinal: false)]
        }
        let gates = Gates()
        var body: ResponseBody? = try await Self.client(gates).open(servers.url, servers.options).body
        #expect(try await body!.first { _ in true } == text("a"))
        body = nil
        await Self.wait(for: 0, gates)
        await Self.waitUntilClosed(version == .http3 ? SOCK_DGRAM : SOCK_STREAM, peerPort: version == .http3 ? servers.quicServer.port : servers.server.port)
        if version != .http3 { #expect(servers.server.stop().count == 1) }
    }

    /// Requests that start while everybody lets go of the client, some cancelled at the same time: each is over once, and each client's thread goes.
    @Test func goingWhileStarting() async throws {
        // (Nobody listens there.)
        let url = try address(1)
        let ended = Watched(0), count = 200
        for index in 0..<count {
            var client: AsyncClient? = AsyncClient(context: ConnectionContext(), limits: AsyncClientLimits()) { ended.update { $0 += 1 } }
            let tasks = (0..<3).map { _ in Task(executorPreference: OwnThreads.executor) { [client] in await Self.failure { () throws(TransferError) in _ = try await client!.response(to: url) } } }
            client = nil
            if index & 1 == 0 { for task in tasks { task.cancel() } }
            for task in tasks {
                let code = await task.value
                #expect(code == .couldNotConnect || index & 1 == 0 && code == .cancelled)
            }
        }
        await ended.until { $0 == count }
        #expect(ended.value == count)
    }

    /// Whatever goes wrong with one request is nothing to the next.
    @Test func afterFailures() async throws {
        let server = try ScriptedServer(), client = AsyncClient(), url = try address(server.port)
        let bad: [[Step]] = [
            [.readRequest, .close], [.readRequest, .reset], [.readRequest, .send(text("HTTP/1.1 200 OK\r\nContent-Length: x\r\n\r\n"))], [.readRequest, .send([0, 1, 2]), .close],
            [.readRequest, .send(answer("a", announcing: 2)), .close], [.readRequest, .send(text("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n"))],
        ]
        server.start(bad.flatMap { [$0, [.readRequest, .send(answer("a")), .close]] })
        for index in bad.indices {
            #expect(await Self.failure { () throws(TransferError) in _ = try await client.response(to: url) } != nil, "\(index)")
            #expect(try await client.response(to: url).body == text("a"), "\(index)")
        }
    }

    // MARK: Servers that mean harm

    /// A body that isn't as long as was said. What's behind its end is nobody's answer, whatever it looks like.
    @Test(arguments: Version.allCases, [false, true]) func wrongLength(_ version: Version, isLonger: Bool) async throws {
        let evil = String(decoding: answer("evil"), as: UTF8.self), body = isLonger ? "ab" + evil : "ab", length = isLonger ? 2 : 5
        let fields = [("content-length", "\(length)")]
        let servers = try Servers(version, [
            [.readRequest, .send(answer(body, announcing: length)), isLonger ? .readRequest : .close], [.readRequest, .send(answer("good"))],
        ], [
            .readStream(1), .send(HTTP2Script.head(1, 200, fields) + HTTP2Script.data(1, "ab", ends: !isLonger) + (isLonger ? HTTP2Script.data(1, evil) : [])),
            .readStream(3), .send(HTTP2Script.head(3) + HTTP2Script.data(3, "good")),
        ]) { _ in
            [
                .waitForStreamEnd(0), .send(head3(length) + data3("ab") + (isLonger ? data3(evil) : []), on: 0, isFinal: true),
                .waitForStreamEnd(4), .send(head3() + data3("good"), on: 4, isFinal: true),
            ]
        }
        let client = AsyncClient(), response = try await client.open(servers.url, servers.options), (text, code) = await Self.read(response.body)
        #expect(text == "ab")
        // (HTTP/1.1 can't tell that there's more until something else is expected.)
        #expect(version == .http1 && isLonger ? code == nil : code != nil, "\(String(describing: code))")
        #expect(try await client.response(to: servers.url, servers.options).body == Array("good".utf8))
    }

    /// How a server ends a body in the middle: what came before it is read first, whether the reader was there already or not.
    enum Break: CaseIterable { case reset, goaway, goawayKeeping, closed }

    @Test(arguments: Break.allCases, [false, true]) func brokenOverHTTP2(_ kind: Break, isReading: Bool) async throws {
        let gates = Gates(), server = try ScriptedServer(gates: gates), start = HTTP2Script.head(1) + HTTP2Script.data(1, "ab", ends: false)
        defer { gates.openAll() }
        let end: [Step] = switch kind {
        case .reset: [.send(HTTP2Script.reset(1, 2)), .readStream(3), .send(HTTP2Script.head(3) + HTTP2Script.data(3, "next"))]
        case .goaway: [.send(HTTP2Script.goaway(last: 0, 2))]
        case .goawayKeeping: [.send(HTTP2Script.goaway(last: 1)), .wait(2), .send(HTTP2Script.data(1, "cd"))]
        case .closed: [.close]
        }
        let first: [Step] = [.readHead, .send(HTTP2Script.settings), .readStream(1), .send(start)] + (isReading ? [.wait(1)] : []) + end
        server.start([first, [.readHead, .send(HTTP2Script.settings), .readStream(1), .send(HTTP2Script.head(1) + HTTP2Script.data(1, "next"))]])
        let client = AsyncClient(), url = try address(server.port), options = requesting(.http2), body = try await client.open(url, options).body
        if isReading {
            #expect(try await body.first { _ in true } == text("ab"))
            gates.open(1)
        }
        // (One that says goodbye takes nobody else: the next one's connection is another, while the first goes on.)
        if kind == .goawayKeeping {
            gates.open(2)
        }
        let rest = await Self.read(body), expected = (isReading ? "" : "ab") + (kind == .goawayKeeping ? "cd" : "")
        #expect(rest.text == expected && (rest.failure == nil) == (kind == .goawayKeeping), "\(rest)")
        #expect(try await client.response(to: url, options).body == text("next"))
    }

    /// GOAWAY's last request is this one, or it isn't; and a reset, of which only the end must be heard (QUIC may drop what came before it).
    @Test(arguments: Break.allCases) func brokenOverHTTP3(_ kind: Break) async throws {
        let end: [QUICStep] = switch kind {
        case .reset: [.reset(on: 0, code: 2, reliableSize: nil), .waitForStreamEnd(4), .send(head3() + data3("next"), on: 4, isFinal: true)]
        case .goaway: [.send([7, 1, 0], on: 3, isFinal: false), .close(code: 0)]
        case .goawayKeeping: [.send([7, 1, 4], on: 3, isFinal: false), .send(data3("cd"), on: 0, isFinal: true)]
        case .closed: [.close(code: 2)]
        }
        let server = try ScriptedQUICServer([[settings3, .waitForStreamEnd(0), .send(head3() + data3("ab"), on: 0, isFinal: false), .waitForDelivery] + end,
                                             [settings3, .waitForStreamEnd(0), .send(head3() + data3("next"), on: 0, isFinal: true)]])
        let client = AsyncClient(), url = try address(server.port, scheme: "https"), options = requesting(.http3), body = try await client.open(url, options).body
        let rest = await Self.read(body)
        switch kind {
        case .goawayKeeping: #expect(rest.text == "abcd" && rest.failure == nil, "\(rest)")
        case .reset: #expect("ab".hasPrefix(rest.text) && rest.failure != nil, "\(rest)")
        case .goaway, .closed: #expect(rest.text == "ab" && rest.failure != nil, "\(rest)")
        }
        #expect(try await client.response(to: url, options).body == text("next"))
    }

    enum Endless: CaseIterable { case field, fields, interim, chunkExtension, trailers }

    /// Something that must end and doesn't: the client doesn't take 64 MB of it.
    @Test(arguments: Endless.allCases, [false, true]) func endless(_ kind: Endless, isStreamed: Bool) async throws {
        let server = try ScriptedServer(), chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
        let (start, piece) = switch kind {
        case .field: ("HTTP/1.1 200 OK\r\nX: ", String(repeating: "y", count: 1000))
        case .fields: ("HTTP/1.1 200 OK\r\n", "X: yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\r\n")
        case .interim: ("", "HTTP/1.1 103 Early Hints\r\nLink: </a>; rel=preload\r\n\r\n")
        case .chunkExtension: (chunked + "1;", String(repeating: "y", count: 1000))
        case .trailers: (chunked + "1\r\na\r\n0\r\n", "X: yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\r\n")
        }
        let megabyte = text(String(repeating: piece, count: (1 << 20) / piece.utf8.count))
        server.start([[.readRequest, .send(text(start))] + [Step](repeating: .send(megabyte), count: 64) + [.close], [.readRequest, .send(answer("a"))]])
        let client = AsyncClient(), url = try address(server.port)
        var error: TransferError?
        do throws(TransferError) {
            if isStreamed { for try await _ in try await client.open(url).body {} } else { _ = try await client.response(to: url) }
        } catch let failure { error = failure }
        // (Not that the server has gone.)
        let isHead = kind == .field || kind == .fields || kind == .interim
        #expect(error?.message.contains(isHead ? "Too large response headers" : "chunk") == true, "\(String(describing: error))")
        #expect(try await client.response(to: url).body == text("a"))
    }

    /// The same in HTTP/2's frames: a head whose CONTINUATIONs don't end.
    @Test func endlessContinuation() async throws {
        let server = try ScriptedServer(), client = AsyncClient(), url = try address(server.port)
        let literal: [UInt8] = [0, 1, 0x78, 100] + [UInt8](repeating: 0x79, count: 100), block = [UInt8]([[UInt8]](repeating: literal, count: 150).joined())
        let pieces = [UInt8]([[UInt8]](repeating: HTTP2Script.frame(9, 0, 1, block), count: 64).joined())
        server.start([[.readHead, .send(HTTP2Script.settings), .readStream(1), .send(HTTP2Script.frame(1, 0, 1, [0x88]))] + [Step](repeating: .send(pieces), count: 64),
                      [.readHead, .send(HTTP2Script.settings), .readStream(1), .send(HTTP2Script.head(1) + HTTP2Script.data(1, "a"))]])
        #expect(await Self.failure { () throws(TransferError) in _ = try await client.open(url, requesting(.http2)) } != nil)
        #expect(try await client.response(to: url, requesting(.http2)).body == text("a"))
    }

    /// Everything a byte at a time.
    @Test(arguments: [Version.http1, .http2]) func trickled(_ version: Version) async throws {
        let long = String(repeating: "abcdefg", count: 300)
        let servers = try Servers(version, [[.readRequest, .sendInPieces(answer(long), 1), .readRequest, .sendInPieces(answer(long), 1)]], [1, 3].flatMap { stream -> [Step] in
            [.readStream(stream), .sendInPieces(HTTP2Script.head(stream) + HTTP2Script.data(stream, long), 1)]
        }, { _ in [] })
        let client = AsyncClient(), read = try await Self.read(client.open(servers.url, servers.options).body)
        #expect(read.text == long && read.failure == nil)
        #expect(try await client.response(to: servers.url, servers.options).body == text(long))
    }

    /// Round and round, over the connection that's there.
    @Test(arguments: [false, true]) func redirectedForEver(isStreamed: Bool) async throws {
        let server = try ScriptedServer(), client = AsyncClient(), url = try address(server.port)
        server.start([[Step](repeating: .readRequest, count: 1) + (0..<200).flatMap { _ -> [Step] in [.send(answer("a", "302 Found", "Location: /\r\n")), .readRequest] }])
        var options = TransferOptions()
        options.redirects.follows = true
        let following = options
        let code = await Self.failure { () throws(TransferError) in
            if isStreamed { _ = try await client.open(url, following) } else { _ = try await client.response(to: url, following) }
        }
        #expect(code == .tooManyRedirects)
    }

    // MARK: Bodies that grow

    /// Blocks of one byte repeated, 128 KB each in 4 bytes (zstd); or matches of 258 bytes in 13 bits (gzip).
    private static func bomb(_ coding: String, megabytes: Int) -> [UInt8] {
        if coding == "zstd" {
            let count = megabytes * 8
            return [0x28, 0xB5, 0x2F, 0xFD, 0, 0x38] + (0..<count).flatMap { [$0 == count - 1 ? 3 : 2, 0, 0x10, 0x7A] as [UInt8] }
        }
        // Fixed codes, a bit at a time, least significant first: `z`, then matches at distance 1. No end: nobody comes that far.
        var bytes: [UInt8] = [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3], bits: UInt64 = 0, count = 0
        func add(_ code: String) {
            for bit in code.utf8 {
                bits |= UInt64(bit & 1) << count
                count += 1
                if count == 8 {
                    bytes.append(UInt8(bits))
                    (bits, count) = (0, 0)
                }
            }
        }
        add("1" + "10" + "10101010") // Last block, fixed codes, `z` (0x30 + 0x7A).
        for _ in 0..<(megabytes << 20) / 258 { add("11000101" + "00000") }
        return bytes
    }

    private static func bombServer(_ coding: String, megabytes: Int) throws -> ScriptedServer {
        let server = try ScriptedServer(), body = bomb(coding, megabytes: megabytes)
        server.start((0..<2).map { _ in [.readRequest, .send(text("HTTP/1.1 200 OK\r\nContent-Encoding: \(coding)\r\nContent-Length: \(body.count)\r\n\r\n") + body)] })
        return server
    }

    /// Whole, it's refused; and never made.
    @Test(arguments: ["zstd", "gzip"]) func expandingWhole(_ coding: String) async throws {
        let server = try Self.bombServer(coding, megabytes: 64), client = AsyncClient(), url = try address(server.port)
        var options = TransferOptions()
        options.request.acceptsCompression = true
        let accepting = options
        #expect(await Self.failure { () throws(TransferError) in _ = try await client.response(to: url, accepting, atMost: 1 << 20) } == .fileSizeExceeded)
    }

    /// As it's read, it's a piece at a time; and no more than the options allow.
    @Test(arguments: ["zstd", "gzip"], [false, true]) func expandingRead(_ coding: String, isLimited: Bool) async throws {
        let megabytes = coding == "zstd" ? 1024 : 16, server = try Self.bombServer(coding, megabytes: megabytes), client = AsyncClient(), url = try address(server.port)
        var options = TransferOptions()
        options.request.acceptsCompression = true
        if isLimited { options.maximumBodyByteCount = 5 << 20 }
        var buffer = ByteBuffer(capacity: 0), byteCount = 0, largest = 0, largestFootprint = 0
        let body = try await client.open(url, options).body, footprint = ProcessMemory.physicalFootprint
        var code: TransferErrorCode?
        do throws(TransferError) {
            while try await body.read(into: &buffer) {
                byteCount += buffer.unreadByteCount
                largest = max(largest, buffer.unreadByteCount)
                // (The process's, other tests' too: a bound with room for them, and less than what comes.)
                if largest == buffer.unreadByteCount || byteCount & 0xFF_FFFF == 0 { largestFootprint = max(largestFootprint, ProcessMemory.physicalFootprint) }
            }
        } catch { code = error.code }
        #expect(largest <= 1 << 20 && largestFootprint - footprint < 700 << 20, "\(largest) \(largestFootprint - footprint)")
        if isLimited {
            #expect(code == .fileSizeExceeded && byteCount <= 5 << 20, "\(byteCount)")
        } else {
            // (gzip's has no end.)
            #expect(coding == "zstd" ? code == nil : code != nil, "\(String(describing: code))")
            let whole = megabytes << 20
            #expect(coding == "zstd" ? byteCount == whole : whole - byteCount < 1 << 20, "\(byteCount)")
        }
    }

    /// 60 bodies that nobody reads, and a 61st that's read. Then they're let go of, and the client is as it was.
    @Test(arguments: Version.allCases) func sixtyUnread(_ version: Version) async throws {
        let count = 60, size = 1 << 20, window = 64 << 10, body = [UInt8](repeating: 0x61, count: size)
        let servers = try Servers(version, (0..<count + 3).map { _ in [[Step]](repeating: [.readRequest, .send(answer("", announcing: size) + body)], count: 3).flatMap(\.self) }, (0..<count + 3).flatMap { index -> [Step] in
            // (As much as the window lets it.)
            let stream = UInt32(2 * index + 1)
            return [.readStream(stream), .send(HTTP2Script.head(stream) + data2(stream, Array(body[..<window]), ends: index >= count))]
        }, { _ in
            (0..<UInt64(count + 3)).flatMap { [.waitForStreamEnd(4 * $0), .send(head3() + data3(body), on: 4 * $0, isFinal: true)] }
        }, streamCount: 100)
        var limits = AsyncClientLimits()
        limits.bodyBufferSize = window
        let gates = Gates(), expected = version == .http2 ? window : size
        var client: AsyncClient? = Self.client(gates, limits), bodies: [ResponseBody] = []
        for _ in 0..<count { try await bodies.append(client!.open(servers.url, servers.options).body) }
        let last = try await Self.read(client!.open(servers.url, servers.options).body)
        #expect(last.text.utf8.count == expected && last.failure == nil)
        bodies = []
        for _ in 0..<2 { #expect(try await client!.response(to: servers.url, servers.options).body.count == expected) }
        client = nil
        await Self.wait(for: 0, gates)
        await Self.waitUntilClosed(version == .http3 ? SOCK_DGRAM : SOCK_STREAM, peerPort: version == .http3 ? servers.quicServer.port : servers.server.port)
    }

    // MARK: At random

    /// HTTP/3's answer is what was sent (the server gives back each stream's bytes, less the first of them): how many come before that.
    private static func echoed(_ options: TransferOptions, _ body: [UInt8]) async throws -> Int {
        let server = try ScriptedQUICServer([[settings3, .waitForStreamEnd(0), .send(head3() + data3("a"), on: 0, isFinal: true)]]), gates = Gates()
        _ = try await client(gates).response(to: address(server.port, scheme: "https"), options)
        await wait(for: 0, gates)
        let request = try #require(server.stop().first?.request)
        return try #require(request.indices.first { request[$0...].starts(with: body) })
    }

    /// Lets some time go by without sleeping. (Yielding all the while is a change of threads each time here, two million in a run, which everything else on the machine waits for.)
    private static func pass(_ duration: Duration) async {
        await Task.yield()
        let end = ContinuousClock.now + duration
        while ContinuousClock.now < end {}
    }

    /// 480 requests, eight at a time, each cancelled after a while of its own, if it's not over yet: whole, as it comes, or half read. Each ends once, well or cancelled; and the
    /// client is none the worse.
    @Test(arguments: Version.allCases, [1, 2] as [UInt64]) func cancelledAtRandom(_ version: Version, seed: UInt64) async throws {
        let rounds = 60, width = 8, expected = String(repeating: "abcd", count: 500), count = rounds * width + 2, half = expected.utf8.count / 2
        let start = String(expected.utf8.prefix(half))!, end = String(expected.utf8.suffix(half))!
        var options = requesting(version), skipped = 0
        if version == .http3 {
            let body = head3() + data3(expected)
            options.request.kind = .post
            options.request.body = .bytes(body)
            options.request.headers = [CustomHeader("Host", "a")!]
            skipped = try await Self.echoed(options, body)
        }
        let script: [Step] = (0..<count).flatMap { _ -> [Step] in [.readRequest, .send(answer(start, announcing: 2 * half)), .send(text(end))] }, skippedByteCount = skipped
        let servers = try Servers(version, [[Step]](repeating: script, count: count), (0..<count).flatMap { index -> [Step] in
            let stream = UInt32(2 * index + 1)
            return [.readStream(stream), .send(HTTP2Script.head(stream) + HTTP2Script.data(stream, start, ends: false)), .send(HTTP2Script.data(stream, end))]
        }, { _ in [.waitForStreamEnd(0), .send(head3() + data3(expected), on: 0, isFinal: true), .echo(skipping: skippedByteCount)] }, streamCount: 1000)
        let gates = Gates(), url = servers.url, asked = options
        var client: AsyncClient? = Self.client(gates), random = SplitMix64(seed: seed), endedCount = 0, cancelledCount = 0
        #expect(try await client!.response(to: url, asked).body == text(expected))
        for _ in 0..<rounds {
            let kinds = (0..<width).map { _ in Int.random(in: 0..<3, using: &random) }
            // (Microseconds, from none to more than most of them take: a connection for each, over HTTP/3.)
            let waits = (0..<width).map { index in index == 0 ? Int.max : index == 1 ? 0 : 1 << Int.random(in: 0..<(version == .http3 ? 16 : 12), using: &random) }
            let tasks = kinds.map { kind in
                Self.start { [client] () throws(TransferError) in
                    guard kind > 0 else {
                        let body = try await client!.response(to: url, asked).body
                        #expect(body == text(expected))
                        return
                    }
                    let body = try await client!.open(url, asked).body
                    var iterator = body.makeAsyncIterator(), bytes: [UInt8] = []
                    while let piece = try await iterator.next() {
                        bytes += piece
                        if kind == 2 { return }
                    }
                    #expect(bytes == text(expected))
                }
            }
            for (index, wait) in waits.enumerated().sorted(by: { $0.element < $1.element }) where wait < .max {
                await Self.pass(.microseconds(wait))
                tasks[index].cancel()
            }
            for (index, task) in tasks.enumerated() {
                let code = await task.value
                #expect(code == nil || code == .cancelled && index > 0, "\(String(describing: code))")
                if code == nil { endedCount += 1 } else { cancelledCount += 1 }
            }
        }
        #expect(endedCount >= rounds && cancelledCount > 0, "\(endedCount) \(cancelledCount)")
        #expect(try await client!.response(to: url, asked).body == text(expected))
        client = nil
        await Self.wait(for: 0, gates)
        await Self.waitUntilClosed(version == .http3 ? SOCK_DGRAM : SOCK_STREAM, peerPort: version == .http3 ? servers.quicServer.port : servers.server.port)
    }

    /// Requests that go early, each on a connection of its own, whose helpers still have them when they're cancelled: from a server that takes them (nginx).
    @Test(.enabled(if: earlyDataPort != nil, "nginx isn't running (mise run test starts it)")) func cancelledEarlyData() async throws {
        let port = try #require(earlyDataPort), url = try address(port, "/last", scheme: "https"), gates = Gates()
        var options = TransferOptions()
        (options.tls.verifies, options.sendsEarlyData) = (false, true)
        let asked = options
        var client: AsyncClient? = Self.client(gates), random = SplitMix64(seed: 3), codes: [TransferErrorCode?] = []
        for index in 0..<150 {
            let task = Self.start { [client] () throws(TransferError) in
                let body = try await client!.response(to: url, asked).body
                #expect(body.starts(with: text("GET")))
            }
            if index % 3 > 0 {
                await Self.pass(.microseconds(1 << Int.random(in: 0..<12, using: &random)))
                task.cancel()
            }
            await codes.append(task.value)
            #expect(codes.last! == nil || codes.last! == .cancelled && index % 3 > 0, "\(index) \(String(describing: codes.last!))")
        }
        #expect(codes.contains(.cancelled))
        client = nil
        await Self.wait(for: 0, gates)
        await Self.waitUntilClosed(SOCK_STREAM, peerPort: port)
    }

    // MARK: Bodies made on the way

    private static func uploading(_ version: Version, _ body: AsyncBody) -> TransferOptions {
        var options = requesting(version)
        options.request.kind = .post
        options.request.body = .source(body, byteCount: nil)
        return options
    }

    /// Both ways at once: what's written next depends on what was read.
    @Test(arguments: Version.allCases) func uploadedWhileItStreams(_ version: Version) async throws {
        let servers = try Servers(version, [[
            .readHead, .send(text("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n")), .read(6), .send(text("1\r\nb\r\n")), .read(5), .send(text("0\r\n\r\n")),
        ]], [.send(HTTP2Script.head(1) + HTTP2Script.data(1, "a", ends: false)), .readData(1), .send(HTTP2Script.data(1, "b", ends: false)), .readStream(1), .send(data2(1, [0x63]))]) { _ in
            [.waitForStream(0), .send(head3() + data3("a"), on: 0, isFinal: false), .waitForStreamEnd(0), .send(data3("b"), on: 0, isFinal: true)]
        }
        let body = AsyncBody(), client = AsyncClient(), response = try await client.open(servers.url, Self.uploading(version, body))
        var iterator = response.body.makeAsyncIterator()
        #expect(try await iterator.next() == text("a"))
        try await body.write(text("x").span.bytes)
        if version != .http3 { #expect(try await iterator.next() == text("b")) }
        body.finish()
        #expect(try await iterator.next() == (version == .http1 ? nil : text(version == .http2 ? "c" : "b")))
        #expect(try await iterator.next() == nil)
    }

    /// Whoever writes waits, as the server takes no more: the request's end, by a cancelled task or a body that's let go of, is the writer's too.
    @Test(arguments: Version.allCases, [false, true]) func writerHearsOfTheEnd(_ version: Version, isStreaming: Bool) async throws {
        let servers = try Servers(version, [[.readHead] + (isStreaming ? [.send(answer("a", announcing: 9))] : []) + [.open(1), .wait(2)]],
                                  [.readData(1)] + (isStreaming ? [.send(HTTP2Script.head(1) + HTTP2Script.data(1, "a", ends: false))] : []) + [.open(1), .readReset(1), .open(3)]) { gates in
            [.waitForStream(0)] + (isStreaming ? [.send(head3() + data3("a"), on: 0, isFinal: false)] : []) + [.call { gates.open(1) }]
        }
        defer { servers.gates.openAll() }
        let body = AsyncBody(capacity: 1000), client = AsyncClient(), url = servers.url, options = Self.uploading(version, body)
        let writer = Task(executorPreference: OwnThreads.executor) { () async -> AsyncBody.Failure? in
            let piece = [UInt8](repeating: 0x7A, count: 100_000)
            do throws(AsyncBody.Failure) { while true { try await body.write(piece.span.bytes) } } catch { return error }
        }
        if isStreaming {
            var response: ResponseBody? = try await client.open(url, options).body
            #expect(try await response?.first { _ in true } == text("a"))
            response = nil
        } else {
            let task = Self.start { () throws(TransferError) in _ = try await client.response(to: url, options) }
            await Self.wait(for: 1, servers.gates)
            task.cancel()
            #expect(await task.value == .cancelled)
        }
        #expect(await writer.value == .notWanted)
        if version == .http2 { await Self.wait(for: 3, servers.gates) }
    }

    /// A 413 whose body nobody reads yet, over HTTP/2, while the writer goes on and the server takes it all.
    @Test func refusedAndHeldBack() async throws {
        let window = 64 << 10, open: [UInt8] = [0x3F, 0xFF, 0, 0], refusal = [UInt8](repeating: 0x6E, count: window - 1)
        let server = try ScriptedServer(), count = 100, byteCount = 10000
        server.start([[
            .readHead, .send(HTTP2Script.frame(4, 0, 0, [0, 4] + open) + HTTP2Script.frame(8, 0, 0, open)), .readData(1),
            .send(HTTP2Script.head(1, 413) + data2(1, refusal, ends: false)), .readStream(1), .send(HTTP2Script.data(1, "o")),
        ]])
        var limits = AsyncClientLimits()
        limits.bodyBufferSize = window
        let body = AsyncBody(), client = AsyncClient(limits: limits)
        try await body.write(text("z").span.bytes)
        let response = try await client.open(address(server.port), Self.uploading(.http2, body))
        #expect(response.status.code == 413)
        var failure: AsyncBody.Failure?, writtenCount = 0
        let piece = [UInt8](repeating: 0x7A, count: byteCount)
        do throws(AsyncBody.Failure) {
            for _ in 0..<count {
                try await body.write(piece.span.bytes)
                writtenCount += 1
            }
        } catch { failure = error }
        // (Nobody tells it: over HTTP/2 the server may still say that it wants no more, by a reset, and until then it's sent.)
        #expect(failure == nil && writtenCount == count, "\(writtenCount) \(String(describing: failure))")
        body.finish()
        let rest = await Self.read(response.body)
        #expect(rest.text.utf8.count == window && rest.failure == nil, "\(rest.text.utf8.count) \(String(describing: rest.failure))")
    }

    // MARK: Bodies whose request isn't made

    /// How a request ends before anything is made of it.
    enum Unmade: CaseIterable { case cancelledFirst, cancelledInLine, refused }

    /// A request that ends before it has a transfer: whoever writes its body mustn't wait for ever.
    @Test(arguments: Unmade.allCases) func writerHearsOfARequestThatIsNotMade(_ unmade: Unmade) async throws {
        let gates = Gates(), server = try ScriptedServer(gates: gates), url = try address(server.port)
        server.start([[.readRequest, .open(1), .wait(2), .send(answer("a"))]])
        defer { gates.openAll() }
        var limits = AsyncClientLimits()
        limits.maximumCount = 1
        let body = AsyncBody(capacity: 1000), client = AsyncClient(limits: limits)
        let writer = Task(executorPreference: OwnThreads.executor) { () async -> AsyncBody.Failure? in
            let piece = [UInt8](repeating: 0x7A, count: 100_000)
            do throws(AsyncBody.Failure) { while true { try await body.write(piece.span.bytes) } } catch { return error }
        }
        var options = Self.uploading(.http1, body)
        switch unmade {
        case .cancelledFirst:
            let task = Self.start { [options] () throws(TransferError) in
                withUnsafeCurrentTask { $0?.cancel() }
                _ = try await client.response(to: url, options)
            }
            #expect(await task.value == .cancelled)
        case .cancelledInLine:
            let first = Self.start { () throws(TransferError) in _ = try await client.response(to: url) }
            await Self.wait(for: 1, gates)
            let second = Self.start { [options] () throws(TransferError) in _ = try await client.response(to: url, options) }
            second.cancel()
            #expect(await second.value == .cancelled)
            #expect(await writer.value == .notWanted)
            gates.open(2)
            #expect(await first.value == nil)
        case .refused:
            options.request.acceptsTransferCompression = true
            #expect(await Self.failure { () throws(TransferError) in _ = try await client.open(url, options) } == .badArgument)
        }
        #expect(await writer.value == .notWanted)
    }

    /// A kept connection that the server closes as the next request comes: nothing was taken of its body yet, so it goes again on another.
    @Test func bodyNotYetWrittenOnAKeptConnection() async throws {
        let gates = Gates(), server = try ScriptedServer(gates: gates), url = try address(server.port)
        server.start([[.readRequest, .send(answer("a")), .readHead, .reset], [.readHead, .open(1), .readBody, .send(answer("b"))]])
        defer { gates.openAll() }
        let client = AsyncClient(), body = AsyncBody()
        _ = try await client.response(to: url)
        let options = Self.uploading(.http1, body)
        let task = Self.start { () throws(TransferError) in _ = try await client.response(to: url, options) }
        await Self.wait(for: 1, gates)
        try await body.write(text("late").span.bytes)
        body.finish()
        #expect(await task.value == nil)
    }

    // MARK: Places

    /// Two idle connections to a host that may have one (one of them didn't count while nobody read its body): both make room for one of another kind.
    @Test func idleConnectionsMakeRoom() async throws {
        let size = 4 << 20, server = try ScriptedServer(), url = try address(server.port)
        server.start([
            [.readRequest, .send(answer(String(repeating: "a", count: size)))], [.readRequest, .send(answer("b"))],
            [.readHead, .send(HTTP2Script.settings), .readStream(1), .send(HTTP2Script.head(1) + HTTP2Script.data(1, "c"))],
        ])
        var limits = AsyncClientLimits()
        (limits.maximumConnectionsPerHost, limits.bodyBufferSize) = (1, 64 << 10)
        let client = AsyncClient(limits: limits), first = try await client.open(url)
        #expect(try await client.response(to: url).body == text("b"))
        let read = await Self.read(first.body)
        #expect(read.text.utf8.count == size && read.failure == nil)
        #expect(try await client.response(to: url, requesting(.http2)).body == text("c"))
    }

    // MARK: Codings

    private static func gzip(_ body: String) -> [UInt8] {
        let body = Array(body.utf8), count = body.count
        let crc = ~body.reduce(UInt32.max) { crc, byte in (0..<8).reduce(crc ^ UInt32(byte)) { value, _ in value >> 1 ^ (value & 1 == 0 ? 0 : 0xEDB8_8320) } }
        let sizes = [UInt8(count & 255), UInt8(count >> 8)]
        let stored = [1] + sizes + sizes.map { ~$0 } + body
        return [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3] + stored + [crc, UInt32(count)].flatMap { value in (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    }

    /// Several members, none, and what isn't one: read as it comes, or whole, in one piece or a byte at a time, it's the same body or the same error.
    @Test(arguments: ["members", "empty first", "empty last", "junk", "cut", "nothing"], [false, true]) func gzipMembers(_ kind: String, isTrickled: Bool) async throws {
        let bytes: [UInt8] = switch kind {
        case "members": Self.gzip("one ") + Self.gzip("two")
        case "empty first": Self.gzip("") + Self.gzip("two")
        case "empty last": Self.gzip("one ") + Self.gzip("")
        case "junk": Self.gzip("one ") + text("junk")
        case "cut": Self.gzip("one ") + Self.gzip("two").dropLast(3)
        default: []
        }
        let head = text("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: \(bytes.count)\r\n\r\n")
        let server = try ScriptedServer(), url = try address(server.port), step: Step = isTrickled ? .sendInPieces(head + bytes, 1) : .send(head + bytes)
        server.start([[.readRequest, step, .readRequest, step], [.readRequest, step]])
        var options = TransferOptions()
        options.request.acceptsCompression = true
        let client = AsyncClient()
        var whole: [UInt8]?
        let failure = await Self.failure { () throws(TransferError) in whole = try await client.response(to: url, options).body }
        let read = try await Self.read(client.open(url, options).body)
        #expect(read.failure == failure, "\(String(describing: read)) \(String(describing: failure))")
        #expect(failure != nil || whole == text(read.text), "\(read.text)")
        #expect((kind == "junk" || kind == "cut") == (failure != nil))
        if kind == "members" { #expect(read.text == "one two") }
    }
}
