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

    /// Whether the other end has gone without a word. (What it hadn't read makes that an error.)
    static func isOver(_ descriptor: Int32) -> Bool {
        var byte: UInt8 = 0
        // Unsafe: `recv` writes at most one byte. Safe: it's given one.
        let count = unsafe recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return count == 0 || count < 0 && errno != EAGAIN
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

        mutating func didOpen(_ id: WebSocketID, _: borrowing WebSocketUpgradeRequest, _ sockets: inout WebSocketSet) {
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

    // MARK: - The handshake

    /// A head that comes in two pieces is answered wherever it's cut, and however little the loop receives at once: what's kept of it has room for the rest.
    @Test(arguments: [4 << 10, 16 << 10, 256 << 10]) func `a head in two pieces`(receiveByteCount: Int) throws {
        // (More than a quarter of the loop's buffer is kept in memory of its own. A head may have no more than a quarter of the largest.)
        let kept = min(receiveByteCount, 16 << 10) / 4
        var head = Array("GET / HTTP/1.1\r\nCookie: ".utf8) + [UInt8](repeating: UInt8(ascii: "a"), count: kept)
        head += Array("\r\n".utf8) + WebSocketScript.head.dropFirst("GET / HTTP/1.1\r\n".utf8.count)
        var options = WebSocketLoopOptions()
        options.receiveByteCount = receiveByteCount
        var loop = try WebSocketLoop(options), notes = Notes()
        let port = try loop.listen(on: .loopback(v6: false, port: 0))
        // Every cut that leaves more than that, and some that leave less.
        for cut in Array(stride(from: 1, to: kept, by: 97)) + Array(kept - 2..<head.count) {
            let descriptor = try WebSocketScript.connection(to: port)
            defer { close(descriptor) }
            WebSocketScript.say(Array(head[..<cut]), to: descriptor)
            // Taken, and heard.
            for _ in 0..<2 { loop.turn(&notes) }
            WebSocketScript.say(Array(head[cut...]), to: descriptor)
            while notes.lines.isEmpty, !WebSocketScript.isOver(descriptor) { loop.turn(&notes) }
            try #require(notes.lines == ["open"], "cut at \(cut) of \(head.count)")
            shutdown(descriptor, SHUT_WR)
            while loop.sockets.count > 0 { loop.turn(&notes) }
            notes.lines = []
        }
    }

    // MARK: - Memory

    /// The header of a client's frame of so many bytes, masked with zeros, and the first of them: all but the last, unless it's said how many.
    private static func beginning(of byteCount: Int, sending count: Int? = nil) -> [UInt8] {
        [0x82, 0xFF] + (0..<8).map { UInt8(truncatingIfNeeded: byteCount >> (56 - 8 * $0)) } + [0, 0, 0, 0] + [UInt8](repeating: 0, count: count ?? byteCount - 1)
    }

    /// Sends in turns with the loop, which is on this thread too, until all of it is there, or the other end wants no more.
    private static func say(_ bytes: [UInt8], to descriptor: Int32, _ loop: inout WebSocketLoop, _ notes: inout Notes) {
        // (`MSG_DONTWAIT` isn't enough: more than there's room for is waited with.)
        SocketOptions.setNonblocking(descriptor, true)
        defer { SocketOptions.setNonblocking(descriptor, false) }
        var sent = 0
        while sent < bytes.count {
            let count = SocketCalls.send(bytes.span.bytes.extracting(droppingFirst: sent), to: descriptor)
            guard count > 0 || errno == EAGAIN else { return }
            sent += max(count, 0)
            loop.turn(until: WebSocketScript.past, &notes)
        }
    }

    /// The pages of so many bytes of a message, and of the header before them.
    private static func pages(_ byteCount: Int) -> Int { (byteCount + 14 + Int(getpagesize()) - 1) & ~(Int(getpagesize()) - 1) }

    /// Many whose messages never end, and one that doesn't read, hold no more than the budget together: those with the most go, and one with little stays.
    @Test func `more than the budget`() throws {
        var options = WebSocketLoopOptions()
        // (Not 5 MB: the third would exceed that when it has as much as the second, and either might go.)
        options.budget = WebSocketBudget(byteCount: 11 << 19)
        var loop = try WebSocketLoop(options), notes = Notes()
        let port = try loop.listen(on: .loopback(v6: false, port: 0))
        var descriptors: [Int32] = []
        defer { for descriptor in descriptors { close(descriptor) } }
        func open() throws { try descriptors.append(WebSocketScript.connection(to: port)) }
        // The first says one word at the end.
        try open()
        WebSocketScript.say(WebSocketScript.head, to: descriptors[0])
        // The next ones send 1, 2, 3 and 4 MB, but for the last byte.
        var expected = 0
        for size in 1...4 {
            if size < 3 { expected += Self.pages(size << 20) }
            try open()
            Self.say(WebSocketScript.head + Self.beginning(of: size << 20), to: descriptors[size], &loop, &notes)
            while size < 3 ? options.budget.usedByteCount < expected : notes.lines.filter({ $0 == "overBudget" }).count < size - 2 { loop.turn(&notes) }
        }
        // (3 MB went once it made more than 5.5 with the others, and so did 4 MB.)
        #expect(loop.sockets.count == 3)
        #expect(options.budget.usedByteCount == expected)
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

    /// What's only announced isn't held: many who send the header of a large frame and no more don't end one who really sends such a message.
    @Test func `announced and not sent`() throws {
        var options = WebSocketLoopOptions()
        options.budget = WebSocketBudget(byteCount: 8 << 20)
        var loop = try WebSocketLoop(options), notes = Notes(), descriptors: [Int32] = []
        let port = try loop.listen(on: .loopback(v6: false, port: 0))
        defer { for descriptor in descriptors { close(descriptor) } }
        try descriptors.append(WebSocketScript.connection(to: port))
        // (Masked with zeros, it's its own text.)
        let message = Self.beginning(of: 6 << 20, sending: 0) + [UInt8](repeating: UInt8(ascii: "a"), count: 6 << 20)
        Self.say(WebSocketScript.head + message[..<(5 << 20)], to: descriptors[0], &loop, &notes)
        while options.budget.usedByteCount < 5 << 20 { loop.turn(&notes) }
        for count in 2...31 {
            try descriptors.append(WebSocketScript.connection(to: port))
            WebSocketScript.say(WebSocketScript.head + Self.beginning(of: 4 << 20, sending: 0), to: descriptors.last!)
            while notes.lines.count < count { loop.turn(&notes) }
            loop.turn(until: WebSocketScript.past, &notes)
        }
        #expect(options.budget.usedByteCount == Self.pages((5 << 20) - 14))
        Self.say(Array(message[(5 << 20)...]), to: descriptors[0], &loop, &notes)
        while notes.lines.count < 32 { loop.turn(&notes) }
        #expect(notes.lines[..<31].allSatisfy { $0 == "open" } && notes.lines[31].utf8.count == 6 << 20 && loop.sockets.count == 31)
    }

    /// The memory of a large frame that's done goes to whoever announces the next, with all that was ever in it: that's held, though little of it is new.
    @Test func `announced into memory that was used`() throws {
        var options = WebSocketLoopOptions()
        options.budget = WebSocketBudget(byteCount: 64 << 20)
        var loop = try WebSocketLoop(options), notes = Notes(), descriptors: [Int32] = []
        let port = try loop.listen(on: .loopback(v6: false, port: 0)), size = 4 << 20 - 14
        defer { for descriptor in descriptors { close(descriptor) } }
        func open() throws { try descriptors.append(WebSocketScript.connection(to: port)) }
        for count in 1...3 {
            try open()
            notes.lines = []
            Self.say(WebSocketScript.head + Self.beginning(of: size, sending: size), to: descriptors.last!, &loop, &notes)
            while notes.lines.count < 2 { loop.turn(&notes) }
            #expect(options.budget.usedByteCount == (count - 1) * 4 << 20)
            try open()
            WebSocketScript.say(WebSocketScript.head + Self.beginning(of: size, sending: 0), to: descriptors.last!)
            while notes.lines.count < 3 { loop.turn(&notes) }
            loop.turn(until: WebSocketScript.past, &notes)
            #expect(options.budget.usedByteCount == count * 4 << 20)
        }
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
        Self.say(WebSocketScript.head + Self.beginning(of: 7 << 19), to: first, &large, &largeNotes)
        while options.budget.usedByteCount < Self.pages(7 << 19) { large.turn(&largeNotes) }
        Self.say(WebSocketScript.head + Self.beginning(of: 1 << 20), to: second, &small, &smallNotes)
        while options.budget.usedByteCount < Self.pages(7 << 19) + Self.pages(1 << 20), smallNotes.lines.count < 2 { small.turn(&smallNotes) }
        for _ in 0..<3 { small.turn(until: WebSocketScript.past, &smallNotes) }
        try #require(smallNotes.lines == ["open"])
        // (It looks once a second at the latest, whatever comes.)
        large.advanceClock(by: 2 * Self.second)
        while largeNotes.lines.count < 2 { large.turn(&largeNotes) }
        #expect(largeNotes.lines == ["open", "overBudget"] && smallNotes.lines == ["open"])
        #expect(options.budget.usedByteCount == Self.pages(1 << 20))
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
        options.messageTimeout = .seconds(100)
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

    /// A message for all is compressed once for those that agreed on the same: each gets the very bytes it would have got alone, whoever is before it.
    @Test func `a broadcast's bytes`() throws {
        var options = WebSocketLoopOptions()
        options.compression = PerMessageDeflate()
        var loop = try WebSocketLoop(options), notes = Notes(), descriptors: [Int32] = [], ids: [WebSocketID] = []
        let port = try loop.listen(on: .loopback(v6: false, port: 0))
        defer { for descriptor in descriptors { close(descriptor) } }
        let anew = "; server_no_context_takeover", offers = [anew, "; server_max_window_bits=9" + anew, "", nil]
        // Every kind after every kind, and the first kind first.
        let kinds = [0, 0, 1, 0, 2, 0, 3, 1, 1, 2, 1, 3, 2, 2, 3, 3, 0]
        for (index, kind) in kinds.enumerated() {
            try descriptors.append(WebSocketScript.connection(to: port))
            let offer = offers[kind].map { "Sec-WebSocket-Extensions: permessage-deflate\($0)\r\n" } ?? ""
            WebSocketScript.say(WebSocketScript.head.dropLast(2) + Array((offer + "\r\n").utf8), to: descriptors[index])
            while notes.lines.count <= index { loop.turn(&notes) }
            ids.append(notes.opened!)
            var head: [UInt8] = []
            while head.suffix(4) != Array("\r\n\r\n".utf8) { try head += #require(WebSocketScript.hear(1, from: descriptors[index])) }
        }
        var random = SplitMix64(seed: 5)
        // (Repeated from farther back than the small window; nothing to be gained; too short to try.)
        let line = (0..<1_000).map { _ in UInt8.random(in: 0x20..<0x7F, using: &random) }
        let messages = [line + line + line, (0..<700).map { _ in UInt8.random(in: 0...255, using: &random) }, Array(line[..<20])]
        for message in messages {
            var alone: [[UInt8]] = []
            for (id, descriptor) in zip(ids, descriptors) {
                loop.sockets.send(message.span.bytes, as: .binary, to: id)
                loop.turn(until: WebSocketScript.past, &notes)
                try alone.append(frame(from: descriptor))
            }
            loop.sockets.sendToAll(message.span.bytes, as: .binary)
            loop.turn(until: WebSocketScript.past, &notes)
            for (index, descriptor) in descriptors.enumerated() {
                let bytes = try frame(from: descriptor)
                // (With history the second is made of the first.)
                #expect(kinds[index] == 2 || bytes == alone[index], "peer \(index)")
            }
        }
    }

    /// A server's whole frame, header and all.
    private func frame(from descriptor: Int32) throws -> [UInt8] {
        var header = try #require(WebSocketScript.hear(2, from: descriptor))
        if header[1] == 126 { try header += #require(WebSocketScript.hear(2, from: descriptor)) }
        let byteCount = header.count == 2 ? Int(header[1]) : Int(header[2]) << 8 | Int(header[3])
        return try header + #require(WebSocketScript.hear(byteCount, from: descriptor))
    }

    /// Peers that compress each in their own way get the same message, in whatever order they are, and without one that's closing.
    @Test func `a broadcast to all kinds`() throws {
        var anew = PerMessageDeflate.withoutHistory, options = WebSocketLoopOptions()
        options.compression = PerMessageDeflate()
        var kinds: [PerMessageDeflate?] = [anew, PerMessageDeflate(), nil]
        anew.clientWindowBits = 9
        kinds.append(anew)
        anew.clientWindowBits = 15
        anew.minimumByteCount = 1_500
        kinds.append(anew)
        // Every kind after every kind, each first once.
        let order = [0, 0, 1, 0, 2, 0, 3, 0, 4, 1, 1, 2, 1, 3, 1, 4, 2, 2, 3, 2, 4, 3, 3, 4, 4]
        let line = String(decoding: (0..<1_000).map { UInt8($0 * 7_919 % 89 + 33) }, as: UTF8.self), messages = [line, line + line, "short", line + line, line]
        for first in 0..<kinds.count {
            var loop = try WebSocketLoop(), notes = Notes(), ids: [WebSocketID] = []
            let server = try WebSocketTests.Server(options)
            for kind in order {
                var client = WebSocketClientOptions()
                client.compression = kinds[(kind + first) % kinds.count]
                try ids.append(loop.adopt(self.client(server.port, client)))
            }
            // (All but the first are told that they're not alone, some with the handshake: a turn that waited after those would be one for nothing.)
            while notes.lines.count < ids.count - 1 { loop.turn(until: WebSocketScript.past, &notes) }
            notes.lines = []
            for (index, message) in messages.enumerated() {
                // (One that has said goodbye, the first and then ones in the middle, is still there until the other end has too.)
                loop.sockets.close(ids[index * 6])
                loop.sockets.sendToAll(message)
                while notes.lines.count < ids.count { loop.turn(&notes) }
                let left = ids.count - index - 1
                #expect(notes.lines.count(where: { $0 == message }) == left, "round \(index) of \(first)")
                notes.lines = [String](repeating: "gone", count: index + 1)
            }
            for id in ids { loop.sockets.close(id) }
            while loop.sockets.count > 0 { loop.turn(&notes) }
            _ = server.stop()
        }
    }

    /// A message that comes a byte now and then has its time, and one after another as long as they like.
    @Test func `a message without end`() throws {
        var options = WebSocketLoopOptions()
        options.messageTimeout = .seconds(100)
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
        WebSocketScript.say(Array(message.dropFirst(3)) + Self.beginning(of: 1 << 20, sending: 1_000), to: descriptor)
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
        options.messageTimeout = .seconds(100)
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
        options.handshakeTimeout = .seconds(7_200)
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
        options.idleTimeout = .seconds(10)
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
        options.idleTimeout = .seconds(10)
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
        struct Count: WebSocketHandler {
            // (A value without a size has no address of its own: ThreadSanitizer takes an `inout` of one for changes of whatever is there, and crashes.)
            let size: UInt8 = 0
            mutating func didReceive(_: WebSocketMessage, from _: WebSocketID, _: inout WebSocketSet) {}
        }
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
        options.context = ConnectionContext()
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
