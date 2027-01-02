import Bytes
import BytesQUICTestSupport
import BytesSockets
import BytesTesting
import BytesTestSupport
import Foundation
import HTTPBytes
import SwurlCore
import Synchronization
import Testing
import WebSocket
import WebSocketDeflate

/// WebSockets as streams of HTTP/3 (RFC 9220), with a scripted server.
@Suite struct HTTP3WebSocketTests {
    private typealias Step = ScriptedQUICServer.Step

    /// The control stream, with the setting that allows extended CONNECT, or without.
    private static func settings(allows: Bool = true) -> Step { .send([0] + WebTransportTests.frame(4, allows ? [8, 1] : []), on: 3, isFinal: false) }
    private static let accepts = Step.send(WebTransportTests.frame(1, [0, 0, 0xD9]), on: 0, isFinal: false)
    /// 403, from QPACK's static table (68).
    private static let refuses = Step.send(WebTransportTests.frame(1, [0, 0, 0xFF, 5]), on: 0, isFinal: true)
    private static func data(_ bytes: [UInt8], isFinal: Bool = false) -> Step { .send(WebTransportTests.frame(0, bytes), on: 0, isFinal: isFinal) }

    private static var options: WebSocketClientOptions {
        var options = WebSocketClientOptions()
        options.context = ConnectionContext()
        options.transfer.tls.verifies = false
        options.offersHTTP3 = true
        // (On a busy machine QUIC may take longer than TCP waits for it, and have a port whose number is another test's server's over TCP.)
        options.transfer.connection.happyEyeballsDelay = .seconds(3600)
        return options
    }

    private static var soon: Deadline { Deadline(after: 20_000_000_000, from: now()) }

    /// A message in several of HTTP/3's frames, one in two of the WebSocket's; the Close and its answer; what the server heard.
    @Test(.timeLimit(.minutes(1))) func messages() throws {
        let server = try ScriptedQUICServer([[
            Self.settings(), .waitForRequest, Self.accepts, Self.data([0x81, 5, 0x68, 0x65]), Self.data([]), Self.data([0x6C, 0x6C, 0x6F, 0x02, 1, 7]), Self.data([0x80, 1, 8]),
            Self.data([0x88, 2, 3, 0xE8]),
        ]])
        do {
            var socket = try WebSocketClient("wss://127.0.0.1:\(server.port)/chat?room=1", Self.options, until: Self.soon)
            try socket.send("hello", until: Self.soon)
            var received: [[UInt8]] = []
            while try socket.receive(until: Self.soon, { received.append([UInt8](copying: $0.bytes)) }) {}
            #expect(received == [Array("hello".utf8), [7, 8]])
            #expect(socket.closeCode == .normal)
        }
        let connection = try #require(server.stop().first)
        #expect(connection.violations.isEmpty && connection.closeCode == 0x100)
        // The request, then a frame of DATA for the message (a header of 6 bytes, masked) and one for the Close.
        let stream = try #require(connection.streams[0]?.received)
        #expect(stream.first == 1 && stream.suffix(10).starts(with: [0, 8, 0x88, 0x82]))
        #expect(stream.dropLast(10).suffix(13).starts(with: [0, 11, 0x81, 0x85]))
    }

