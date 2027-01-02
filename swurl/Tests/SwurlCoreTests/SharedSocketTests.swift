import Bytes
import BytesQUICTestSupport
import BytesSockets
import BytesTesting
import BytesTestSupport
import Darwin
import HTTPBytes
import SwurlCore
import Synchronization
import Testing

/// Several QUIC connections at the same time on one socket, for threads, tasks, and loops.
@Suite struct SharedSocketTests {
    private typealias Step = ScriptedQUICServer.Step

    private final class Clock: Sendable {
        private let nanoseconds = Atomic(UInt64(1) << 40)
        var time: UInt64 { nanoseconds.load(ordering: .relaxed) }
        func advance(_ count: UInt64) { nanoseconds.add(count, ordering: .relaxed) }
    }

    private static let echoes: [Step] = [WebTransportTests.accepts, .echo(skipping: 3)]

    /// One that waits for a server on a socket it has used for as long as it takes: on a busy machine the 150 ms it has otherwise pass, and another connection is made beside it.
    private static func context() -> ConnectionContext { ConnectionContext(keepsSecrets: true, keptSocketPatience: .max) }

    private static func front(connectionCount: Int, then steps: [Step] = echoes) throws -> QUICFront {
        var options = ScriptedQUICServer.Options()
        options.takesDatagrams = true
        options.unidirectionalStreamCount = 100
        return try QUICFront(ScriptedQUICServer([[Step]](repeating: [WebTransportTests.settings, .waitForRequest] + steps, count: connectionCount), options: options))
    }

    private static func options(_ context: ConnectionContext, _ use: DatagramSocketUse) -> WebTransportClientOptions {
        var options = WebTransportClientOptions()
        options.context = context
        options.transfer.tls.verifies = false
        options.transfer.connection.datagramSockets = use
        return options
    }

    private static func connect(_ port: UInt16, _ context: ConnectionContext, _ use: DatagramSocketUse) throws -> WebTransportClient {
        let session = try WebTransportClient.connect(to: "https://127.0.0.1:\(port)/", options(context, use), until: .in(.seconds(30)))
        let isUsed = session.socketUse == use
        #expect(isUsed)
        return session
    }

    private static func connectAsync(_ port: UInt16, _ context: ConnectionContext, _ use: DatagramSocketUse) async throws -> AsyncWebTransport {
        try await AsyncWebTransport.connect(to: "https://127.0.0.1:\(port)/", options(context, use))
    }

    /// (With a sanitizer less of it: a minute is for what hangs.)
    private static func message(_ byteCount: Int, seed: UInt64) -> [UInt8] { SampleBytes.random(isSanitizedBuild ? byteCount / 5 : byteCount, seed: seed) }

    /// Whether what's written comes back, and nothing else.
    private static func echoes(_ byteCount: Int, seed: UInt64, _ session: inout WebTransportClient) throws -> Bool {
        let message = message(byteCount, seed: seed), opened = try session.openStream()
        let stream = try #require(opened)
        var rest = message[...], received: [UInt8] = []
        while !session.isOver(stream) {
            if !rest.isEmpty { rest = rest.dropFirst(session.write(rest.span.bytes, to: stream, isLast: true)) }
            _ = try session.next(until: .in(.seconds(30)))
            while session.read(from: stream, { bytes in
                received.append(copying: bytes)
                return bytes.byteCount
            }) > 0 {}
        }
        return received == message
    }

    private static func expectEchoes(_ byteCount: Int, seed: UInt64, _ session: inout WebTransportClient, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let isRight = try echoes(byteCount, seed: seed, &session)
        #expect(isRight, sourceLocation: sourceLocation)
    }

    private static func echoes(_ byteCount: Int, seed: UInt64, _ session: AsyncWebTransport) async throws -> Bool {
        let message = message(byteCount, seed: seed), stream = try await session.openStream()
        async let received = stream.readToEnd()
        try await stream.write(message.span.bytes, isLast: true)
        return try await received == message
    }

