import Bytes
import BytesSockets
import BytesTesting
import BytesTestSupport
import Foundation
import HTTPBytes
import SwurlCore
import Testing
import WebSocket
import WebSocketDeflate

/// The WebSocket for tasks, against the loop.
@Suite struct AsyncWebSocketTests {
    private func connect(_ port: UInt16, _ options: WebSocketClientOptions = WebSocketClientOptions()) async throws -> AsyncWebSocket {
        try await AsyncWebSocket.connect(to: "ws://127.0.0.1:\(port)/", options)
    }

    @Test(.ownThreads(timeLimit: .seconds(30))) func messages() async throws {
        let server = try WebSocketTests.Server(), socket = try await connect(server.port)
        for size in [0, 1, 200, 65_536, 1 << 20, 5_000_000] {
            let message = SampleBytes.random(size, seed: UInt64(size))
            try await socket.send(message.span.bytes, as: .binary)
            #expect(try await socket.receive()?.bytes == message, "\(size) bytes")
        }
        try await socket.send("grüße")
        #expect(try await socket.receive { $0.bytes.byteCount } == 7)
        await socket.close()
        #expect(try await socket.receive() == nil && socket.closeCode == .normal)
        await #expect(throws: WebSocketFailure.self) { try await socket.send("late") }
        #expect(server.stop().count == 2)
    }

    /// One sends more than anybody takes, others too; one receives, as a sequence.
    @Test(.ownThreads(timeLimit: .seconds(30)), arguments: [nil, PerMessageDeflate()]) func manySenders(compression: PerMessageDeflate?) async throws {
        var options = WebSocketLoopOptions(), clientOptions = WebSocketClientOptions()
        options.pausingByteCount = 100_000
        options.compression = compression
        clientOptions.compression = compression
        let server = try WebSocketTests.Server(options), socket = try await connect(server.port, clientOptions)
        let count = 4 * 300
        try await withThrowingTaskGroup(of: Void.self) { group in
            for sender in 0..<4 {
                group.addTask {
                    let message = [UInt8](repeating: UInt8(sender), count: 20_000 + sender)
                    for _ in 0..<300 { try await socket.send(message.span.bytes, as: .binary) }
                }
            }
            var received = 0, isRight = true
            for try await message in socket {
                isRight = isRight && message.bytes.count == 20_000 + Int(message.bytes[0])
                received += 1
                if received == count { break }
            }
            #expect(isRight)
            try await group.waitForAll()
        }
        await socket.close()
        #expect(server.stop().count == 2)
    }

