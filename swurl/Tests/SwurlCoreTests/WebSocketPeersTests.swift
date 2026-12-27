import Bytes
import BytesSockets
import BytesTesting
import BytesTestSupport
import Darwin
import HTTPBytes
import SwurlCore
import Synchronization
import Testing
import WebSocket
import WebSocketDeflate

/// A server that says what a test has it say, whatever that is.
enum WebSocketScript {
    /// Answers each client's handshake, with what follows it at once, and gives the connection to `body`.
    static func serve(following bytes: [UInt8] = [], _ body: @escaping @Sendable (Int32) -> Void) throws -> LoopbackServer {
        let server = try LoopbackServer()
        server.start { descriptor, _ in
            guard let answer = answer(to: descriptor), say(answer + bytes, to: descriptor) else { return }
            body(descriptor)
        }
        return server
    }

    private static func answer(to descriptor: Int32) -> [UInt8]? {
        var request: [UInt8] = []
        while request.suffix(4) != Array("\r\n\r\n".utf8) {
            guard let byte = hear(1, from: descriptor) else { return nil }
            request += byte
        }
        var handshake = WebSocketServerHandshake(), answer = [UInt8](repeating: 0, count: 500), count = 0
        do {
            guard let agreed = try handshake.request(in: request.span.bytes) else { return nil }
            var span = answer.mutableSpan
            var writer = AlignedBytesWriter(&span)
            try agreed.writeResponse(to: &writer)
            count = writer.byteOffset
        } catch { return nil }
        answer.removeLast(500 - count)
        return answer
    }

    /// - Returns: Whether the other end takes it.
    @discardableResult
    static func say(_ bytes: [UInt8], to descriptor: Int32) -> Bool {
        var rest = bytes[...]
        while !rest.isEmpty {
            let count = SocketCalls.send(rest.span.bytes, to: descriptor)
            guard count > 0 else { return false }
            rest = rest.dropFirst(count)
        }
        return true
    }

    /// Exactly so many bytes; `nil` if there aren't that many.
    static func hear(_ byteCount: Int, from descriptor: Int32) -> [UInt8]? {
        var buffer = ByteBuffer(capacity: byteCount)
        while buffer.unreadByteCount < byteCount { guard buffer.receive(from: descriptor, atMost: byteCount - buffer.unreadByteCount) > 0 else { return nil } }
        return [UInt8](copying: buffer.unread)
    }

    /// Until the other end is done.
    static func hearAll(from descriptor: Int32) {
        var buffer = ByteBuffer(capacity: 64 << 10)
        while buffer.receive(from: descriptor) > 0 { buffer.removeAll() }
    }

    static func connection(to port: UInt16) throws -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        SocketOptions.set(descriptor, IPPROTO_TCP, TCP_NODELAY, true)
        try #require(SocketAddress.loopback(v6: false, port: port).connect(descriptor))
        return descriptor
    }

    static let head = Array("GET / HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n".utf8)
    static let past = Deadline(time: 1)
}