    /// One thread has several, and goes from one to the next.
    @Test(.timeLimit(.minutes(1)), arguments: [DatagramSocketUse.sharedPerServer, .sharedByAll]) func oneThread(use: DatagramSocketUse) throws {
        let front = try Self.front(connectionCount: 3), context = Self.context()
        do {
            var one = try Self.connect(front.port, context, use)
            try Self.expectEchoes(100, seed: 1, &one)
            var two = try Self.connect(front.port, context, use), three = try Self.connect(front.port, context, use)
            for round in 0..<3 as Range<UInt64> {
                try Self.expectEchoes(50_000, seed: round, &one)
                try Self.expectEchoes(50_000, seed: 10 + round, &two)
                try Self.expectEchoes(50_000, seed: 20 + round, &three)
            }
            #expect(context.sharedSocketCount == 1)
            // Back to one, which reads by itself again.
            two.close()
            _ = consume two
            three.close()
            _ = consume three
            try Self.expectEchoes(200_000, seed: 30, &one)
            one.close()
        }
        #expect(front.clientPorts.count == 3 && Set(front.clientPorts).count == 1)
        let seen = front.stop()
        #expect(seen.count == 3 && seen.allSatisfy { $0.closeCode == 0x100 && $0.violations.isEmpty })
        context.removeAll()
        #expect(context.sharedSocketCount == 0 && OpenSockets.descriptors(SOCK_DGRAM, peerPort: front.port).isEmpty)
    }

