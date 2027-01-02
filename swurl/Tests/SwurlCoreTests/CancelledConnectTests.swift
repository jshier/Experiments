import Bytes
import BytesQUICTestSupport
import BytesSockets
import BytesTesting
import BytesTestSupport
import Darwin
import HTTPBytes
import SwurlCore
import Testing

/// Connections given up while they're made: thread and socket go then, not when the time for connecting is up.
@Suite struct CancelledConnectTests {
    /// A UDP socket of the loopback interface that hears and never answers.
    private struct SilentServer: ~Copyable {
        let descriptor: Int32, port: UInt16

        init() throws {
            let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
            self.descriptor = descriptor
            var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
            // Unsafe: the address is passed as the general one. Safe: with its own size.
            let result = withUnsafeMutablePointer(to: &address) {
                unsafe UnsafeMutableRawPointer($0).withMemoryRebound(to: sockaddr.self, capacity: 1) { unsafe bind(descriptor, $0, length) == 0 ? getsockname(descriptor, $0, &length) : -1 }
            }
            try #require(result == 0)
            port = UInt16(bigEndian: address.sin_port)
        }

        deinit { close(descriptor) }

        /// Waits for a first datagram.
        ///
        /// - Returns: The port it came from.
        func hearFirst() -> UInt16 {
            var peer = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size), byte: UInt8 = 0
            withUnsafeMutablePointer(to: &peer) {
                // Unsafe: as above.
                _ = unsafe UnsafeMutableRawPointer($0).withMemoryRebound(to: sockaddr.self, capacity: 1) { unsafe recvfrom(descriptor, &byte, 1, 0, $0, &length) }
            }
            return UInt16(bigEndian: peer.sin_port)
        }
    }

    /// Whether nobody has the port: then it can be had.
    private static func isFree(_ port: UInt16) -> Bool {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(descriptor) }
        return SocketAddress.loopback(v6: false, port: port).bind(descriptor)
    }

    /// QUIC's handshake with a server that says nothing. (Its time is 30 s, this test's is less.)
    @Test(.ownThreads(timeLimit: .seconds(10)), arguments: [true, false]) func `by a task, over QUIC`(isWebTransport: Bool) async throws {
        let server = try SilentServer(), port = server.port
        let connecting = Task(executorPreference: OwnThreads.executor) {
            if isWebTransport {
                _ = try await AsyncWebTransport.connect(to: "https://127.0.0.1:\(port)/")
            } else {
                var options = WebSocketClientOptions()
                options.context = ConnectionContext()
                options.offersHTTP3 = true
                _ = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(port)/", options)
            }
        }
        let peer = server.hearFirst()
        connecting.cancel()
        await #expect(throws: (any Error).self) { try await connecting.value }
        while !Self.isFree(peer) {
            try Task.checkCancellation()
            await Task.yield()
        }
    }

    /// Whoever's time is up is told so, whatever the connection waited for then: TCP, a proxy, TLS, or the server's answer. (Its time may be up earlier in a run than in
    /// another, and says the same.)
    @Test(.ownThreads(timeLimit: .seconds(20)), arguments: ["ws", "wss"], [false, true]) func `out of time`(scheme: String, hasProxy: Bool) throws {
        let server = try LoopbackServer(), url = "\(scheme)://127.0.0.1:\(server.port)/"
        server.start { descriptor, _ in WebSocketScript.hearAll(from: descriptor) }
        var options = WebSocketClientOptions()
        options.context = ConnectionContext()
        if hasProxy {
            var proxies = ProxySettings()
            proxies.plain = try ProxyOptions(url: HTTPURL(parsing: Array("http://127.0.0.1:\(server.port)".utf8).span.bytes))
            proxies.secure = proxies.plain
            options.transfer.proxies = proxies
        }
        for deadline in [WebSocketScript.past, .in(.milliseconds(20))] {
            #expect { _ = try WebSocketClient(url, options, until: deadline) } throws: { if case .timedOut = $0 as? WebSocketFailure { true } else { false } }
        }
        // The options' own time for it.
        options.transfer.connection.connectTimeout = .milliseconds(20)
        #expect { _ = try WebSocketClient(url, options) } throws: { if case .timedOut = $0 as? WebSocketFailure { true } else { false } }
        server.stop()
    }

    @Test(.ownThreads(timeLimit: .seconds(20))) func `out of time, over QUIC`() throws {
        let server = try SilentServer(), url = "https://127.0.0.1:\(server.port)/"
        for deadline in [WebSocketScript.past, .in(.milliseconds(20))] {
            #expect { _ = try WebTransportClient.connect(to: url, until: deadline) } throws: { if case .timedOut = $0 as? WebTransportFailure { true } else { false } }
        }
    }

    /// TCP to an address that doesn't answer (a listener whose queue is full), and one aborted before it began.
    @Test(.ownThreads(timeLimit: .seconds(5)), arguments: [true, false]) func `by another thread, over TCP`(isFull: Bool) async throws {
        let server = try LoopbackServer(), port = server.port, abort = HandshakeAbort()
        var fillers: [Int32] = []
        defer { for filler in fillers { close(filler) } }
        if isFull {
            // Until one has to wait. (The system connects the others at once; the 20 ms pass once.)
            while fillers.count < 2_000 {
                let filler = socket(AF_INET, SOCK_STREAM, 0)
                SocketOptions.setNonblocking(filler, true)
                fillers.append(filler)
                _ = SocketAddress.loopback(v6: false, port: port).connect(filler)
                if waitUntilReady(filler, for: Int16(POLLOUT), .in(.milliseconds(20))) == 0 { break }
            }
        } else { abort.abort() }
        let (ends, end) = AsyncStream.makeStream(of: Bool.self)
        LoopbackServer.detach {
            do throws(WebSocketFailure) {
                _ = try WebSocketClient("ws://127.0.0.1:\(port)/", WebSocketClientOptions(), by: Client(), until: .none, abort: abort)
                end.yield(false)
            } catch {
                let wasCancelled = if case .cancelled = error { true } else { false }
                end.yield(wasCancelled)
            }
        }
        abort.abort()
        for await wasCancelled in ends.prefix(1) { #expect(wasCancelled) }
        server.stop()
    }

    /// A server that shakes hands and never says what its HTTP/3 allows: the wait ends with the task.
    @Test(.ownThreads(timeLimit: .seconds(10))) func `by a task, without SETTINGS`() async throws {
        let (requests, request) = AsyncStream.makeStream(of: Void.self)
        let server = try ScriptedQUICServer([[.call { request.yield() }]])
        let port = server.port
        var options = WebTransportClientOptions()
        options.context = ConnectionContext()
        options.transfer.tls.verifies = false
        let connecting = Task(executorPreference: OwnThreads.executor) { [options] in _ = try await AsyncWebTransport.connect(to: "https://127.0.0.1:\(port)/", options) }
        for await _ in requests.prefix(1) {}
        connecting.cancel()
        await #expect(throws: (any Error).self) { try await connecting.value }
        _ = server.stop()
    }

    /// TLS' handshake with a server that says nothing, after TCP was faster than QUIC; and the same of the one that's asked for the address.
    @Test(.ownThreads(timeLimit: .seconds(20)), arguments: [true, false]) func `by a task, over TLS`(asksForName: Bool) async throws {
        let (hellos, hello) = AsyncStream.makeStream(of: Void.self), (ends, end) = AsyncStream.makeStream(of: Void.self)
        let server = try LoopbackServer()
        server.start { descriptor, _ in
            guard WebSocketScript.hear(1, from: descriptor) != nil else { return }
            hello.yield()
            WebSocketScript.hearAll(from: descriptor)
            end.yield()
        }
        var options = WebSocketClientOptions()
        options.context = ConnectionContext()
        options.transfer.tls.verifies = false
        options.offersHTTP3 = !asksForName
        if asksForName {
            let text = Array("https://127.0.0.1:\(server.port)/dns-query".utf8)
            options.transfer.connection.nameService = try NameServiceOptions(url: HTTPURL(parsing: text.span.bytes, defaultScheme: nil))
        }
        let url = asksForName ? "ws://somewhere.example/" : "wss://127.0.0.1:\(server.port)/"
        let connecting = Task(executorPreference: OwnThreads.executor) { [options] in _ = try await AsyncWebSocket.connect(to: url, options) }
        for await _ in hellos.prefix(1) {}
        connecting.cancel()
        await #expect(throws: (any Error).self) { try await connecting.value }
        for await _ in ends.prefix(1) {}
        server.stop()
    }

    /// One that has been silent takes no memory to see whether there's something to do.
    @Test(.ownThreads(timeLimit: .seconds(10))) func `at rest`() throws {
        let server = try WebTransportTests.server([WebTransportTests.accepts, .waitForDelivery])
        var options = WebTransportClientOptions()
        options.context = ConnectionContext()
        options.transfer.tls.verifies = false
        do {
            var session = try WebTransportClient.connect(to: "https://127.0.0.1:\(server.port)/", options, until: .in(.seconds(9)))
            var isAtRest = false
            // (An acknowledgement may still have to go.)
            for _ in 0..<3 where !isAtRest { isAtRest = session.restsAfterTurn() }
            #expect(isAtRest && session.receivedCapacity == 0)
        }
        _ = server.stop()
    }

    /// What a read took is acknowledged though the client isn't called again.
    @Test(.ownThreads(timeLimit: .seconds(10))) func `the last acknowledgement`() async throws {
        let (deliveries, delivery) = AsyncStream.makeStream(of: Void.self)
        let steps: [ScriptedQUICServer.Step] = [WebTransportTests.accepts, .send([0x40, 0x54, 0] + [UInt8](repeating: 7, count: 40_000), on: 7, isFinal: true), .waitForDelivery, .call { delivery.yield() }]
        let server = try WebTransportTests.server(steps, sendsAgain: false)
        var options = WebTransportClientOptions()
        options.context = ConnectionContext()
        options.transfer.tls.verifies = false
        var session = try WebTransportClient.connect(to: "https://127.0.0.1:\(server.port)/", options, until: .in(.seconds(9)))
        session.acknowledgesEveryEnd = true
        var count = 0, stream: WebTransportStreamID?
        while stream.map({ !session.isOver($0) }) ?? true {
            let event = try session.next(until: .in(.seconds(9)))
            if case let .readable(id) = event {
                stream = id
                while case let taken = session.read(from: id, { $0.byteCount }), taken > 0 { count += taken }
            }
        }
        #expect(count == 40_000)
        for await _ in deliveries.prefix(1) {}
        withExtendedLifetime(session) {}
        _ = server.stop()
    }
}