/// What a loop and a client do with peers that are slow, silent, or not what they should be, and with time.
@Suite(.timeLimit(.minutes(1))) struct WebSocketPeersTests {
    private static let second: Int64 = 1_000_000_000

    /// What happened, in order. Whoever opens is sent so many messages of a megabyte.
    private struct Notes: WebSocketHandler {
        var lines: [String] = [], greetingCount = 0
        /// Whom to pass messages on to.
        var next: WebSocketID?
        /// Who opened last.
        var opened: WebSocketID?

        mutating func didOpen(_ id: WebSocketID, _ sockets: inout WebSocketSet) {
            lines.append("open")
            opened = id
            let message = [UInt8](repeating: 1, count: 1 << 20)
            for _ in 0..<greetingCount { sockets.send(message.span.bytes, as: .binary, to: id) }
        }

        mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet) {
            lines.append(String(validUTF8PrefixOf: message.bytes))
            if let next, next != id { sockets.send(message.bytes, as: message.kind, to: next) }
        }

        mutating func didClose(_: WebSocketID, _ end: WebSocketEnd, _: inout WebSocketSet) { lines.append("\(end)") }
    }

    private func client(_ port: UInt16, _ options: WebSocketClientOptions = WebSocketClientOptions()) throws -> WebSocketClient {
        try WebSocketClient("ws://127.0.0.1:\(port)/", options)
    }

    // MARK: - The loop's clients

    /// A handshake that comes a byte at a time has no longer than one that doesn't come.
    @Test func `a handshake without end`() throws {
        var options = WebSocketLoopOptions()
        options.handshakeTimeout = 7_200_000_000_000
        var loop = try WebSocketLoop(options), notes = Notes()
        let descriptor = try WebSocketScript.connection(to: loop.listen(on: .loopback(v6: false, port: 0)))
        defer { close(descriptor) }
        // (An hour before it looks at anybody's time: only the client ends this turn.)
        loop.advanceClock(by: -3600 * Self.second)
        loop.turn(&notes)
        for byte in WebSocketScript.head.prefix(30) {
            WebSocketScript.say([byte], to: descriptor)
            loop.turn(until: WebSocketScript.past, &notes)
            loop.advanceClock(by: 600 * Self.second)
        }
        #expect(WebSocketScript.hear(1, from: descriptor) == nil)
        #expect(notes.lines.isEmpty)
    }

    /// Nor does one that has closed stay for as long as it says something.
    @Test func `talking on after the end`() throws {
        var loop = try WebSocketLoop(), notes = Notes()
        let descriptor = try WebSocketScript.connection(to: loop.listen(on: .loopback(v6: false, port: 0)))
        defer { close(descriptor) }
        WebSocketScript.say(WebSocketScript.head + [0x88, 0x80, 0, 0, 0, 0], to: descriptor)
        while notes.lines.count < 2 { loop.turn(&notes) }
        // (Until the connection is gone, which this suite's limit is for.)
        while WebSocketScript.say([0], to: descriptor) {
            loop.turn(until: WebSocketScript.past, &notes)
            loop.advanceClock(by: Self.second / 10)
        }
        #expect(notes.lines == ["open", "closed(nil)"])
    }

    /// It has closed, but takes nothing of what's before the answer.
    @Test func `closing without reading`() throws {
        var loop = try WebSocketLoop(), notes = Notes(greetingCount: 20)
        let descriptor = try WebSocketScript.connection(to: loop.listen(on: .loopback(v6: false, port: 0)))
        defer { close(descriptor) }
        WebSocketScript.say(WebSocketScript.head + [0x88, 0x80, 0, 0, 0, 0], to: descriptor)
        while notes.lines.isEmpty { loop.turn(&notes) }
        while notes.lines.count < 2 {
            loop.turn(until: WebSocketScript.past, &notes)
            loop.advanceClock(by: Self.second / 10)
        }
        #expect(notes.lines == ["open", "closed(nil)"])
        #expect(loop.sockets.count == 0)
    }

    /// One that says nothing, but takes what it's sent, is there.
    @Test func `reading without a word`() throws {
        var options = WebSocketLoopOptions()
        options.idleTimeout = 10_000_000_000
        var loop = try WebSocketLoop(options), notes = Notes(greetingCount: 24)
        let descriptor = try WebSocketScript.connection(to: loop.listen(on: .loopback(v6: false, port: 0)))
        defer { close(descriptor) }
        WebSocketScript.say(WebSocketScript.head, to: descriptor)
        while notes.lines.isEmpty { loop.turn(&notes) }
        SocketOptions.setNonblocking(descriptor, true)
        let id = try #require(notes.opened)
        var buffer = ByteBuffer(capacity: 256 << 10), steps = 0, left = loop.sockets.queuedByteCount(for: id)
        while left > 0, notes.lines.count == 1 {
            while buffer.receive(from: descriptor) > 0 { buffer.removeAll() }
            loop.turn(until: WebSocketScript.past, &notes)
            let now = loop.sockets.queuedByteCount(for: id)
            guard now < left else { continue }
            left = now
            steps += 1
            loop.advanceClock(by: 4 * Self.second)
        }
        #expect(notes.lines == ["open"])
        #expect(steps > 3)
    }

    /// Compression that wasn't agreed is the client's fault, not a loop's that was given options meant for a client.
    @Test func `compressed without having agreed`() throws {
        var options = WebSocketLoopOptions()
        options.socket.allowsCompressedMessages = true
        var loop = try WebSocketLoop(options), notes = Notes()
        let descriptor = try WebSocketScript.connection(to: loop.listen(on: .loopback(v6: false, port: 0)))
        defer { close(descriptor) }
        WebSocketScript.say(WebSocketScript.head + [0xC1, 0x81, 0, 0, 0, 0, 0], to: descriptor)
        while notes.lines.count < 2 { loop.turn(&notes) }
        #expect(notes.lines == ["open", "violation(WebSocket.WebSocketError.reservedBits)"])
    }

    // MARK: - Clients a loop takes over

    /// Long after the loop's last turn: it was heard now, not then.
    @Test func `taken over late`() throws {
        var options = WebSocketLoopOptions()
        options.idleTimeout = 10_000_000_000
        let server = try WebSocketScript.serve { WebSocketScript.hearAll(from: $0) }
        do {
            var loop = try WebSocketLoop(options), notes = Notes()
            loop.advanceClock(by: 60 * Self.second)
            _ = try loop.adopt(client(server.port))
            loop.turn(until: WebSocketScript.past, &notes)
            loop.turn(until: WebSocketScript.past, &notes)
            #expect(notes.lines.isEmpty && loop.sockets.count == 1)
        }
        server.stop()
    }

    /// With half a message, and with something to send.
    @Test func `taken over in the middle`() throws {
        let server = try WebSocketScript.serve(following: [0x01, 5] + Array("Hello".utf8)) { descriptor in
            // (A masked message of three bytes; then comes the rest.)
            guard WebSocketScript.hear(9, from: descriptor) != nil else { return }
            WebSocketScript.say([0x80, 6] + Array(" world".utf8), to: descriptor)
            WebSocketScript.hearAll(from: descriptor)
        }
        do {
            var loop = try WebSocketLoop(), notes = Notes(), client = try client(server.port)
            // (That's a part, which it keeps.)
            #expect((try? client.receive(until: WebSocketScript.past) { _ in }) == nil)
            try client.send("one", flushes: false)
            _ = loop.adopt(client)
            while notes.lines.isEmpty { loop.turn(&notes) }
            #expect(notes.lines == ["Hello world"])
        }
        server.stop()
    }

    /// One whose server has closed already: the handler is told, once.
    @Test func `taken over at its end`() throws {
        let server = try WebSocketScript.serve(following: [0x88, 2, 0x03, 0xE8]) { WebSocketScript.hearAll(from: $0) }
        do {
            var loop = try WebSocketLoop(), notes = Notes(), client = try client(server.port)
            let isOpen = try client.receive { _ in }
            #expect(!isOpen)
            _ = loop.adopt(client)
            loop.turn(until: WebSocketScript.past, &notes)
            #expect(notes.lines == ["closed(Optional(WebSocket.WebSocketCloseCode(rawValue: 1000)))"])
            #expect(loop.sockets.count == 0)
        }
        server.stop()
    }

    /// What a client had received already goes on to another before the loop waits, not after.
    @Test func `passed on at once`() throws {
        let first = try WebSocketScript.serve(following: [0x81, 2] + Array("hi".utf8)) { WebSocketScript.hearAll(from: $0) }
        let second = try WebSocketScript.serve { descriptor in
            guard WebSocketScript.hear(8, from: descriptor) != nil else { return }
            WebSocketScript.say([0x81, 3] + Array("yes".utf8), to: descriptor)
            WebSocketScript.hearAll(from: descriptor)
        }
        do {
            var loop = try WebSocketLoop(), notes = Notes()
            // (Nothing but an event ends a wait in the next hour.)
            loop.advanceClock(by: -3600 * Self.second)
            // (Its message came with the handshake.)
            _ = try loop.adopt(client(first.port))
            notes.next = try loop.adopt(client(second.port))
            loop.turn(&notes)
            #expect(notes.lines == ["hi", "yes"])
        }
        first.stop()
        second.stop()
    }

    // MARK: - Other threads

    /// Only the first of several has to wake the loop; none may be left.
    @Test func `work from many threads`() throws {
        struct Count: WebSocketHandler { mutating func didReceive(_: WebSocketMessage, from _: WebSocketID, _: inout WebSocketSet) {} }
        var loop = try WebSocketLoop(), count = Count()
        final class Total: Sendable { let count = Atomic<Int>(0) }
        let total = Total(), mailbox = loop.mailbox
        loop.advanceClock(by: -3600 * Self.second)
        for _ in 0..<4 {
            let isStarted = startDetachedThread { for _ in 0..<5_000 { mailbox.perform { _ in total.count.add(1, ordering: .relaxed) } } }
            try #require(isStarted)
        }
        while total.count.load(ordering: .relaxed) < 20_000 { loop.turn(&count) }
    }

    // MARK: - A client's server

    /// Messages, or pings, without end: closing and receiving are over in time all the same.
    @Test(arguments: [[0x82, 1, 0], [0x89, 0]] as [[UInt8]]) func `a server that never stops`(frame: [UInt8]) throws {
        let flood = [UInt8](repeatElement(frame, count: 20_000).joined())
        let server = try WebSocketScript.serve(following: flood) { descriptor in while WebSocketScript.say(flood, to: descriptor) {} }
        var options = WebSocketClientOptions()
        options.socket.idleFrameAllowance = .max
        do {
            if frame[0] == 0x89 {
                var receiving = try client(server.port, options)
                #expect { _ = try receiving.receive(until: WebSocketScript.past) { _ in } } throws: { if case .timedOut = $0 as? WebSocketFailure { true } else { false } }
            }
            try client(server.port, options).close(until: WebSocketScript.past)
        }
        server.stop()
    }

    /// Many pings over a long time aren't too many.
    @Test func `pings now and then`() throws {
        let pings = [UInt8](repeatElement([0x89, 0], count: 100).joined())
        let server = try WebSocketScript.serve(following: pings + [0x81, 1, 0x61]) { descriptor in
            // (Its pongs, and its message.)
            guard WebSocketScript.hear(607, from: descriptor) != nil else { return }
            WebSocketScript.say(pings + [0x81, 1, 0x62], to: descriptor)
            WebSocketScript.hearAll(from: descriptor)
        }
        var options = WebSocketClientOptions(), received: [UInt8] = []
        options.socket.idleFrameAllowance = 150
        do {
            var client = try client(server.port, options)
            #expect(try client.receive { received += [UInt8](copying: $0.bytes) })
            client.clockOffset = .seconds(3600)
            try client.send("a")
            #expect(try client.receive { received += [UInt8](copying: $0.bytes) })
            #expect(received == Array("ab".utf8))
        }
        server.stop()
    }

    /// Memory a large message needed serves the next, and goes when there's none for a while.
    @Test func `memory after large messages`() throws {
        let large = [0x82, 127, 0, 0, 0, 0, 0, 0x10, 0, 0] + [UInt8](repeating: 1, count: 1 << 20)
        let server = try WebSocketScript.serve { descriptor in
            // (A masked message of a byte.)
            for index in 0... {
                guard WebSocketScript.hear(7, from: descriptor) != nil else { return }
                WebSocketScript.say(index == 3 ? [0x82, 1, 0] : large, to: descriptor)
            }
        }
        do {
            var client = try client(server.port), capacities: [Int] = [], sizes: [Int] = []
            client.restingTime = UInt64.max / 4
            for index in 0..<4 {
                if index == 3 { client.restingTime = 1 }
                try client.send("a")
                _ = try client.receive { sizes.append($0.bytes.byteCount) }
                capacities.append(client.messageCapacity)
            }
            #expect(sizes == [1 << 20, 1 << 20, 1 << 20, 1])
            #expect(capacities[0] >= 1 << 20 && capacities[1] == capacities[0] && capacities[2] == capacities[0])
            #expect(capacities[3] <= 128 << 10)
        }
        server.stop()
    }
}