    /// The thread that all sockets share doesn't wait for a WebSocket that somebody has, whose closure may take its time with a message: all others wait for it. What it came for is done
    /// by whoever has the WebSocket, afterwards.
    @Test(.ownThreads(timeLimit: .seconds(60))) func heldByItsClosure() async throws {
        let server = try WebSocketTests.Server(), socket = try await connect(server.port)
        try await socket.send("hello")
        let (hasLeft, isDue) = try #require(try await socket.receive { _ in
            let left = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                socket.actOnTime()
                left.signal()
            }
            // (Without a failure it's there at once.)
            return (left.wait(timeout: .now() + 20) == .success, socket.hasDueCalls)
        })
        #expect(hasLeft)
        #expect(isDue)
        #expect(!socket.hasDueCalls)
        try await socket.send("still there")
        #expect(try await socket.receive()?.text == "still there")
        await socket.close()
        #expect(server.stop().count == 2)
    }

    /// Whoever waits is told of a cancellation, and of a deadline; the WebSocket goes on.
    @Test(.ownThreads(timeLimit: .seconds(30))) func cancellationAndDeadlines() async throws {
        let server = try WebSocketTests.Server(), socket = try await connect(server.port)
        let waiting = Task { try await socket.receive() }
        waiting.cancel()
        await #expect { _ = try await waiting.value } throws: { if case .cancelled = $0 as? WebSocketFailure { true } else { false } }
        await #expect { _ = try await socket.receive(until: Deadline(time: 1)) } throws: { if case .timedOut = $0 as? WebSocketFailure { true } else { false } }
        try await socket.send("still there")
        #expect(try await socket.receive()?.text == "still there")
        // One waits when the server closes.
        async let last = socket.receive()
        try await socket.send("close")
        #expect(try await last == nil && socket.closeCode == .goingAway && socket.closeReason == "asked")
        _ = server.stop()
    }

    @Test(.ownThreads(timeLimit: .seconds(30))) func failures() async throws {
        let server = try LoopbackServer()
        // It takes the request, and says nothing or, asked for `/end`, hangs up.
        let (requests, request) = AsyncStream<Void>.makeStream()
        server.start { descriptor, _ in
            var byte: UInt8 = 0, line: [UInt8] = []
            while unsafe recv(descriptor, &byte, 1, 0) > 0 {
                line.append(byte)
                if line == Array("GET /wait".utf8) { request.yield() }
                if line.starts(with: Array("GET /end".utf8)) { return }
            }
        }
        let port = server.port
        let connecting = Task { try await AsyncWebSocket.connect(to: "ws://127.0.0.1:\(port)/", until: Deadline(after: 2_000_000, from: now())) }
        await #expect(throws: WebSocketFailure.self) { _ = try await connecting.value }
        await #expect(throws: WebSocketFailure.self) { _ = try await AsyncWebSocket.connect(to: "ws://127.0.0.1:\(port)/end") }
        // Cancelled at once, and while it waits for the answer: then the connection has to end too, or the server's would never.
        for waits in [false, true] {
            let cancelled = Task { try await AsyncWebSocket.connect(to: "ws://127.0.0.1:\(port)/\(waits ? "wait" : "")") }
            if waits { for await _ in requests.prefix(1) {} }
            cancelled.cancel()
            await #expect { _ = try await cancelled.value } throws: { if case .cancelled = $0 as? WebSocketFailure { true } else { false } }
        }
        server.stop()
    }

    /// Cancelled while a server says nothing to TLS's first message: the connection ends then, not when the time for it is up, 5 minutes later.
    @Test(.ownThreads(timeLimit: .seconds(30))) func cancelledHandshake() async throws {
        let (hellos, hello) = AsyncStream.makeStream(of: Void.self), (ends, end) = AsyncStream.makeStream(of: Void.self), server = try LoopbackServer()
        server.start { descriptor, _ in
            guard WebSocketScript.hear(1, from: descriptor) != nil else { return }
            hello.yield()
            WebSocketScript.hearAll(from: descriptor)
            end.yield()
        }
        let port = server.port, connecting = Task { try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(port)/") }
        for await _ in hellos.prefix(1) {}
        connecting.cancel()
        await #expect { _ = try await connecting.value } throws: { if case .cancelled = $0 as? WebSocketFailure { true } else { false } }
        for await _ in ends.prefix(1) {}
        server.stop()
    }
}

