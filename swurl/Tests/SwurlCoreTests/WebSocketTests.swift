import Bytes
import BytesSockets
import BytesTesting
import BytesTestSupport
import Darwin
import Dispatch
import HTTPBytes
import SwurlCore
import Synchronization
import Testing
import WebSocket
import WebSocketDeflate

/// The client and the loop against each other, and against a script of raw bytes, over loopback.
@Suite(.timeLimit(.minutes(1))) struct WebSocketTests {
    /// What a loop's handler saw, for the test's thread.
    final class Log: Sendable {
        let lines = Mutex<[String]>([])
        func note(_ line: String) { lines.withLock { $0.append(line) } }
        var all: [String] { lines.withLock { $0 } }
    }

    /// Sends everything back; a few words mean something else.
    struct Echo: WebSocketHandler {
        let log: Log

        mutating func answer(_ request: borrowing WebSocketUpgradeRequest) -> WebSocketAnswer {
            if request.target == Array("/refuse".utf8) { return .refuse() }
            if request.target == Array("/refuse/403".utf8) { return .refuse(HTTPStatus(code: 403)!) }
            if request.target == Array("/refuse/426".utf8) { return .refuse(.upgradeRequired) }
            return .accept(subprotocol: request.subprotocol(from: ["two", "one"]))
        }

        mutating func didOpen(_ id: WebSocketID, _ request: borrowing WebSocketUpgradeRequest, _ sockets: inout WebSocketSet) {
            log.note("open")
            if request.target != Array("/".utf8) { log.note(String(decoding: request.target, as: UTF8.self) + " " + request.subprotocols.joined(separator: ",")) }
            if sockets.count > 1 { sockets.send("welcome", to: id) }
        }

        mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet) {
            if message.kind == .text, message.bytes.byteCount < 32 {
                switch String(validUTF8PrefixOf: message.bytes) {
                case "close": return sockets.close(id, .goingAway, reason: "asked")
                case "all": return sockets.sendToAll(message.bytes, as: .text)
                case "ping":
                    sockets.sendPing("hm".utf8Span.span.bytes, to: id)
                    return
                default: break
                }
            }
            sockets.send(message.bytes, as: message.kind, to: id)
        }

        mutating func didReceivePong(_ payload: RawSpan, from id: WebSocketID, _ sockets: inout WebSocketSet) {
            log.note("pong \(String(validUTF8PrefixOf: payload))" + (sockets.roundTrip(for: id).map { $0 > .zero } ?? false ? "" : ", untimed"))
        }

        mutating func didClose(_: WebSocketID, _ end: WebSocketEnd, _: inout WebSocketSet) { log.note("\(end)") }
    }

    /// A server on a thread of its own.
    struct Server: ~Copyable {
        let port: UInt16, mailbox: WebSocketMailbox
        private let log = Log(), end = DispatchSemaphore(value: 0)

        init(_ options: WebSocketLoopOptions = WebSocketLoopOptions()) throws {
            var made = try WebSocketLoop(options)
            let port = try made.listen(on: .loopback(v6: false, port: 0))
            let mailbox = try WebSocketLoop.start(made, Echo(log: log)) { [end] loop, echo in
                var loop = loop, echo = echo
                // (The clients are gone, or on their way: what they said last is still to be read.)
                while loop.sockets.count > 0 { loop.turn(&echo) }
                end.signal()
            }
            // (At last: a structure that can't be copied can't be left half made.)
            (self.port, self.mailbox) = (port, mailbox)
        }

        /// Ends it once all clients are gone, and says what it saw.
        consuming func stop() -> [String] {
            mailbox.stop()
            end.wait()
            return log.all
        }
    }

    private func withServer(_ options: WebSocketLoopOptions = WebSocketLoopOptions(), _ body: (_ port: UInt16) throws -> Void) throws -> [String] {
        let server = try Server(options)
        do { try body(server.port) } catch {
            _ = server.stop()
            throw error
        }
        return server.stop()
    }

    private func connect(_ port: UInt16, _ path: String = "/", _ options: WebSocketClientOptions = WebSocketClientOptions()) throws(WebSocketFailure) -> WebSocketClient {
        try WebSocketClient("ws://127.0.0.1:\(port)\(path)", options, until: Deadline(after: 30_000_000_000, from: now()))
    }

    /// The next message, as a copy.
    private func next(_ socket: inout WebSocketClient) throws -> [UInt8]? {
        var message: [UInt8]?
        _ = try socket.receive(until: Deadline(after: 30_000_000_000, from: now())) { message = [UInt8](copying: $0.bytes) }
        return message
    }

    /// On its thread a loop goes on though nobody has its mailbox, and gives the handler back at its end; who's still there then is cut off.
    @Test(.timeLimit(.minutes(1))) func onItsOwnThread() throws {
        struct Counter: WebSocketHandler, ~Copyable {
            var count = 0

            mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet) {
                count += 1
                sockets.send(message.bytes, as: message.kind, to: id)
            }
        }
        let counted = Mutex<Int?>(nil), end = DispatchSemaphore(value: 0)
        var loop = try WebSocketLoop()
        let port = try loop.listen(on: .loopback(v6: false, port: 0)), mailbox = loop.mailbox
        try WebSocketLoop.start(loop, Counter()) { [end] _, counter in
            let count = counter.count
            counted.withLock { $0 = count }
            end.signal()
        }
        var socket = try connect(port)
        for text in ["a", "b"] {
            try socket.send(text)
            #expect(try socket.receive()?.text == text)
        }
        mailbox.stop()
        end.wait()
        #expect(counted.withLock { $0 } == 2)
        #expect(throws: WebSocketFailure.self) { _ = try socket.receive(until: Deadline(after: 30_000_000_000, from: now())) }
    }

    // MARK: - Client and server

    /// Programs started meanwhile don't get the sockets: not the client's, the listener, or what it accepted.
    @Test func socketsStayInTheProcess() throws {
        _ = try withServer { port in
            var socket = try connect(port)
            try socket.send("one")
            #expect(try socket.receive()?.text == "one")
            #expect(OpenSockets.closedOnExec(SOCK_STREAM, peerPort: port) == [true])
            #expect(OpenSockets.closedOnExec(SOCK_STREAM, localPort: port) == [true, true])
            try socket.send("close")
            #expect(try socket.receive() == nil)
        }
    }

    /// A client that answers what it's given, and sees how long the server takes to answer a ping.
    @Test func ownedMessagesAndRoundTrip() throws {
        _ = try withServer { port in
            var socket = try connect(port)
            try socket.send("one")
            let message = try #require(try socket.receive())
            #expect(message.text == "one" && message.kind == .text)
            try socket.send(message.bytes.span.bytes, as: message.kind)
            var text = ""
            #expect(try socket.receive { text = $0.text } && text == "one")
            #expect(Self.isMissing(socket.roundTrip))
            // (An answer to the first of them is none to the second.)
            try socket.sendPing("a".utf8Span.span.bytes)
            try socket.sendPing("b".utf8Span.span.bytes)
            #expect(Self.isMissing(socket.roundTrip))
            try socket.send("two")
            #expect(try socket.receive()?.text == "two")
            let roundTrip = socket.roundTrip
            #expect(try #require(roundTrip) > .zero)
            try socket.send("close")
            #expect(try socket.receive() == nil)
        }
    }

    // (`#expect` can't take a property of what can't be copied.)
    private static func isMissing(_ time: Duration?) -> Bool { time == nil }

    /// Failures say what's wrong, not what they're made of.
    @Test func descriptions() {
        #expect("\(WebSocketFailure.transfer(TransferError(.couldNotConnect, "Failed to connect to a", systemError: 61)))" == "Failed to connect to a")
        #expect("\(WebTransportFailure.closed(code: 7, message: "bye"))" == "The WebTransport session was closed with code 7: bye")
        #expect("\(AsyncWebTransport.StreamFailure.reset(code: nil))" == "The server gave the stream up")
        #expect("\(AsyncWebTransport.StreamFailure.session(.cut))" == "\(WebTransportFailure.cut)")
    }

    @Test func messagesOfEverySize() throws {
        let log = try withServer { port in
            var socket = try connect(port), random = SplitMix64(seed: 1)
            for size in [0, 1, 125, 126, 127, 16_383, 16_384, 65_535, 65_536, 262_143, 262_144, 262_145, 1 << 20, 5_000_000] {
                let message = [UInt8](unsafeUninitializedCapacity: size) { buffer, count in
                    for index in 0..<size { buffer[index] = UInt8(truncatingIfNeeded: random.next()) }
                    count = size
                }
                try socket.send(message.span.bytes, as: .binary)
                #expect(try next(&socket) == message, "\(size) bytes")
            }
            try socket.send("grüße")
            #expect(try next(&socket) == Array("grüße".utf8))
            socket.close()
        }
        #expect(log == ["open", "closed(Optional(WebSocket.WebSocketCloseCode(rawValue: 1000)))"])
    }

    /// Many at once, of mixed sizes, more than both ends' buffers hold: none waits for the other for ever.
    @Test func pipelined() throws {
        _ = try withServer { port in
            var socket = try connect(port), sizes: [Int] = [], random = SplitMix64(seed: 2)
            for index in 0..<2_000 {
                let size = index % 100 == 7 ? 300_000 : Int(random.next() % 3_000)
                sizes.append(size)
                try socket.send([UInt8](repeating: UInt8(truncatingIfNeeded: index), count: size).span.bytes, as: .binary, flushes: false)
            }
            for (index, size) in sizes.enumerated() {
                let message = try next(&socket)
                guard message?.count == size, message?.first ?? UInt8(truncatingIfNeeded: index) == UInt8(truncatingIfNeeded: index) else {
                    Issue.record("message \(index)")
                    return
                }
            }
        }
    }

    @Test(arguments: [PerMessageDeflate(), .withoutHistory]) func compressed(agreed: PerMessageDeflate) throws {
        var options = WebSocketLoopOptions(), clientOptions = WebSocketClientOptions()
        options.compression = agreed
        clientOptions.compression = PerMessageDeflate()
        _ = try withServer(options) { port in
            var socket = try connect(port, "/", clientOptions), plain = try connect(port)
            #expect(socket.response.extensions.count == 1 && plain.response.extensions.isEmpty)
            #expect(try next(&plain) == Array("welcome".utf8))
            for count in [1, 10, 100, 1_000, 30_000, 1] {
                let text = String(repeating: "some text \(count), ", count: count)
                try socket.send(text)
                #expect(try next(&socket) == Array(text.utf8))
                try plain.send(text)
                #expect(try next(&plain) == Array(text.utf8))
            }
            // A client in a loop, with what its compression remembers.
            struct Once: WebSocketHandler {
                var text = ""
                mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet) {
                    text = String(validUTF8PrefixOf: message.bytes)
                    sockets.close(id)
                }
            }
            var loop = try WebSocketLoop(), once = Once()
            let id = loop.adopt(socket), text = String(repeating: "some text 1000, ", count: 50)
            let isSent = loop.sockets.send(text, to: id)
            #expect(isSent)
            while loop.sockets.count > 0 { loop.turn(until: Deadline(after: 30_000_000_000, from: now()), &once) }
            #expect(once.text == text)
        }
    }

    @Test func subprotocolsAndRefusals() throws {
        let log = try withServer { port in
            var options = WebSocketClientOptions()
            options.context = ConnectionContext()
            options.subprotocols = ["one", "two"]
            let socket = try connect(port, "/chat?x=1", options)
            #expect(socket.response.subprotocol == "one")
            for (target, status) in [("/refuse", 400), ("/refuse/403", 403), ("/refuse/426", 426)] {
                #expect { _ = try connect(port, target) } throws: { error in
                    if case let .refused(refusal) = error as? WebSocketFailure { refusal.status.code == status } else { false }
                }
            }
        }
        // Only who was accepted opens, with what it asked for.
        #expect(log.filter { $0 == "open" || $0.hasPrefix("/") } == ["open", "/chat?x=1 one,two"])
    }

    @Test func closing() throws {
        let log = try withServer { port in
            var socket = try connect(port)
            try socket.send("close")
            #expect(try next(&socket) == nil)
            #expect(socket.closeCode == .goingAway && socket.closeReason == "asked")
            #expect(try next(&socket) == nil, "again")
            #expect(throws: WebSocketFailure.self) { try socket.send("more") }
        }
        #expect(log == ["open", "closed(Optional(WebSocket.WebSocketCloseCode(rawValue: 1001)))"])
    }

    @Test func pingsAndOthers() throws {
        let log = try withServer { port in
            var first = try connect(port), second = try connect(port)
            #expect(try next(&second) == Array("welcome".utf8))
            try second.sendPing("x".utf8Span.span.bytes)
            try second.send("ping")
            try second.send("all")
            #expect(try next(&second) == Array("all".utf8))
            #expect(try next(&first) == Array("all".utf8))
            second.close()
            first.close()
        }
        #expect(log.contains("pong hm"))
    }

    /// Clients in a loop too, more than one wait tells of.
    @Test func manyClients() throws {
        struct Pinger: WebSocketHandler {
            var received = 0, closed = 0
            mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet) {
                guard message.bytes.byteCount == 200 else { return }
                received += 1
                if received <= 3_000 { sockets.send(message.bytes, as: .binary, to: id) } else { sockets.close(id) }
            }

            mutating func didClose(_: WebSocketID, _ end: WebSocketEnd, _: inout WebSocketSet) { if case .closed = end { closed += 1 } }
        }
        let log = try withServer { port in
            var loop = try WebSocketLoop(), pinger = Pinger(), ids: [WebSocketID] = []
            for _ in 0..<300 { try ids.append(loop.adopt(connect(port))) }
            let message = [UInt8](repeating: 7, count: 200)
            for id in ids { loop.sockets.send(message.span.bytes, as: .binary, to: id) }
            while loop.sockets.count > 0 { loop.turn(until: Deadline(after: 30_000_000_000, from: now()), &pinger) }
            #expect(pinger.received == 3_300 && pinger.closed == 300)
            #expect(ids.allSatisfy { !loop.sockets.isOpen($0) && !loop.sockets.send("late", to: $0) })
        }
        #expect(log.count(where: { $0 == "open" }) == 300)
    }

    /// Who asks and doesn't read isn't read either; and what waits comes once it is.
    @Test func slowReader() throws {
        var options = WebSocketLoopOptions()
        options.pausingByteCount = 100_000
        let log = try withServer(options) { port in
            var socket = try connect(port)
            let message = [UInt8](repeating: 1, count: 50_000)
            // (What the client must take in to be able to send, it keeps.)
            for _ in 0..<200 { try socket.send(message.span.bytes, as: .binary) }
            for _ in 0..<200 { #expect(try next(&socket)?.count == 50_000) }
            socket.close()
        }
        #expect(log.count == 2)
    }

    // MARK: - Raw bytes

    /// A server gets the handshake and masked frames cut at any place.
    @Test(arguments: [1, 3, 50]) func cutBytes(cut: Int) throws {
        let log = try withServer { port in
            let descriptor = try #require(Self.rawConnection(port))
            defer { close(descriptor) }
            let head = "GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
            // "Hello" in two frames with a ping between, then a Close with nothing in it; masked with 0.
            let frames: [UInt8] = [0x01, 0x83, 0, 0, 0, 0] + Array("Hel".utf8) + [0x89, 0x80, 0, 0, 0, 0] + [0x80, 0x82, 0, 0, 0, 0] + Array("lo".utf8) + [0x88, 0x80, 0, 0, 0, 0]
            let bytes = Array(head.utf8) + frames
            for start in stride(from: 0, to: bytes.count, by: cut) {
                let piece = bytes[start..<min(bytes.count, start + cut)]
                #expect(piece.withUnsafeBytes { unsafe send(descriptor, $0.baseAddress, $0.count, 0) } == piece.count)
            }
            let answer = Self.all(descriptor)
            let end = try #require(answer.firstRange(of: Array("\r\n\r\n".utf8))).upperBound
            #expect(String(decoding: answer[..<end], as: UTF8.self).contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="))
            #expect(Array(answer[end...]) == [0x8A, 0] + [0x81, 5] + Array("Hello".utf8) + [0x88, 0])
        }
        #expect(log == ["open", "closed(nil)"])
    }

    @Test func violationsAndCuts() throws {
        let log = try withServer { port in
            let head = "GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
            for (frames, close) in [([0x81, 0x01, 0x41], 1002), ([0x82, 0xFF, 0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], 1009), ([0x81, 0x81, 0, 0, 0, 0, 0xFF], 1007)] as [([UInt8], Int)] {
                let descriptor = try #require(Self.rawConnection(port))
                let bytes = Array(head.utf8) + frames
                #expect(bytes.withUnsafeBytes { unsafe send(descriptor, $0.baseAddress, $0.count, 0) } == bytes.count)
                #expect(Self.all(descriptor).suffix(4) == [0x88, 2, UInt8(close >> 8), UInt8(close & 0xFF)])
                Darwin.close(descriptor)
            }
            // Not HTTP at all, and one that hangs up.
            let descriptor = try #require(Self.rawConnection(port))
            #expect(unsafe send(descriptor, "nonsense\r\n\r\n", 12, 0) == 12)
            #expect(String(decoding: Self.all(descriptor), as: UTF8.self).hasPrefix("HTTP/1.1 400"))
            Darwin.close(descriptor)
        }
        #expect(log == ["open", "violation(WebSocket.WebSocketError.unmaskedFrame)", "open", "violation(WebSocket.WebSocketError.messageTooBig)", "open",
                        "violation(WebSocket.WebSocketError.invalidText)"])
    }

    /// A client of a server that sends its answer and frames in pieces, masks one, or leaves without a word.
    @Test func scriptedServer() throws {
        let server = try LoopbackServer()
        server.start { descriptor, index in
            var request: [UInt8] = []
            while request.suffix(4) != Array("\r\n\r\n".utf8) {
                var byte: UInt8 = 0
                guard unsafe recv(descriptor, &byte, 1, 0) == 1 else { return }
                request.append(byte)
            }
            var handshake = WebSocketServerHandshake(), answer = [UInt8](repeating: 0, count: 500), count = 0
            do {
                let agreed = try handshake.request(in: request.span.bytes)!
                var span = answer.mutableSpan
                var writer = AlignedBytesWriter(&span)
                try agreed.writeResponse(to: &writer)
                count = writer.byteOffset
            } catch { return }
            answer.removeLast(500 - count)
            let long = [UInt8](repeating: 0x61, count: 70_000)
            answer += [0x81, 2] + Array("hi".utf8) + [0x01, 1, 0x61, 0x89, 0, 0x80, 1, 0x62] + [0x82, 127, 0, 0, 0, 0, 0, 1, 0x11, 0x70] + long
            if index == 1 { answer += [0x81, 0x80, 0, 0, 0, 0] }
            let piece = index == 0 ? 1_021 : answer.count
            for start in stride(from: 0, to: answer.count, by: piece) {
                let bytes = answer[start..<min(answer.count, start + piece)]
                _ = bytes.withUnsafeBytes { unsafe send(descriptor, $0.baseAddress, $0.count, 0) }
            }
            // (The pong: a connection that's closed with something unread is reset, and now and then the system never tells the client.)
            _ = WebSocketScript.hear(6, from: descriptor)
        }
        for index in 0..<2 {
            var socket = try connect(server.port)
            #expect(try next(&socket) == Array("hi".utf8))
            #expect(try next(&socket) == Array("ab".utf8))
            #expect(try next(&socket) == [UInt8](repeating: 0x61, count: 70_000))
            #expect { _ = try next(&socket) } throws: { error in
                switch error as? WebSocketFailure {
                case .cut: index == 0
                case let .violation(error): index == 1 && error == .maskedFrame
                default: false
                }
            }
        }
        server.stop()
    }

    private static func rawConnection(_ port: UInt16) -> Int32? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        SocketOptions.set(descriptor, IPPROTO_TCP, TCP_NODELAY, true)
        return SocketAddress.loopback(v6: false, port: port).connect(descriptor) ? descriptor : nil
    }

    /// Everything until the other end is done.
    private static func all(_ descriptor: Int32) -> [UInt8] {
        var result: [UInt8] = [], piece = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = piece.withUnsafeMutableBytes { unsafe recv(descriptor, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { return result }
            result += piece[..<count]
        }
    }
}