    /// Refused; reset by the server; ended without a Close; the connection closed; or no WebSockets there, and no server by TCP either.
    @Test(.timeLimit(.minutes(1))) func ends() throws {
        do {
            let server = try ScriptedQUICServer([[Self.settings(), .waitForRequest, Self.refuses]])
            #expect { _ = try WebSocketClient("wss://127.0.0.1:\(server.port)/", Self.options, until: Self.soon).closeCode } throws: {
                if case let .refused(refusal) = $0 as? WebSocketFailure { refusal.status.code == 403 } else { false }
            }
            _ = server.stop()
        }
        for (index, steps) in [
            [Self.data([0x81, 1, 0x61]), .waitForStream(0), .waitForDelivery, .reset(on: 0, code: 0x10C, reliableSize: nil)],
            [Self.data([0x81, 1, 0x61], isFinal: true)],
            [Self.data([0x81, 1, 0x61]), .waitForDelivery, .close(code: 0)],
        ].enumerated() {
            let server = try ScriptedQUICServer([[Self.settings(), .waitForRequest, Self.accepts] + steps])
            var socket = try WebSocketClient("wss://127.0.0.1:\(server.port)/", Self.options, until: Self.soon), count = 0, isCut = false
            do throws(WebSocketFailure) { while try socket.receive(until: Self.soon, { count += $0.bytes.byteCount }) {} } catch { if case .cut = error { isCut = true } }
            #expect(isCut && count == 1, "script \(index)")
            // (A server that only says that it has nothing more to say may still listen.)
            if index != 1 { #expect(throws: WebSocketFailure.self) { try socket.send("more", until: Self.soon) } }
            _ = server.stop()
        }
        let server = try ScriptedQUICServer([[Self.settings(allows: false)]])
        #expect { _ = try WebSocketClient("wss://127.0.0.1:\(server.port)/", Self.options, until: Self.soon).closeCode } throws: {
            if case .transfer = $0 as? WebSocketFailure { true } else { false }
        }
        _ = server.stop()
    }

    /// Tasks: one waits while another sends; a server that ends the connection ends the wait.
    @Test(.ownThreads(timeLimit: .seconds(30))) func tasks() async throws {
        let server = try ScriptedQUICServer([[
            Self.settings(), .waitForRequest, Self.accepts, .waitForDelivery, .waitForStream(0), Self.data([0x81, 1, 0x61]), .waitForDelivery, Self.data([0x81, 1, 0x62]), .waitForDelivery,
            .close(code: 0),
        ]])
        let socket = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(server.port)/", Self.options, until: Self.soon)
        async let first = socket.receive(until: Self.soon), second = socket.receive(until: Self.soon)
        try await socket.send("hello")
        let texts = try await [first?.text, second?.text]
        #expect(Set(texts) == ["a", "b"])
        await #expect(throws: WebSocketFailure.self) { _ = try await socket.receive(until: Self.soon) }
        await socket.close()
        _ = server.stop()
    }

    /// A server that's gone, its port with it, while nobody waits for anything: the shared thread finds out, by the refusal of what this end says next, and has nothing more to do.
    /// Whoever asks then is told.
    @Test(.ownThreads(timeLimit: .seconds(30))) func refused() async throws {
        let server = try ScriptedQUICServer([[Self.settings(), .waitForRequest, Self.accepts, .waitForDelivery]])
        let socket = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(server.port)/", Self.options, until: Self.soon)
        _ = server.stop()
        // (Refused at the first, or found out by the second.)
        for _ in 0..<2 { try? await socket.send("anybody there?") }
        // (Other WebSockets' whole lives on the same thread, until this one has had its first turn, and one more: time enough for thousands.)
        var hasTurned = false
        while true {
            let wasTurned = hasTurned, other = try ScriptedQUICServer([[Self.settings(), .waitForRequest, Self.accepts, .waitForStream(0), Self.data([0x88, 0])]])
            let second = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(other.port)/", Self.options, until: Self.soon)
            #expect(try await second.receive(until: Self.soon) == nil)
            _ = other.stop()
            hasTurned = socket.tickCount > 0
            if wasTurned { break }
        }
        #expect(socket.tickCount < 20, "\(socket.tickCount) turns")
        await #expect(throws: WebSocketFailure.self) { _ = try await socket.receive(until: Self.soon) }
    }

    // MARK: Ends, and what comes before them

    /// A STREAM frame as it is, on the request's stream: a script's `.close` and `.stop` would go out before the data of the same turn.
    private static func stream(_ bytes: [UInt8], at offset: Int = 0, isFinal: Bool = false) -> [UInt8] { [isFinal ? 0x0F : 0x0E, 0, UInt8(offset), UInt8(bytes.count)] + bytes }
    /// CONNECTION_CLOSE with H3_NO_ERROR.
    private static let closes: [UInt8] = [0x1D, 0x41, 0, 0]
    /// After the answer's 5 bytes: "a", and the Close.
    private static let lastWords = stream(WebTransportTests.frame(0, [0x81, 1, 0x61, 0x88, 2, 3, 0xE8]), at: 5, isFinal: true)

    private static func drain(_ socket: inout WebSocketClient) throws(WebSocketFailure) -> [Int] {
        var sizes: [Int] = []
        while try socket.receive(until: soon, { sizes.append($0.bytes.byteCount) }) {}
        return sizes
    }

    /// What the server says right before the connection's end is received, and so is its reason, from one packet or two.
    @Test(.ownThreads(timeLimit: .seconds(60))) func lastWordsBeforeTheEnd() async throws {
        for steps in [[Step.frames(Self.lastWords + Self.closes)], [.frames(Self.lastWords), .frames(Self.closes)]] {
            let opening: [Step] = [Self.settings(), .waitForRequest, Self.accepts, .waitForDelivery], script = opening + steps, server = try ScriptedQUICServer([script, script])
            do {
                var socket = try WebSocketClient("wss://127.0.0.1:\(server.port)/", Self.options, until: Self.soon)
                #expect(try Self.drain(&socket) == [1])
                #expect(socket.closeCode == .normal)
            }
            let socket = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(server.port)/", Self.options, until: Self.soon)
            #expect(try await socket.receive(until: Self.soon)?.text == "a")
            #expect(try await socket.receive(until: Self.soon) == nil)
            #expect(socket.closeCode == .normal)
            _ = server.stop()
        }
    }

    /// The same of an answer that refuses.
    @Test(.timeLimit(.minutes(1))) func refusalBeforeTheEnd() throws {
        let refusal = Self.stream(WebTransportTests.frame(1, [0, 0, 0xFF, 5]), isFinal: true), server = try ScriptedQUICServer([[Self.settings(), .waitForRequest, .frames(refusal + Self.closes)]])
        #expect { _ = try WebSocketClient("wss://127.0.0.1:\(server.port)/", Self.options, until: Self.soon).closeCode } throws: {
            if case let .refused(refusal) = $0 as? WebSocketFailure { refusal.status.code == 403 } else { false }
        }
        _ = server.stop()
    }

    /// A server that takes no more (STOP_SENDING), whatever was under way, and goes on talking: sending fails, receiving doesn't, for what has to be answered either.
    @Test(.ownThreads(timeLimit: .seconds(60))) func stopped() async throws {
        var options = ScriptedQUICServer.Options()
        options.streamWindow = 20_000
        let script: [Step] = [
            Self.settings(), .waitForRequest, Self.accepts, .waitForDelivery, .waitForStream(0), .stop(on: 0, code: 0x100), .waitForDelivery,
            // (A ping, whose pong nobody will hear.)
            Self.data([0x89, 0]), .waitForDelivery, Self.data([0x81, 1, 0x61]), Self.data([0x88, 2, 3, 0xE8]),
        ]
        let server = try ScriptedQUICServer([script, script], options: options), large = [UInt8](repeating: 1, count: 4_000_000)
        do {
            var socket = try WebSocketClient("wss://127.0.0.1:\(server.port)/", Self.options, until: Self.soon)
            #expect(throws: WebSocketFailure.self) { try socket.send(large.span.bytes, as: .binary, until: Self.soon) }
            #expect(try Self.drain(&socket) == [1])
            #expect(socket.closeCode == .normal)
            #expect(throws: WebSocketFailure.self) { try socket.send("more", until: Self.soon) }
        }
        let socket = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(server.port)/", Self.options, until: Self.soon)
        // (It waits for the window, which never opens, and is told.)
        await #expect(throws: WebSocketFailure.self) { try await socket.send(large.span.bytes, as: .binary, until: Self.soon) }
        #expect(try await socket.receive(until: Self.soon)?.text == "a")
        #expect(try await socket.receive(until: Self.soon) == nil)
        #expect(socket.closeCode == .normal)
        _ = server.stop()
    }

    /// Whoever sends waits for the window, and holds as much as a message may be: the rest is still there when the server has ended the connection.
    @Test(.ownThreads(timeLimit: .seconds(60))) func heldBeforeTheEnd() async throws {
        var options = Self.options, serverOptions = ScriptedQUICServer.Options()
        options.socket.maximumMessageByteCount = 1_000
        serverOptions.streamWindow = 20_000
        let message = [0x82, 126, 3, 0x84] + [UInt8](repeating: 9, count: 900), isOver = Mutex(false)
        var script: [Step] = [Self.settings(), .waitForRequest, Self.accepts, .waitForDelivery, .waitForStream(0)]
        for _ in 0..<6 { script += [Self.data(message), .waitForDelivery] }
        script += [.close(code: 0), .call { isOver.withLock { $0 = true } }]
        let server = try ScriptedQUICServer([script], options: serverOptions)
        let socket = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(server.port)/", options, until: Self.soon)
        // (Four megabytes: until the connection's end tells it.)
        await #expect(throws: WebSocketFailure.self) { try await socket.send([UInt8](repeating: 1, count: 4_000_000).span.bytes, as: .binary, until: Self.soon) }
        #expect(isOver.withLock { $0 })
        var count = 0
        do throws(WebSocketFailure) { while try await socket.receive(until: Self.soon, { $0.bytes.byteCount }) == 900 { count += 1 } } catch {
            guard case .cut = error else { throw error }
        }
        #expect(count == 6)
        _ = server.stop()
    }

    /// One that has been silent gives its datagrams' memory back, and is left alone then: looking whether there's something to send or to receive takes none.
    @Test(.ownThreads(timeLimit: .seconds(30))) func `at rest`() throws {
        let server = try ScriptedQUICServer([[Self.settings(), .waitForRequest, Self.accepts, Self.data([0x81, 1, 0x61]), .waitForDelivery]])
        do {
            var socket = try WebSocketClient("wss://127.0.0.1:\(server.port)/", Self.options, until: Self.soon)
            #expect(try socket.receive(until: Self.soon) { _ in })
            // (An acknowledgement may still have to go.)
            #expect((0..<3).contains { _ in socket.restsAfterTurn() })
        }
        _ = server.stop()
    }

    /// The server hears that its message came, though nobody receives: neither before the first, nor while the one who has it is busy.
    @Test(.ownThreads(timeLimit: .seconds(60)), arguments: [false, true]) func acknowledgedWhileNobodyReceives(receivesOne: Bool) async throws {
        let (delivered, continuation) = AsyncStream.makeStream(of: UInt64.self)
        let server = try ScriptedQUICServer([[
            Self.settings(), .waitForRequest, Self.accepts, .waitForDelivery, Self.data([0x81, 1, 0x61]), .call { continuation.yield(now()) }, .waitForDelivery, .call {
                continuation.yield(now())
                continuation.finish()
            },
        ]])
        let socket = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(server.port)/", Self.options, until: Self.soon)
        if receivesOne { #expect(try await socket.receive(until: Self.soon)?.text == "a") }
        var times: [UInt64] = []
        for await time in delivered { times.append(time) }
        // (Without, it's when the connection says that it's still there, after 15 seconds. All sockets share one thread, which has much to do while all tests run.)
        try #require(times.count == 2)
        #expect(times[1] - times[0] < 14_000_000_000)
        #expect(socket.tickCount < 20)
        _ = server.stop()
    }

    /// A connection that's given up while the server has yet to answer, by shutting its socket down: that's an error, not a socket to be asked for ever.
    @Test(.ownThreads(timeLimit: .seconds(60))) func abortedHandshake() async throws {
        let (requested, continuation) = AsyncStream.makeStream(of: Void.self), abort = HandshakeAbort()
        let server = try ScriptedQUICServer([[Self.settings(), .waitForRequest, .waitForDelivery, .call { continuation.finish() }]]), url = "wss://127.0.0.1:\(server.port)/"
        let connecting = Task(executorPreference: OwnThreads.executor) { () -> UInt64 in
            #expect(throws: WebSocketFailure.self) { _ = try WebSocketClient(url, Self.options, by: Client(), until: .none, abort: abort).closeCode }
            return now()
        }
        for await _ in requested {}
        let start = now()
        abort.abort()
        // (Without, it's the idle timeout: 30 seconds, all of them spent asking.)
        #expect(await connecting.value - start < 5_000_000_000)
        _ = server.stop()
    }
}

