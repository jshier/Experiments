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

/// A QUIC connection's socket is the next one's, if it ended well and that's asked for.
@Suite struct KeptSocketTests {
    private typealias Step = ScriptedQUICServer.Step

    private final class Clock: Sendable {
        private let nanoseconds = Atomic(UInt64(1) << 40)
        var time: UInt64 { nanoseconds.load(ordering: .relaxed) }
        func advance(_ count: UInt64) { nanoseconds.add(count, ordering: .relaxed) }
    }

    private static func front(connectionCount: Int = 2, _ options: QUICFront.Options = QUICFront.Options(), on port: UInt16 = 0, then steps: [Step] = [WebTransportTests.accepts]) throws -> QUICFront {
        var serverOptions = ScriptedQUICServer.Options()
        serverOptions.takesDatagrams = true
        serverOptions.unidirectionalStreamCount = 100
        return try QUICFront(ScriptedQUICServer([[Step]](repeating: [WebTransportTests.settings, .waitForRequest] + steps, count: connectionCount), options: serverOptions), on: port, options: options)
    }

    private static func options(_ context: ConnectionContext) -> WebTransportClientOptions {
        var options = WebTransportClientOptions()
        options.context = context
        options.transfer.tls.verifies = false
        options.transfer.connection.datagramSockets = .handedOn
        return options
    }

    private static func connect(_ port: UInt16, _ context: ConnectionContext, _ configure: (inout WebTransportClientOptions) -> Void = { _ in }) throws -> WebTransportClient {
        var options = options(context)
        configure(&options)
        return try WebTransportClient.connect(to: "https://127.0.0.1:\(port)/", options, until: .in(.seconds(20)))
    }

    /// A session that's closed as the last thing.
    private static func visit(_ front: QUICFront, _ context: ConnectionContext, _ configure: (inout WebTransportClientOptions) -> Void = { _ in }) throws {
        do {
            var session = try connect(front.port, context, configure)
            session.close()
        }
        settle(front)
    }

    /// This process's sockets that lead to a port.
    private static func sockets(to port: UInt16) -> [Int32] { OpenSockets.descriptors(SOCK_DGRAM, peerPort: port) }

    /// One whose connections wait for an answer for as long as it takes, on a kept socket too.
    private static func context(patience: UInt64 = .max, _ clock: Clock = Clock()) -> ConnectionContext {
        ConnectionContext(keepsSecrets: true, sessionTime: { clock.time }, keptSocketPatience: patience)
    }

    /// Has the kept sockets empty: a server may say something to a connection after its end, on a busy machine at least, and a socket that has something isn't used again.
    private static func settle(_ front: QUICFront) {
        front.hush()
        for descriptor in sockets(to: front.port) {
            front.sendMark(to: UInt16(SocketAddress.described(descriptor, peer: false).port))
            var buffer = [UInt8](repeating: 0, count: 65536)
            repeat { waitUntilReadable(descriptor) } while recv(descriptor, &buffer, buffer.count, 0) != 1
        }
    }

    private static func waitUntilReadable(_ descriptor: Int32) {
        var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        while poll(&entry, 1, -1) < 0, errno == EINTR {}
    }

    @Test(.timeLimit(.minutes(1))) func oneAfterAnother() throws {
        let front = try Self.front(connectionCount: 3), context = Self.context()
        for _ in 0..<2 {
            try Self.visit(front, context)
            #expect(context.socketCount == 1 && Self.sockets(to: front.port).count == 1)
        }
        // One that nobody closes is, when it goes.
        _ = try Self.connect(front.port, context)
        #expect(context.socketCount == 1)
        let ports = front.clientPorts, seen = front.stop()
        #expect(ports.count == 3 && Set(ports).count == 1)
        #expect(seen.count == 3 && seen.allSatisfy { !$0.request.isEmpty && $0.closeCode == 0x100 && $0.violations.isEmpty })
        context.removeAll()
        #expect(context.socketCount == 0 && Self.sockets(to: front.port).isEmpty)
    }