/// `wss`, against Firewalk's own WebSockets.
@Suite(.enabled(if: Firewalk.isRunning && Firewalk.hasTLS, "Firewalk isn't running with TLS (mise run test starts it)")) struct SecureWebSocketTests {
    private static let port = ProcessInfo.processInfo.environment["SWURL_FIREWALK_TLS_PORT"] ?? ""
    private static var options: WebSocketClientOptions {
        var options = WebSocketClientOptions()
        options.context = ConnectionContext()
        options.transfer.tls.verifies = false
        return options
    }

    /// The largest is as large as a frame may be for Firewalk. All go out before any is received: more comes than there's room for, in TLS's records and out of them.
    private static let sizes = [0, 1, 1_000, 16_384] + [Int](repeating: 16_000, count: 200)

    @Test(.timeLimit(.minutes(1))) func blocking() throws {
        var socket = try WebSocketClient("wss://127.0.0.1:\(Self.port)/websocket/echo", Self.options)
        for size in Self.sizes { try socket.send(SampleBytes.random(size, seed: 5).span.bytes, as: .binary) }
        for size in Self.sizes {
            let message = SampleBytes.random(size, seed: 5)
            var isSame = false
            _ = try socket.receive { isSame = [UInt8](copying: $0.bytes) == message }
            #expect(isSame, "\(size) bytes")
        }
        socket.close()
    }

    @Test(.ownThreads(timeLimit: .seconds(30))) func tasks() async throws {
        let socket = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(Self.port)/websocket/echo", Self.options)
        async let sending: Void = {
            for size in Self.sizes { try await socket.send(SampleBytes.random(size, seed: 6).span.bytes, as: .binary) }
        }()
        for size in Self.sizes { #expect(try await socket.receive()?.bytes == SampleBytes.random(size, seed: 6), "\(size) bytes") }
        try await sending
        await socket.close()
    }

    /// After a while of silence nothing is left of the buffers, and they come back when they're needed; also those of a stream of HTTP/2.
    @Test(.ownThreads(timeLimit: .seconds(30)), arguments: [false, true]) func memoryAtRest(overHTTP2: Bool) async throws {
        guard let port = overHTTP2 ? Self.secondVersionPort : Self.port else { return }
        var options = Self.options
        options.offersHTTP2 = overHTTP2
        let socket = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(port)/websocket/echo", options)
        for size in [1, 100, 16_000, 5] {
            socket.rest(at: now() + 10_000_000_000)
            // (Right after the handshake a part of a ticket may be there, and stays.)
            if size > 1 { #expect(socket.messageCapacity == 0, "before \(size) bytes") }
            let message = SampleBytes.random(size, seed: 9)
            async let sending: Void = socket.send(message.span.bytes, as: .binary)
            #expect(try await socket.receive()?.bytes == message)
            try await sending
            #expect(socket.messageCapacity > 0)
        }
        await socket.close()
    }

    /// Batches that leave less room for their last record than it takes: what TLS keeps of it goes out too, without anything else being sent.
    @Test(.timeLimit(.minutes(1)), arguments: [1, 1_000, 1_920, 1_960, 2_000, 5_000, 16_000]) func lastRecord(byteCount: Int) throws {
        struct Sizes: WebSocketHandler {
            var received: [Int] = []
            mutating func didReceive(_ message: WebSocketMessage, from _: WebSocketID, _: inout WebSocketSet) { received.append(message.bytes.byteCount) }
        }
        // (With their headers of 8 bytes the first four are exactly four records' worth. All are queued before any is sent.)
        let sizes = [Int](repeating: 16_376, count: 4) + [byteCount], deadline = Deadline.in(.seconds(20))
        var loop = try WebSocketLoop(), handler = Sizes()
        let id = try loop.adopt(WebSocketClient("wss://127.0.0.1:\(Self.port)/websocket/echo", Self.options))
        for size in sizes { _ = loop.sockets.send(SampleBytes.random(size, seed: 8).span.bytes, as: .binary, to: id) }
        while handler.received.count < sizes.count, now() < deadline.time { _ = loop.turn(until: deadline, &handler) }
        #expect(handler.received == sizes)
    }

    /// As a stream of HTTP/2 (RFC 8441), through a Caddy that lets them be; and with one that doesn't, over HTTP/1.1 after all.
    @Test(.timeLimit(.minutes(1)), .enabled(if: SecureWebSocketTests.secondVersionPort != nil, "no Caddy with WebSockets over HTTP/2 (mise run test starts one, if there's a brew's)"))
    func overHTTP2() throws {
        var options = Self.options
        options.offersHTTP2 = true
        options.compression = PerMessageDeflate()
        for port in try [#require(Self.secondVersionPort), Self.port] {
            var socket = try WebSocketClient("wss://127.0.0.1:\(port)/websocket/echo", options)
            // (Only HTTP/1.1's answer has it.)
            #expect(socket.response.fields.firstIndex(of: .upgrade) == nil || port == Self.port)
            for size in Self.sizes { try socket.send(SampleBytes.random(size, seed: 7).span.bytes, as: .binary, flushes: size != 16_000) }
            for size in Self.sizes {
                var isSame = false
                _ = try socket.receive { isSame = [UInt8](copying: $0.bytes) == SampleBytes.random(size, seed: 7) }
                #expect(isSame, "\(size) bytes")
            }
            socket.close()
        }
        // (No refusal is looked for: Caddy 2.11 now and then never passes one on, to any client.)
    }

    static let secondVersionPort = ProcessInfo.processInfo.environment["SWURL_HTTP2_WEBSOCKET_PORT"]

    @Test(.timeLimit(.minutes(1))) func loop() throws {
        struct Counter: WebSocketHandler {
            var byteCount = 0, ends: [WebSocketEnd] = []
            mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet) {
                byteCount += message.bytes.byteCount
                if message.kind == .text { sockets.close(id) }
            }

            mutating func didClose(_: WebSocketID, _ end: WebSocketEnd, _: inout WebSocketSet) { ends.append(end) }
        }
        var loop = try WebSocketLoop(), counter = Counter(), total = 0
        for index in 0..<4 {
            let id = try loop.adopt(WebSocketClient("wss://127.0.0.1:\(Self.port)/websocket/echo", Self.options))
            for size in Self.sizes {
                loop.sockets.send(SampleBytes.random(size, seed: UInt64(index)).span.bytes, as: .binary, to: id)
                total += size
            }
            loop.sockets.send("done", to: id)
            total += 4
        }
        while loop.sockets.count > 0 { loop.turn(&counter) }
        #expect(counter.byteCount == total && counter.ends.count == 4)
    }
}