    /// Threads and tasks at the same time, each with a connection.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [DatagramSocketUse.sharedPerServer, .sharedByAll]) func threadsAndTasks(use: DatagramSocketUse) async throws {
        let count = 24, front = try Self.front(connectionCount: count), port = front.port, context = Self.context()
        // (All are there until the last is done.)
        let sessions = Mutex<[AsyncWebTransport]>([])
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for index in 0..<count {
                group.addTask(executorPreference: OwnThreads.executor) {
                    guard index % 3 == 0 else {
                        let session = try await Self.connectAsync(port, context, use)
                        sessions.withLock { $0.append(session) }
                        return try await Self.echoes(30_000 + index, seed: UInt64(index), session)
                    }
                    var session = try Self.connect(port, context, use)
                    defer { session.close() }
                    return try Self.echoes(30_000 + index, seed: UInt64(index), &session)
                }
            }
            for try await isRight in group { #expect(isRight) }
        }
        #expect(front.clientPorts.count == count && Set(front.clientPorts).count == 1 && context.sharedSocketCount == 1)
        for session in sessions.withLock(\.self) {
            await session.close()
        }
        sessions.withLock { $0 = [] }
        #expect(front.stop().allSatisfy { $0.violations.isEmpty })
    }

    /// One after another they have the same socket, until nobody has had it for five seconds.
    @Test(.timeLimit(.minutes(1)), arguments: [DatagramSocketUse.sharedPerServer, .sharedByAll]) func fiveSeconds(use: DatagramSocketUse) throws {
        let front = try Self.front(connectionCount: 4), clock = Clock(), context = ConnectionContext(keepsSecrets: true, sessionTime: { clock.time })
        func visit() throws {
            var session = try Self.connect(front.port, context, use)
            try Self.expectEchoes(10, seed: 1, &session)
            session.close()
        }
        try visit()
        clock.advance(4_999_999_999)
        try visit()
        clock.advance(5_000_000_000)
        try visit()
        #expect(!context.makesRoom(after: ECONNREFUSED) && context.sharedSocketCount == 1)
        #expect(context.makesRoom(after: EMFILE) && context.sharedSocketCount == 0)
        try visit()
        let ports = front.clientPorts
        #expect(ports.count == 4 && ports[0] == ports[1] && Set(ports).count == 3)
    }

    /// Two servers have one socket, or one each.
    @Test(.timeLimit(.minutes(1))) func twoServers() throws {
        let fronts = try (0..<2).map { _ in try Self.front(connectionCount: 2) }, context = Self.context()
        for (use, count) in [(DatagramSocketUse.sharedByAll, 1), (.sharedPerServer, 3)] {
            var one = try Self.connect(fronts[0].port, context, use), other = try Self.connect(fronts[1].port, context, use)
            try Self.expectEchoes(40_000, seed: 1, &one)
            try Self.expectEchoes(40_000, seed: 2, &other)
            #expect(context.sharedSocketCount == count)
            one.close()
            other.close()
        }
        let ports = fronts.map(\.clientPorts)
        #expect(ports[0][0] == ports[1][0] && ports[0][1] != ports[1][1])
    }

    /// Who proves who they are, has a chosen end, or asks otherwise isn't on others' sockets.
    @Test(.timeLimit(.minutes(1))) func otherConnections() throws {
        let front = try Self.front(connectionCount: 4), context = Self.context()
        let first = try Self.connect(front.port, context, .sharedPerServer)
        var options = Self.options(context, .sharedPerServer), end = LocalEnd()
        options.transfer.connection.trafficClass = 0x20
        let second = try WebTransportClient.connect(to: "https://127.0.0.1:\(front.port)/", options)
        let isEnd = end.setInterface(Array("host!127.0.0.1".utf8))
        #expect(isEnd)
        options.transfer.connection.localEnd = end
        let third = try WebTransportClient.connect(to: "https://127.0.0.1:\(front.port)/", options)
        let uses = (second.socketUse, third.socketUse)
        #expect(uses == (.sharedPerServer, .own) && context.sharedSocketCount == 2 && Set(front.clientPorts).count == 3)
        withExtendedLifetime(context) {}
        _ = consume first
        _ = consume second
        _ = consume third
    }

    /// One that's cancelled while it's made says nothing to the others.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [DatagramSocketUse.sharedPerServer, .sharedByAll]) func cancelled(use: DatagramSocketUse) async throws {
        let (heard, hear) = AsyncStream.makeStream(of: Void.self), context = Self.context(), good = try Self.front(connectionCount: 1)
        var serverOptions = ScriptedQUICServer.Options()
        serverOptions.takesDatagrams = true
        let script: [[Step]] = [[WebTransportTests.settings, .waitForRequest] + Self.echoes, [WebTransportTests.settings, .waitForRequest, .call { hear.finish() }]]
        let front = try QUICFront(ScriptedQUICServer(script, options: serverOptions)), port = front.port
        let session = try await Self.connectAsync(port, context, use), other = try await Self.connectAsync(good.port, context, use)
        let connecting = Task(executorPreference: OwnThreads.executor) { _ = try await Self.connectAsync(port, context, use) }
        for await _ in heard {}
        connecting.cancel()
        await #expect(throws: (any Error).self) { try await connecting.value }
        #expect(try await Self.echoes(20_000, seed: 1, session))
        #expect(try await Self.echoes(20_000, seed: 2, other))
        await session.close()
        await other.close()
    }

    /// Whoever doesn't look at its connection keeps nobody waiting.
    @Test(.timeLimit(.minutes(1))) func lazyNeighbour() throws {
        let datagrams = (0..<200).map { Step.datagram([0] + [UInt8](repeating: UInt8($0), count: 1000)) }
        var options = ScriptedQUICServer.Options()
        options.takesDatagrams = true
        let script: [[Step]] = [[WebTransportTests.settings, .waitForRequest, WebTransportTests.accepts, .waitForDatagrams(1)] + datagrams, [WebTransportTests.settings, .waitForRequest] + Self.echoes]
        let front = try QUICFront(ScriptedQUICServer(script, options: options)), context = Self.context()
        var lazy = try Self.connect(front.port, context, .sharedPerServer), session = try Self.connect(front.port, context, .sharedPerServer)
        lazy.sendDatagram("go".utf8Span.span.bytes)
        try lazy.flush()
        try Self.expectEchoes(300_000, seed: 1, &session)
        // What came for it meanwhile is there.
        var count = 0
        while count < 100 {
            _ = try lazy.next(until: .in(.seconds(30)))
            while lazy.readDatagram({ _ in }) { count += 1 }
        }
    }

    /// The system says once that nobody's there: all of them hear it, however they wait.
    @Test(.ownThreads(timeLimit: .minutes(1))) func refused() async throws {
        let front = try Self.front(connectionCount: 3), context = Self.context()
        let one = try await Self.connectAsync(front.port, context, .sharedPerServer), two = try await Self.connectAsync(front.port, context, .sharedPerServer)
        var three = try Self.connect(front.port, context, .sharedPerServer)
        front.stop()
        // (Unless it's over already: an acknowledgement that one of them sent has been refused, too.)
        _ = try? await one.sendDatagram(Array("anybody?".utf8))
        _ = await one.waitUntilClosed()
        _ = await two.waitUntilClosed()
        var hasEnded = false
        do { while true { _ = try three.next(until: .in(.seconds(30))) } } catch { if case .timedOut = error { hasEnded = false } else { hasEnded = true } }
        #expect(hasEnded && one.failure != nil && two.failure != nil)
        // The next one has a new socket.
        let next = try Self.front(connectionCount: 1)
        #expect(throws: (any Error).self) { _ = try Self.connect(front.port, context, .sharedPerServer) }
        _ = try Self.connect(next.port, context, .sharedPerServer)
    }

    /// Requests of loops, each with connections of its own.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [DatagramSocketUse.sharedPerServer, .sharedByAll]) func loops(use: DatagramSocketUse) async throws {
        let answer = Step.send(WebTransportTests.frame(1, [0, 0, 0xD9]) + WebTransportTests.frame(0, [UInt8](repeating: 7, count: 100_000)), on: 0, isFinal: true)
        let front = try Self.front(connectionCount: 6, then: [.waitForRequestEnd, answer]), context = Self.context(), port = front.port
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<6 {
                group.addTask(executorPreference: OwnThreads.executor) {
                    // (On a busy machine a server may seem to have gone: then a client would try another connection.)
                    var limits = AsyncClientLimits()
                    limits.silence.shortestInterval = 3_600_000_000_000
                    let client = AsyncClient(context: context, limits: limits), url = try HTTPURL(parsing: Array("https://127.0.0.1:\(port)/".utf8).span.bytes)
                    var options = TransferOptions()
                    options.http3 = .only
                    options.tls.verifies = false
                    options.connection.datagramSockets = use
                    let response = try await client.response(to: url, options)
                    return response.status == .ok && response.body == [UInt8](repeating: 7, count: 100_000)
                }
            }
            for try await isRight in group { #expect(isRight) }
        }
        #expect(front.clientPorts.count == 6)
        #expect(Set(front.clientPorts).count == 1)
        #expect(context.sharedSocketCount == 1)
    }

    /// Requests of a command's client, one connection after another.
    @Test(.timeLimit(.minutes(1)), arguments: [DatagramSocketUse.sharedPerServer, .sharedByAll]) func requests(use: DatagramSocketUse) throws {
        let answer = Step.send(WebTransportTests.frame(1, [0, 0, 0xD9]), on: 0, isFinal: true)
        let front = try Self.front(connectionCount: 3, then: [.waitForRequestEnd, answer]), context = Self.context()
        var client = Client(context: context)
        for _ in 0..<3 {
            let response = try Firewalk.fetch("/", at: front.port, using: &client) { options in
                options.http3 = .only
                options.tls.verifies = false
                options.wantsAddresses = true
                options.connection.datagramSockets = use
            }
            #expect(response.status == 200 && response.info.remoteAddress == "127.0.0.1" && response.info.remotePort == Int(front.port))
            client.closeIdleConnections()
        }
        #expect(Set(front.clientPorts).count == 1 && front.clientPorts.count == 3)
    }
}