private let http3WebSocketPort = ProcessInfo.processInfo.environment["SWURL_HTTP3_WEBSOCKET_PORT"]

/// The same with hyperium's `h3` (`WebSocketComparison/HTTP3`), on a port of `SWURL_HTTP3_WEBSOCKET_PORT`.
@Suite(.enabled(if: http3WebSocketPort != nil, "no server of WebSockets over HTTP/3 (SWURL_HTTP3_WEBSOCKET_PORT)")) struct HTTP3WebSocketPeerTests {
    private static let port = http3WebSocketPort
    private static let sizes = [0, 1, 125, 126, 1_000, 65_535, 65_536, 3_000_000] + [Int](repeating: 16_000, count: 200)
    private static var options: WebSocketClientOptions {
        var options = WebSocketClientOptions()
        options.context = ConnectionContext()
        options.transfer.tls.verifies = false
        options.offersHTTP3 = true
        return options
    }

    @Test(.timeLimit(.minutes(1))) func blocking() throws {
        var socket = try WebSocketClient("wss://127.0.0.1:\(#require(Self.port))/echo", Self.options)
        // (All go out before any is received: more than either end has room for, but for what's received meanwhile.)
        for size in Self.sizes { try socket.send(SampleBytes.random(size, seed: 5).span.bytes, as: .binary, flushes: size != 16_000) }
        for size in Self.sizes {
            var isSame = false
            _ = try socket.receive { isSame = [UInt8](copying: $0.bytes) == SampleBytes.random(size, seed: 5) }
            #expect(isSame, "\(size) bytes")
        }
        socket.close()
    }

    @Test(.ownThreads(timeLimit: .seconds(60))) func tasks() async throws {
        let port = try #require(Self.port), socket = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(port)/echo", Self.options)
        async let sending: Void = {
            for size in Self.sizes { try await socket.send(SampleBytes.random(size, seed: 6).span.bytes, as: .binary) }
        }()
        for size in Self.sizes { #expect(try await socket.receive()?.bytes == SampleBytes.random(size, seed: 6), "\(size) bytes") }
        try await sending
        await socket.close()
        #expect(socket.closeCode == .normal)
        await #expect { _ = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(port)/refuse", Self.options) } throws: {
            if case let .refused(refusal) = $0 as? WebSocketFailure { refusal.status.code == 403 } else { false }
        }
        let reset = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(port)/reset", Self.options)
        try await reset.send("hello")
        await #expect(throws: WebSocketFailure.self) { while try await reset.receive() != nil {} }
    }

    /// Nobody receives: what's sent arrives nonetheless, though there's more than the network takes at once, and the answers wait.
    @Test(.ownThreads(timeLimit: .seconds(60))) func sendingAlone() async throws {
        let socket = try await AsyncWebSocket.connect(to: "wss://127.0.0.1:\(#require(Self.port))/echo", Self.options), message = SampleBytes.random(100_000, seed: 9)
        for _ in 0..<100 { try await socket.send(message.span.bytes, as: .binary) }
        for _ in 0..<100 { #expect(try await socket.receive()?.bytes == message) }
        await socket.close()
    }
}