    /// Whoever has the context has the sockets.
    @Test(.timeLimit(.minutes(1))) func endOfContext() throws {
        let front = try Self.front()
        do {
            let context = Self.context()
            try Self.visit(front, context)
            #expect(Self.sockets(to: front.port).count == 1)
        }
        #expect(Self.sockets(to: front.port).isEmpty)
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func tasks() async throws {
        let front = try Self.front(connectionCount: 3, then: [WebTransportTests.accepts, .echo(skipping: 3)]), context = Self.context()
        for index in 0..<3 {
            let session = try await AsyncWebTransport.connect(to: "https://127.0.0.1:\(front.port)/", Self.options(context))
            let stream = try await session.openStream()
            try await stream.write([UInt8(index)].span.bytes, isLast: true)
            #expect(try await stream.readToEnd() == [UInt8(index)])
            await session.close()
            _ = consume session
            Self.settle(front)
        }
        #expect(Set(front.clientPorts).count == 1 && front.clientPorts.count == 3)
    }

    @Test(.timeLimit(.minutes(1))) func fiveSeconds() throws {
        let front = try Self.front(connectionCount: 3), clock = Clock(), context = Self.context(clock)
        try Self.visit(front, context)
        clock.advance(4_999_999_999)
        try Self.visit(front, context)
        clock.advance(5_000_000_000)
        try Self.visit(front, context)
        let ports = front.clientPorts
        #expect(ports.count == 3 && ports[0] == ports[1] && ports[1] != ports[2])
        #expect(context.socketCount == 1 && Self.sockets(to: front.port).count == 1)
    }

    /// What isn't the same connection's in all that counts has a socket of its own.
    @Test(.timeLimit(.minutes(1))) func otherConnections() throws {
        let front = try Self.front(connectionCount: 9), context = Self.context()
        try Self.visit(front, context)
        try Self.visit(front, ConnectionContext())
        try Self.visit(front, context) { $0.transfer.connection.trafficClass = 0x20 }
        #expect(context.socketCount == 2)
        try Self.visit(front, context) { $0.transfer.tls.minimumVersion = .tls1_3 }
        #expect(context.socketCount == 3)
        // (Not to be linked by sessions is something else, but it's another way to ask.)
        try Self.visit(front, context) { $0.transfer.tls.keepsSessions = false }
        #expect(context.socketCount == 4)
        // Those who want their own, or have a chosen end, leave none, and take none.
        try Self.visit(front, context) { $0.transfer.connection.datagramSockets = .own }
        var end = LocalEnd()
        let isEnd = end.setInterface(Array("host!127.0.0.1".utf8))
        #expect(isEnd)
        try Self.visit(front, context) { $0.transfer.connection.localEnd = end }
        #expect(context.socketCount == 4)
        #expect(Set(front.clientPorts).count == 7 && front.clientPorts.count == 7)
        try Self.visit(front, context)
        #expect(front.clientPorts.last == front.clientPorts.first)
        try Self.visit(front, context) { $0.transfer.tls.keepsSessions = false }
        #expect(front.clientPorts.last == front.clientPorts[4])
    }

    /// Nobody has another's socket who hasn't asked for it, whether or not sessions are resumed.
    @Test(.timeLimit(.minutes(1))) func ownByDefault() throws {
        #expect(TransferOptions().connection.datagramSockets == .own)
        let front = try Self.front(), context = Self.context()
        for _ in 0..<2 {
            do {
                var session = try Self.connect(front.port, context) { $0.transfer.connection.datagramSockets = .own }
                #expect(session.socketUse == .own)
                session.close()
            }
            #expect(context.socketCount == 0 && Self.sockets(to: front.port).isEmpty)
        }
        #expect(Set(front.clientPorts).count == 2)
    }

    /// A loop's connection leaves its socket to the next one, which the loop's queue has forgotten by then.
    @Test(.ownThreads(timeLimit: .minutes(1))) func loops() async throws {
        let answer = Step.send(WebTransportTests.frame(1, [0, 0, 0xD9]), on: 0, isFinal: true)
        let front = try Self.front(connectionCount: 4, then: [.waitForRequestEnd, answer]), context = Self.context()
        var limits = AsyncClientLimits()
        limits.maximumIdleCount = 0
        let client = AsyncClient(context: context, limits: limits), url = try HTTPURL(parsing: Array("https://127.0.0.1:\(front.port)/".utf8).span.bytes)
        var options = TransferOptions()
        options.http3 = .only
        options.tls.verifies = false
        for use in [DatagramSocketUse.handedOn, .handedOn, .handedOn, .own] {
            options.connection.datagramSockets = use
            #expect(try await client.response(to: url, options).status == .ok)
            #expect(context.socketCount == 1)
            Self.settle(front)
        }
        let ports = front.clientPorts
        #expect(ports.count == 4 && Set(ports[..<3]).count == 1 && ports[3] != ports[0])
    }

    @Test(.timeLimit(.minutes(1))) func fourAtMost() throws {
        let front = try Self.front(connectionCount: 6), context = Self.context()
        func visit(_ depth: Int) throws {
            guard depth > 0 else { return }
            var session = try Self.connect(front.port, context)
            try visit(depth - 1)
            session.close()
        }
        try visit(6)
        #expect(Set(front.clientPorts).count == 6)
        #expect(context.socketCount == 4 && Self.sockets(to: front.port).count == 4)
        // All go when the process has no room for another.
        #expect(!context.makesRoom(after: ECONNREFUSED) && context.socketCount == 4)
        #expect(context.makesRoom(after: EMFILE) && !context.makesRoom(after: EMFILE))
        #expect(Self.sockets(to: front.port).isEmpty)
    }

    /// A server may close the connection itself: once it's told that the session is over, whatever it says, or because it's done, too.
    @Test(.timeLimit(.minutes(1))) func closedByServer() throws {
        let front = try Self.front(connectionCount: 1, then: [WebTransportTests.accepts, .waitForStreamEnd(0), .close(code: 2)]), context = Self.context()
        try Self.visit(front, context)
        #expect(context.socketCount == 1)
        try Self.end(then: [WebTransportTests.accepts, .waitForDatagrams(1), .close(code: 0)], keeps: 1)
    }

    /// A session whose server ends it.
    private static func end(then steps: [Step], keeps count: Int) throws {
        let front = try front(connectionCount: 1, then: steps), context = Self.context()
        do {
            var session = try connect(front.port, context)
            session.sendDatagram("over?".utf8Span.span.bytes)
            while true { _ = try session.next(until: .in(.seconds(20))) }
        } catch {}
        #expect(context.socketCount == count && sockets(to: front.port).count == count)
    }

    /// The server ended it for a reason, or refused the session.
    @Test(.timeLimit(.minutes(1))) func failures() throws {
        try Self.end(then: [WebTransportTests.accepts, .waitForDatagrams(1), .close(code: 2)], keeps: 0)
        try Self.end(then: [.close(code: 2)], keeps: 0)
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func cancelled() async throws {
        let (heard, hear) = AsyncStream.makeStream(of: Void.self), context = Self.context()
        let front = try Self.front(connectionCount: 1, then: [.call { hear.finish() }]), port = front.port
        let connecting = Task(executorPreference: OwnThreads.executor) { _ = try await AsyncWebTransport.connect(to: "https://127.0.0.1:\(port)/", Self.options(context)) }
        for await _ in heard {}
        connecting.cancel()
        await #expect(throws: (any Error).self) { try await connecting.value }
        // (Its thread may still be at it.)
        while !Self.sockets(to: port).isEmpty { await Task.yield() }
        #expect(context.socketCount == 0)
    }

    /// Everything the server said to the old connection comes again, before a word to the new one.
    @Test(.timeLimit(.minutes(1))) func oldDatagrams() throws {
        var options = QUICFront.Options()
        options.repeatsOld = true
        let front = try Self.front(options, then: [WebTransportTests.accepts, .echo(skipping: 3)]), context = Self.context()
        for index in 0..<2 {
            var session = try Self.connect(front.port, context)
            let message = SampleBytes.random(50_000, seed: UInt64(index)), opened = try session.openStream()
            let stream = try #require(opened)
            var rest = message[...], received: [UInt8] = []
            while !session.isOver(stream) {
                if !rest.isEmpty { rest = rest.dropFirst(session.write(rest.span.bytes, to: stream, isLast: true)) }
                _ = try session.next(until: .in(.seconds(20)))
                while session.read(from: stream, { bytes in
                    received.append(copying: bytes)
                    return bytes.byteCount
                }) > 0 {}
            }
            #expect(received == message)
            session.close()
            _ = consume session
            Self.settle(front)
        }
        #expect(Set(front.clientPorts).count == 1 && front.stop().count == 2)
    }

    /// A socket with something in it isn't used: the server may not know that the old connection is over.
    @Test(.timeLimit(.minutes(1))) func lateDatagram() throws {
        let front = try Self.front(), context = Self.context()
        try Self.visit(front, context)
        front.sendLate()
        let kept = try #require(Self.sockets(to: front.port).first)
        Self.waitUntilReadable(kept)
        try Self.visit(front, context)
        #expect(Set(front.clientPorts).count == 2)
        #expect(context.socketCount == 1 && Self.sockets(to: front.port).count == 1)
    }

    /// Nor one that was told that nobody's there, though somebody is again.
    @Test(.timeLimit(.minutes(1))) func refusal() throws {
        let first = try Self.front(connectionCount: 1), context = Self.context()
        try Self.visit(first, context)
        let kept = try #require(Self.sockets(to: first.port).first), oldPort = first.clientPorts
        first.stop(leavesPort: true)
        // (The kernel tells of it with the next receive.)
        var byte: UInt8 = 0
        #expect(send(kept, &byte, 1, 0) == 1)
        Self.waitUntilReadable(kept)
        let second = try Self.front(connectionCount: 1, on: first.port)
        try Self.visit(second, context)
        #expect(second.clientPorts.count == 1 && second.clientPorts != oldPort)
        #expect(context.socketCount == 1)
    }

    /// Whoever is on the way takes the port for the old connection's: another is tried beside it. (At once here: when is ``ProtocolRace``'s, by an invented clock.)
    @Test(.timeLimit(.minutes(1))) func silence() throws {
        var options = QUICFront.Options()
        options.ignoresUsedPorts = true
        let front = try Self.front(connectionCount: 3, options), context = Self.context(patience: 0)
        try Self.visit(front, context)
        try Self.visit(front, context)
        let ports = front.clientPorts
        #expect(ports.count == 3 && Set(ports).count == 2)
        // The silent one is gone, the other is kept.
        #expect(context.socketCount == 1 && Self.sockets(to: front.port).count == 1)
        #expect(front.stop().count == 2)
    }

    /// Nobody's there any more, on the kept socket nor a new one.
    @Test(.timeLimit(.minutes(1))) func serverGone() throws {
        let front = try Self.front(connectionCount: 1), context = Self.context()
        try Self.visit(front, context)
        front.stop()
        #expect(throws: (any Error).self) { try Self.visit(front, context) }
        #expect(context.socketCount == 0 && Self.sockets(to: front.port).isEmpty)
    }

    /// Requests on connections one after another.
    @Test(.timeLimit(.minutes(1))) func requests() throws {
        let answer = Step.send(WebTransportTests.frame(1, [0, 0, 0xD9]), on: 0, isFinal: true)
        let front = try Self.front(then: [.waitForRequestEnd, answer]), context = Self.context()
        var client = Client(context: context)
        for _ in 0..<2 {
            let response = try Firewalk.fetch("/", at: front.port, using: &client) { options in
                options.http3 = .only
                options.tls.verifies = false
                options.connection.datagramSockets = .handedOn
            }
            #expect(response.status == 200 && response.info.connectionCount == 1)
            client.closeIdleConnections()
            #expect(context.socketCount == 1)
            Self.settle(front)
        }
        #expect(Set(front.clientPorts).count == 1 && front.clientPorts.count == 2)
    }
}
