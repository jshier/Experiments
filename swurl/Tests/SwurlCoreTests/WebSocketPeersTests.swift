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

    // MARK: - Memory

    /// The header of a client's frame of so many bytes, masked with zeros, and the first of them.
    private static func beginning(of byteCount: Int) -> [UInt8] {
        [0x82, 0xFF] + (0..<8).map { UInt8(truncatingIfNeeded: byteCount >> (56 - 8 * $0)) } + [0, 0, 0, 0] + [UInt8](repeating: 0, count: 1_000)
    }

    /// Many whose messages never end, and one that doesn't read, hold no more than the budget together: those with the most go, and one with little stays.
    @Test func `more than the budget`() throws {
        var options = WebSocketLoopOptions()
        options.budget = WebSocketBudget(byteCount: 5 << 20)
        var loop = try WebSocketLoop(options), notes = Notes()
        let port = try loop.listen(on: .loopback(v6: false, port: 0))
        var descriptors: [Int32] = []
        defer { for descriptor in descriptors { close(descriptor) } }
        func open() throws { try descriptors.append(WebSocketScript.connection(to: port)) }
        // The first says one word at the end.
        try open()
        WebSocketScript.say(WebSocketScript.head, to: descriptors[0])
        // The next ones begin 1, 2, 3 and 4 MB.
        for size in 1...4 {
            try open()
            WebSocketScript.say(WebSocketScript.head + Self.beginning(of: size << 20), to: descriptors[size])
            while size < 3 ? options.budget.usedByteCount < (size * (size + 1) / 2) << 20 : notes.lines.filter({ $0 == "overBudget" }).count < size - 2 { loop.turn(&notes) }
        }
        // (3 MB went once it made 6, and 4 MB when it made 7.)
        #expect(loop.sockets.count == 3 && ((3 << 20)...(3 << 20) + 4_096).contains(options.budget.usedByteCount))
        for descriptor in descriptors.suffix(2) {
            // (After the handshake's answer.)
            var last: [UInt8] = []
            while let byte = WebSocketScript.hear(1, from: descriptor) { last = (last + byte).suffix(4) }
            #expect(last == [0x88, 2, 0x03, 0xF5])
        }
        WebSocketScript.say([0x81, 0x82, 0, 0, 0, 0] + Array("hi".utf8), to: descriptors[0])
        while notes.lines.last != "hi" { loop.turn(&notes) }
        // What's held is given back with its loop.
        _ = consume loop
        #expect(options.budget.usedByteCount == 0)
    }

    /// One that doesn't read what it's sent goes as too slow, long before its own limit.
    @Test func `a reader over the budget`() throws {
        var options = WebSocketLoopOptions()
        options.budget = WebSocketBudget(byteCount: 8 << 20)
        var loop = try WebSocketLoop(options), notes = Notes(greetingCount: 20)
        let descriptor = try WebSocketScript.connection(to: loop.listen(on: .loopback(v6: false, port: 0)))
        defer { close(descriptor) }
        WebSocketScript.say(WebSocketScript.head, to: descriptor)
        while notes.lines.count < 2 { loop.turn(&notes) }
        #expect(notes.lines == ["open", "tooSlow"] && options.budget.usedByteCount == 0)
    }

    /// Of two loops with one budget, the one that holds the most of it sees to it.
    @Test func `another loop's memory`() throws {
        var options = WebSocketLoopOptions()
        options.budget = WebSocketBudget(byteCount: 4 << 20)
        var large = try WebSocketLoop(options), small = try WebSocketLoop(options), largeNotes = Notes(), smallNotes = Notes()
        let first = try WebSocketScript.connection(to: large.listen(on: .loopback(v6: false, port: 0)))
        let second = try WebSocketScript.connection(to: small.listen(on: .loopback(v6: false, port: 0)))
        defer {
            close(first)
            close(second)
        }
        WebSocketScript.say(WebSocketScript.head + Self.beginning(of: 7 << 19), to: first)
        while options.budget.usedByteCount < 7 << 19 { large.turn(&largeNotes) }
        WebSocketScript.say(WebSocketScript.head + Self.beginning(of: 1 << 20), to: second)
        while options.budget.usedByteCount < 9 << 19, smallNotes.lines.count < 2 { small.turn(&smallNotes) }
        for _ in 0..<3 { small.turn(until: WebSocketScript.past, &smallNotes) }
        try #require(smallNotes.lines == ["open"])
        // (It looks once a second at the latest, whatever comes.)
        large.advanceClock(by: 2 * Self.second)
        while largeNotes.lines.count < 2 { large.turn(&largeNotes) }
        #expect(largeNotes.lines == ["open", "overBudget"] && smallNotes.lines == ["open"])
        #expect(((1 << 20)...(1 << 20) + 4_096).contains(options.budget.usedByteCount))
    }

    /// One that closes in the middle of a message, and stays, holds nothing of it any more.
    @Test func `closing with a message begun`() throws {
        var options = WebSocketLoopOptions()
        options.budget = WebSocketBudget(byteCount: 8 << 20)
        var loop = try WebSocketLoop(options), notes = Notes()
        let descriptor = try WebSocketScript.connection(to: loop.listen(on: .loopback(v6: false, port: 0)))
        defer { close(descriptor) }
        // A first fragment of 200 KB, all here.
        let fragment: [UInt8] = [0x02, 0xFF, 0, 0, 0, 0, 0, 3, 0x0D, 0x40, 0, 0, 0, 0] + [UInt8](repeating: 0, count: 200_000)
        WebSocketScript.say(WebSocketScript.head, to: descriptor)
        while notes.lines.isEmpty { loop.turn(&notes) }
        LoopbackServer.detach { WebSocketScript.say(fragment + [0x88, 0x80, 0, 0, 0, 0], to: descriptor) }
        var most = 0
        while notes.lines.count < 2 {
            loop.turn(&notes)
            most = max(most, options.budget.usedByteCount)
        }
        #expect(notes.lines == ["open", "closed(nil)"] && options.budget.usedByteCount == 0, "\(most) before")
    }

    /// What a queue needed is given back, and counted so, once it has been silent.
    @Test func `a queue that was taken`() throws {
        var options = WebSocketLoopOptions()
        options.budget = WebSocketBudget(byteCount: 64 << 20)
        var loop = try WebSocketLoop(options), notes = Notes(greetingCount: 8)
        let descriptor = try WebSocketScript.connection(to: loop.listen(on: .loopback(v6: false, port: 0)))
        defer { close(descriptor) }
        WebSocketScript.say(WebSocketScript.head, to: descriptor)
        while notes.lines.isEmpty { loop.turn(&notes) }
        #expect(options.budget.usedByteCount > 1 << 20)
        SocketOptions.setNonblocking(descriptor, true)
        var room = ByteBuffer(capacity: 1 << 20), count = 0
        while count < 8 << 20 {
            while room.receive(from: descriptor) > 0 {
                count += room.unreadByteCount
                room.removeAll()
            }
            loop.turn(until: WebSocketScript.past, &notes)
        }
        loop.advanceClock(by: 10 * Self.second)
        loop.turn(until: WebSocketScript.past, &notes)
        #expect(notes.lines == ["open"] && options.budget.usedByteCount == 0)
    }

    /// A compressed message in two frames, whole: nothing of it is owed any more.
    @Test func `a compressed message in parts`() throws {
        var options = WebSocketLoopOptions()
        options.messageTimeout = 100_000_000_000
        options.compression = PerMessageDeflate()
        var loop = try WebSocketLoop(options), notes = Notes()
        let descriptor = try WebSocketScript.connection(to: loop.listen(on: .loopback(v6: false, port: 0)))
        defer { close(descriptor) }
        WebSocketScript.say(WebSocketScript.head.dropLast(2) + Array("Sec-WebSocket-Extensions: permessage-deflate\r\n\r\n".utf8), to: descriptor)
        while notes.lines.isEmpty { loop.turn(&notes) }
        for count in 2...3 {
            WebSocketScript.say([0x41, 0x83, 0, 0, 0, 0, 0xF2, 0x48, 0xCD, 0x80, 0x84, 0, 0, 0, 0, 0xC9, 0xC9, 0x07, 0x00], to: descriptor)
            while notes.lines.count < count { loop.turn(&notes) }
            loop.advanceClock(by: 200 * Self.second)
            loop.turn(until: WebSocketScript.past, &notes)
            loop.turn(until: WebSocketScript.past, &notes)
            guard notes.lines.count == count else { break }
        }
        #expect(notes.lines == ["open", "Hello", "Hello"])
    }

    /// Peers that begin each message anew share what opens theirs, however their fragments come: one in the middle of a message keeps it, and one that goes leaves it.
    @Test func `compressed messages at once`() throws {
        var options = WebSocketLoopOptions()
        options.compression = .withoutHistory
        var loop = try WebSocketLoop(options), notes = Notes(), descriptors: [Int32] = []
        let port = try loop.listen(on: .loopback(v6: false, port: 0))
        defer { for descriptor in descriptors { close(descriptor) } }
        let offer = "Sec-WebSocket-Extensions: permessage-deflate; client_no_context_takeover; server_no_context_takeover\r\n\r\n"
        // (More than are kept for later.)
        for count in 1...12 {
            try descriptors.append(WebSocketScript.connection(to: port))
            WebSocketScript.say(WebSocketScript.head.dropLast(2) + Array(offer.utf8), to: descriptors.last!)
            while notes.lines.count < count { loop.turn(&notes) }
        }
        let first: [UInt8] = [0x41, 0x83, 0, 0, 0, 0, 0xF2, 0x48, 0xCD], rest: [UInt8] = [0x80, 0x84, 0, 0, 0, 0, 0xC9, 0xC9, 0x07, 0x00]
        for round in 1...3 {
            notes.lines = []
            for descriptor in descriptors { WebSocketScript.say(first, to: descriptor) }
            for _ in 0..<3 { loop.turn(until: WebSocketScript.past, &notes) }
            // One goes in the middle of it.
            close(descriptors.removeFirst())
            while notes.lines.isEmpty { loop.turn(&notes) }
            for descriptor in descriptors.reversed() { WebSocketScript.say(rest, to: descriptor) }
            while notes.lines.count < 1 + descriptors.count { loop.turn(&notes) }
            #expect(notes.lines == ["cut"] + [String](repeating: "Hello", count: 12 - round))
        }
    }

    /// A message that comes a byte now and then has its time, and one after another as long as they like.
    @Test func `a message without end`() throws {
        var options = WebSocketLoopOptions()
        options.messageTimeout = 100_000_000_000
        var loop = try WebSocketLoop(options), notes = Notes()
        let descriptor = try WebSocketScript.connection(to: loop.listen(on: .loopback(v6: false, port: 0)))
        defer { close(descriptor) }
        WebSocketScript.say(WebSocketScript.head, to: descriptor)
        while notes.lines.isEmpty { loop.turn(&notes) }
        // Always the end of one, and the beginning of the next.
        let message: [UInt8] = [0x81, 0x81, 0, 0, 0, 0, 0x61]
        WebSocketScript.say(Array(message.prefix(3)), to: descriptor)
        for index in 1...10 {
            WebSocketScript.say(Array(message.dropFirst(3) + message.prefix(3)), to: descriptor)
            while notes.lines.count <= index { loop.turn(&notes) }
            loop.advanceClock(by: 60 * Self.second)
        }
        #expect(notes.lines.count == 11)
        WebSocketScript.say(Array(message.dropFirst(3)) + Self.beginning(of: 1 << 20), to: descriptor)
        while notes.lines.count < 12 { loop.turn(&notes) }
        var count = 0
        while count < 100, notes.lines.count == 12 {
            WebSocketScript.say([0], to: descriptor)
            loop.turn(until: WebSocketScript.past, &notes)
            loop.advanceClock(by: 60 * Self.second)
            count += 1
        }
        #expect(notes.lines.last == "tooSlow" && count <= 3)
    }

    /// One that has begun, and of which nothing has come that could be kept, has its time too: an empty first frame, or a DEFLATE block's header without a symbol.
    @Test(arguments: [[0x02, 0x80, 0, 0, 0, 0], [0x42, 0x80, 0, 0, 0, 0], [0x42, 0x81, 0, 0, 0, 0, 0x04]] as [[UInt8]])
    func `a message of nothing yet`(_ beginning: [UInt8]) throws {
        var options = WebSocketLoopOptions()
        options.messageTimeout = 100_000_000_000
        options.compression = .withoutHistory
        var loop = try WebSocketLoop(options), notes = Notes()
        let descriptor = try WebSocketScript.connection(to: loop.listen(on: .loopback(v6: false, port: 0)))
        defer { close(descriptor) }
        let offer = "Sec-WebSocket-Extensions: permessage-deflate; client_no_context_takeover; server_no_context_takeover\r\n\r\n"
        WebSocketScript.say(WebSocketScript.head.dropLast(2) + Array(offer.utf8), to: descriptor)
        while notes.lines.isEmpty { loop.turn(&notes) }
        var last: [UInt8] = []
        while last != Array("\r\n\r\n".utf8), let byte = WebSocketScript.hear(1, from: descriptor) { last = (last + byte).suffix(4) }
        WebSocketScript.say(beginning, to: descriptor)
        var count = 0
        while count < 20, notes.lines.count == 1 {
            // A ping, so that it isn't silent; once its pong (or the end) is here, the loop has read all that came before.
            WebSocketScript.say([0x89, 0x80, 0, 0, 0, 0], to: descriptor)
            var answer = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            while poll(&answer, 1, 0) == 0 { loop.turn(until: WebSocketScript.past, &notes) }
            if notes.lines.count == 1 { #expect(WebSocketScript.hear(2, from: descriptor) == [0x8A, 0]) }
            loop.advanceClock(by: 60 * Self.second)
            count += 1
        }
        #expect(notes.lines == ["open", "tooSlow"] && count <= 4)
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
        options.socket.maximumIdleFrameCount = .max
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
        options.socket.maximumIdleFrameCount = 150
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

    /// One that came compressed is no different.
    @Test func `memory after a large compressed message`() throws {
        var options = WebSocketLoopOptions(), clientOptions = WebSocketClientOptions()
        (options.compression, clientOptions.compression) = (PerMessageDeflate(), PerMessageDeflate())
        var loop = try WebSocketLoop(options)
        let port = try loop.listen(on: .loopback(v6: false, port: 0)), mailbox = loop.mailbox, held = Mutex(Optional(loop))
        LoopbackServer.detach {
            guard var loop = held.withLock({ $0.take() }) else { return }
            var notes = Notes(greetingCount: 1)
            loop.run(&notes)
        }
        var client = try client(port, clientOptions), count = 0
        client.restingTime = UInt64.max / 4
        #expect(try client.receive { count = $0.bytes.byteCount } && count == 1 << 20)
        #expect(client.messageCapacity >= 1 << 20)
        client.restingTime = 0
        #expect(client.rest(at: now()) == nil && client.messageCapacity == 0)
        mailbox.stop()
    }
}
