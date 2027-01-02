import Bytes
import BytesQUICTestSupport
import BytesSockets
import BytesTesting
import Darwin
import HTTPBytes
import SwurlCore
import Synchronization
import Testing

/// TCP faster than QUIC, on one port: whether that's kept in mind.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct SlowQUICTests {
    /// The test's own sockets for both, which it answers from, or not.
    private final class Port: Sendable {
        let number: UInt16, listener: Int32, datagrams: Int32

        init() throws {
            while true {
                let datagrams = try #require(Descriptors.openSocket(AF_INET, SOCK_DGRAM)), listener = try #require(Descriptors.openSocket(AF_INET, SOCK_STREAM))
                try #require(SocketAddress.loopback(v6: false, port: 0).bind(datagrams))
                let number = UInt16(SocketAddress.described(datagrams, peer: false).port)
                if SocketAddress.loopback(v6: false, port: number).bind(listener), listen(listener, 4) == 0 {
                    // swiftformat:disable:next redundantSelf
                    (self.number, self.listener, self.datagrams) = (number, listener, datagrams)
                    return
                }
                // (Another test has that port.)
                close(listener)
                close(datagrams)
            }
        }

        /// TCP's connection, with the first of TLS read: it has won, then.
        func accept() async -> Int32 {
            let descriptor = Darwin.accept(listener, nil, nil)
            var bytes: [UInt8] = [0, 0, 0, 0, 0]
            _ = recv(descriptor, &bytes, 5, MSG_WAITALL)
            return descriptor
        }

        /// Asks a server what the client asked, and gives the client the first of its answer.
        func relayFirstAnswer(of server: ScriptedQUICServer) async throws {
            let other = try #require(Descriptors.openSocket(AF_INET, SOCK_DGRAM))
            defer { close(other) }
            try #require(SocketAddress.loopback(v6: false, port: server.port).connect(other))
            var bytes = [UInt8](repeating: 0, count: 65535), client = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
            while true {
                var entries = [datagrams, other].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
                poll(&entries, 2, -1)
                // Unsafe: an IPv4 address seen as any family's. Safe: the calls are told its size, and it outlives them.
                try withUnsafeMutablePointer(to: &client) { address in
                    try unsafe address.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                        if entries[0].revents != 0 {
                            let count = unsafe recvfrom(datagrams, &bytes, bytes.count, 0, address, &length)
                            try #require(send(other, bytes, count, 0) == count)
                        } else if entries[1].revents != 0 {
                            let count = recv(other, &bytes, bytes.count, 0)
                            try #require(unsafe sendto(datagrams, bytes, count, 0, address, length) == count)
                        }
                    }
                }
                if entries[0].revents == 0, entries[1].revents != 0 { return }
            }
        }
    }

    /// Passes on what comes on `descriptor`, and the answers, until either side ends.
    private static func pass(_ descriptor: Int32, to port: UInt16) async {
        guard let other = Descriptors.openSocket(AF_INET, SOCK_STREAM) else { return }
        defer { for descriptor in [descriptor, other] { close(descriptor) } }
        guard SocketAddress.loopback(v6: false, port: port).connect(other) else { return }
        var entries = [descriptor, other].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }, bytes = [UInt8](repeating: 0, count: 65536)
        while true {
            poll(&entries, 2, -1)
            for index in 0..<2 where entries[index].revents != 0 {
                let count = recv(entries[index].fd, &bytes, bytes.count, 0)
                guard count > 0, SocketCalls.send(bytes.span.bytes.extracting(first: count), to: entries[1 - index].fd) == count else { return }
            }
        }
    }

    private static func request(_ client: AsyncClient, _ port: UInt16, after delay: Duration = .zero) throws -> Task<Response?, Never> {
        var options = TransferOptions()
        options.http3 = .preferred
        options.tls.verifies = false
        // (How long TCP waits.)
        options.connection.happyEyeballsDelay = delay
        let url = try HTTPURL(parsing: Array("https://127.0.0.1:\(port)/".utf8).span.bytes)
        return Task.immediate(executorPreference: OwnThreads.executor) { [options] in try? await client.response(to: url, options) }
    }

    /// The first time TCP has its wait (here none); from then on it doesn't, though it were an hour. After five minutes it has again, and at once when all is forgotten.
    @Test(.enabled(if: TLSServer.programs != nil, "needs node and openssl")) func remembered() async throws {
        let time = Mutex<UInt64>(1 << 40), context = ConnectionContext(keepsSecrets: true, sessionTime: { time.withLock { $0 } }, keptSocketPatience: .max)
        let port = try Port(), server = try TLSServer("http"), securePort = server.port
        func ask(after delay: Duration) async throws {
            // (Each time a new connection.)
            let answer = try Self.request(AsyncClient(context: context), port.number, after: delay), descriptor = Darwin.accept(port.listener, nil, nil)
            let passing = Task(executorPreference: OwnThreads.executor) { await Self.pass(descriptor, to: securePort) }
            #expect(await answer.value?.body == [0x61])
            await passing.value
        }
        #expect(context.blockedCount == 0)
        try await ask(after: .zero)
        #expect(context.blockedCount == 1)
        try await ask(after: .seconds(3600))
        #expect(context.blockedCount == 1)
        time.withLock { $0 += 299_000_000_000 }
        #expect(context.blockedCount == 1)
        time.withLock { $0 += 1_000_000_000 }
        #expect(context.blockedCount == 0)
        try await ask(after: .zero)
        #expect(context.blockedCount == 1)
        // Later QUIC is all there is, and answers: that it was silent is forgotten.
        for descriptor in [port.listener, port.datagrams] { close(descriptor) }
        // (Bound, and not listened to: TCP is refused, and the port can't become another test's server, which might say nothing for ever.)
        let refusing = try #require(Descriptors.openSocket(AF_INET, SOCK_STREAM))
        defer { close(refusing) }
        SocketOptions.set(refusing, SOL_SOCKET, SO_REUSEADDR, true)
        try #require(SocketAddress.loopback(v6: false, port: port.number).bind(refusing))
        let answers: [ScriptedQUICServer.Step] = [.send([0, 4, 0], on: 3, isFinal: false), .waitForStreamEnd(0), .send([1, 3, 0, 0, 0xC0 | 25, 0, 1, 0x62], on: 0, isFinal: true)]
        let front = try QUICFront(ScriptedQUICServer([answers]), on: port.number)
        let response = try await Self.request(AsyncClient(context: context), port.number).value
        #expect(response?.body == [0x62] && context.blockedCount == 0)
        withExtendedLifetime((front, server)) {}
    }

    /// TCP wins, and QUIC's first word comes while TLS is on its way: it's slow, not blocked.
    @Test(.enabled(if: TLSServer.programs != nil, "needs node and openssl")) func slowButThere() async throws {
        let port = try Port(), context = ConnectionContext(), server = try ScriptedQUICServer([[]]), secureServer = try TLSServer("http"), securePort = secureServer.port
        let answer = try Self.request(AsyncClient(context: context), port.number), descriptor = Darwin.accept(port.listener, nil, nil)
        try await port.relayFirstAnswer(of: server)
        let passing = Task(executorPreference: OwnThreads.executor) { await Self.pass(descriptor, to: securePort) }
        #expect(await answer.value?.body == [0x61] && context.blockedCount == 0)
        await passing.value
        for descriptor in [port.listener, port.datagrams] { close(descriptor) }
        _ = server.stop()
        withExtendedLifetime(secureServer) {}
    }

    /// TLS doesn't come up over TCP either: the caller gives up, or the server does. Nothing is known of QUIC, which had hardly any time.
    @Test(arguments: [false, true]) func secondHalfFails(isCancelled: Bool) async throws {
        let port = try Port(), context = ConnectionContext(), answer = try Self.request(AsyncClient(context: context), port.number), descriptor = await port.accept()
        if isCancelled { answer.cancel() } else { shutdown(descriptor, SHUT_WR) }
        #expect(await answer.value == nil)
        // (Its connection is closed once all is done with.)
        var bytes = [UInt8](repeating: 0, count: 4096)
        while recv(descriptor, &bytes, bytes.count, 0) > 0 {}
        #expect(context.blockedCount == 0)
        for descriptor in [port.listener, port.datagrams, descriptor] { close(descriptor) }
    }
}
