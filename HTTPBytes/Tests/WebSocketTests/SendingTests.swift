import Bytes
import BytesTestSupport
import Synchronization
import Testing
import WebSocket

struct WebSocketSendingTests {
    private static let hello = Array("Hello".utf8)

    /// A client whose keys are the RFC's.
    private static func client(options: WebSocketOptions = WebSocketOptions()) -> WebSocketConnection {
        WebSocketConnection(role: .client, options: options) { keys in
            for offset in 0..<keys.byteCount { keys.storeBytes(of: testKey[offset % 4], toByteOffset: offset, as: UInt8.self) }
        }
    }

    @Test func `the RFC's examples`() throws {
        var client = Self.client(), server = WebSocketConnection(role: .server)
        try client.send("Hello")
        #expect(output(of: &client) == [0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58])
        try server.send("Hello")
        #expect(output(of: &server) == [0x81, 0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F])
        try server.sendFragment(Array("Hel".utf8).span.bytes, as: .text, isLast: false)
        try server.sendPing(Self.hello.span.bytes)
        #expect(throws: WebSocketSendError.unfinishedMessage) { try server.send("no") }
        try server.sendFragment(Array("lo".utf8).span.bytes, as: .text, isLast: true)
        #expect(output(of: &server) == [0x01, 0x03, 0x48, 0x65, 0x6C] + frame(0x89, Self.hello) + [0x80, 0x02, 0x6C, 0x6F])
    }

    /// Both roles, every length around a vector's and a header's, one after another in one queue.
    @Test func `lengths`() throws {
        var client = Self.client(), server = WebSocketConnection(role: .server), expected: (client: [UInt8], server: [UInt8]) = ([], [])
        for count in Array(0...300) + [65_534, 65_535, 65_536, 65_537, 100_001] {
            let payload = SampleBytes.random(count, seed: UInt64(count))
            try client.send(payload.span.bytes, as: .binary)
            expected.client += frame(0x82, payload, mask: testKey)
            try server.send(payload.span.bytes, as: .binary)
            expected.server += frame(0x82, payload)
        }
        #expect(output(of: &client) == expected.client)
        #expect(output(of: &server) == expected.server)
    }

    /// 1,000 frames, no key twice: from the system, or as they're given, in order.
    @Test func `masking keys`() throws {
        var client = WebSocketConnection(role: .client), keys: Set<[UInt8]> = []
        for _ in 0..<1_000 {
            try client.send(([1] as [UInt8]).span.bytes, as: .binary)
            keys.insert(Array(output(of: &client)[2..<6]))
        }
        #expect(keys.count > 990)

        // Those of a source of one's own, in order, none left out and none twice, however many are drawn at a time.
        let drawn = Mutex<UInt32>(0)
        var given = WebSocketConnection(role: .client) { keys in
            for offset in stride(from: 0, to: keys.byteCount, by: 4) {
                keys.storeBytes(of: drawn.withLock { $0 += 1; return $0 }.littleEndian, toByteOffset: offset, as: UInt32.self)
            }
        }
        #expect(drawn.withLock { $0 } == 0)
        for key in 1...3_000 as ClosedRange<UInt32> {
            try given.sendPing()
            let sent = output(of: &given)
            if [UInt8](sent[2..<6]) != withUnsafeBytes(of: key.littleEndian, Array.init) { Issue.record("frame \(key)") }
        }
    }

    /// Payloads that stay the caller's, between those that are copied, sent in pieces of any size.
    @Test func `in place`() throws {
        let body = SampleBytes.random(200_000)
        for size in [1, 7, 4_096, 70_000, 1_000_000] {
            var server = WebSocketConnection(role: .server), expected = frame(0x81, Self.hello)
            try server.send("Hello")
            #expect(try server.sendInPlace(byteCount: 70_000, as: .binary))
            expected += frame(0x82, Array(body[..<70_000]))
            #expect(try server.sendInPlace(byteCount: 0, as: .binary))
            expected += frame(0x82)
            #expect(try server.sendInPlace(byteCount: 100, as: .text, isLast: false))
            expected += frame(0x01, Array(body[70_000..<70_100]))
            try server.sendPing(([9] as [UInt8]).span.bytes)
            expected += frame(0x89, [9])
            #expect(try server.sendInPlace(byteCount: 129_900, as: .text, isLast: true))
            expected += frame(0x80, Array(body[70_100...]))
            try server.send("Hello")
            expected += frame(0x81, Self.hello)
            #expect(server.outputByteCount == expected.count)

            var sent: [UInt8] = [], bodySent = 0
            while server.hasOutput {
                // As `sendmsg` would: from the first segments, as much as fits.
                var piece: [UInt8] = [], bodyStart = bodySent
                for index in 0..<server.segmentCount where piece.count < size {
                    let segment = server.segment(at: index)
                    piece += [UInt8](copying: segment.bytes)
                    piece += body[bodyStart..<bodyStart + segment.callerByteCount]
                    bodyStart += segment.callerByteCount
                }
                let count = size == 1 ? min(piece.count, sent.count < 30 ? 1 : 997) : min(piece.count, size)
                sent += piece[..<count]
                bodySent += server.didSend(count)
            }
            #expect(sent == expected)
            #expect(bodySent == body.count)
        }
        var full = WebSocketConnection(role: .server)
        for _ in 0..<16 { #expect(try full.sendInPlace(byteCount: 10, as: .binary)) }
        #expect(try !full.sendInPlace(byteCount: 10, as: .binary, isLast: false))
        // Nothing was begun.
        try full.send("whole")
    }

    // MARK: - Control frames

    @Test func `pings are answered, and the last one if there are too many`() {
        var server = WebSocketConnection(role: .server)
        // Fifty small ones: each has its answer.
        let pings = (UInt8(1)...50).map { frame(0x89, [$0], mask: testKey) }
        #expect(receive(Array(pings.joined()), by: &server, sending: false).items.count == 50)
        #expect(output(of: &server) == Array((UInt8(1)...50).map { frame(0x8A, [$0]) }.joined()))
        #expect(server.hasOutput == false)

        // A hundred large ones: 2 KB of answers at most, and the latest once all of those are sent.
        let large = (UInt8(1)...100).map { [UInt8](repeating: $0, count: 125) }
        #expect(receive(Array(large.map { frame(0x89, $0, mask: testKey) }.joined()), by: &server, sending: false).items.count == 100)
        let first = Array(large.prefix(17).map { frame(0x8A, $0) }.joined())
        #expect(server.outputByteCount == first.count)
        #expect(server.didSend(first.count - 1) == 0)
        #expect(server.outputByteCount == 1)
        #expect(server.didSend(1) == 0)
        #expect(output(of: &server) == frame(0x8A, large[99]))
        #expect(server.hasOutput == false)
        #expect(receive(pings[6], by: &server, sending: false).items == [.ping([7])])
        #expect(output(of: &server) == frame(0x8A, [7]))

        var options = WebSocketOptions()
        options.answersPings = false
        var silent = WebSocketConnection(role: .server, options: options)
        #expect(receive(pings[0], by: &silent, sending: false).items == [.ping([1])])
        #expect(silent.hasOutput == false)
    }

    @Test func `a pong behind a payload in place`() throws {
        var server = WebSocketConnection(role: .server)
        #expect(try server.sendInPlace(byteCount: 1_000, as: .binary))
        _ = receive(frame(0x89, [1], mask: testKey) + frame(0x89, [2], mask: testKey), by: &server, sending: false)
        #expect(server.didSend(1_004) == 1_000)
        #expect(output(of: &server) == frame(0x8A, [1]) + frame(0x8A, [2]))
    }

    @Test func `closing`() throws {
        // This end first.
        var client = Self.client()
        client.close(.goingAway, reason: Array("bye".utf8).span.bytes)
        client.close(.normal)
        #expect(client.hasSentClose && !client.isClosed)
        #expect(throws: WebSocketSendError.closing) { try client.send("late") }
        #expect(throws: WebSocketSendError.closing) { try client.sendPing() }
        #expect(throws: WebSocketSendError.closing) { try client.sendFragment(RawSpan(), as: .text, isLast: true) }
        #expect(output(of: &client) == frame(0x88, close(1001, "bye"), mask: testKey))
        // Messages come until the peer closes too; pings aren't answered any more.
        #expect(receive(frame(0x81, Self.hello) + frame(0x89), by: &client).items == [.message(.text, Self.hello, isCompressed: false), .ping([])])
        #expect(client.hasOutput == false)
        #expect(receive(frame(0x88, close(1001)) + [1, 2, 3], by: &client).items == [.close(1001, [])])
        #expect(client.isClosed && client.hasReceivedClose && client.failure == nil && !client.hasOutput)

        // The peer first: answered with its code, or none.
        var server = WebSocketConnection(role: .server)
        #expect(receive(frame(0x88, close(3_000, "x"), mask: testKey), by: &server, sending: false).items == [.close(3_000, Array("x".utf8))])
        #expect(output(of: &server) == frame(0x88, close(3_000)))
        #expect(server.isClosed == true)
        var other = WebSocketConnection(role: .server)
        #expect(receive(frame(0x88, mask: testKey), by: &other, sending: false).items == [.close(nil, [])])
        #expect(output(of: &other) == frame(0x88))

        // Within a message, and with a reason cut at a character.
        var wordy = WebSocketConnection(role: .server)
        try wordy.sendFragment(Self.hello.span.bytes, as: .text, isLast: false)
        wordy.close(.normal, reason: Array(String(repeating: "é", count: 80).utf8).span.bytes)
        #expect(output(of: &wordy) == frame(0x01, Self.hello) + frame(0x88, close(1000, String(repeating: "é", count: 61))))
    }

    // MARK: - Both ends

    /// Two connections that talk to each other in pieces: every message arrives, in order.
    @Test func `both roles`() throws {
        var generator = SplitMix64(seed: 9)
        var client = WebSocketConnection(role: .client), server = WebSocketConnection(role: .server)
        var sent: (client: [Received.Item], server: [Received.Item]) = ([], []), received: (client: [Received.Item], server: [Received.Item]) = ([], [])
        for _ in 0..<500 {
            for isClient in [true, false] {
                let kind: WebSocketMessageKind = Bool.random(using: &generator) ? .text : .binary
                let count = [0, 3, 16, 125, 126, 1_000, 70_000].randomElement(using: &generator)!
                let payload = kind == .text ? SampleBytes.text(count, seed: generator.next()) : SampleBytes.random(count, seed: generator.next())
                let cut = Int.random(in: 0...payload.count, using: &generator), isWhole = Bool.random(using: &generator)
                func send(_ connection: inout WebSocketConnection) throws {
                    if isWhole { return try connection.send(payload.span.bytes, as: kind) }
                    try connection.sendFragment(payload.span.bytes.extracting(..<cut), as: kind, isLast: false)
                    try connection.sendPing()
                    try connection.sendFragment(payload.span.bytes.extracting(cut...), as: kind, isLast: true)
                }
                if isClient { try send(&client) } else { try send(&server) }
                let item = Received.Item.message(kind, payload, isCompressed: false)
                if isClient { sent.client.append(item) } else { sent.server.append(item) }
            }
            let fromClient = output(of: &client), fromServer = output(of: &server)
            // (Whole messages end with every round: `receive` keeps parts only within a call.)
            let pieces = [Int.random(in: 1...5_000, using: &generator)]
            received.server += receive(fromClient, pieces: pieces, by: &server, sending: false).items.filter { if case .message = $0 { true } else { false } }
            received.client += receive(fromServer, pieces: pieces, by: &client, sending: false).items.filter { if case .message = $0 { true } else { false } }
        }
        #expect(received.server == sent.client)
        #expect(received.client == sent.server)
        client.close()
        #expect(receive(output(of: &client), by: &server).items.last == .close(1000, []))
        #expect(server.isClosed && client.failure == nil && server.failure == nil)
    }

    @Test func `memory given back`() throws {
        var server = WebSocketConnection(role: .server)
        try server.send("Hello")
        server.releaseMemory()
        #expect(output(of: &server) == frame(0x81, Self.hello))
        server.releaseMemory()
        try server.send("Hello")
        #expect(output(of: &server) == frame(0x81, Self.hello))
    }

    /// A client's keys go too: none of those left is used, and the next are drawn a small batch first.
    @Test func `keys given back`() throws {
        let drawn = Mutex<[Int]>([])
        var client = WebSocketConnection(role: .client, maskingKeys: { keys in
            let batch = drawn.withLock { drawn in
                drawn.append(keys.byteCount)
                return UInt8(drawn.count)
            }
            for offset in 0..<keys.byteCount { keys.storeBytes(of: batch, toByteOffset: offset, as: UInt8.self) }
        })
        // (The first batch is 64 keys, the next 256.)
        for _ in 0..<65 { try client.send("Hello") }
        _ = output(of: &client)
        client.releaseMemory()
        client.releaseMemory()
        try client.send("Hello")
        #expect(drawn.withLock(\.self) == [256, 1_024, 256])
        #expect(output(of: &client) == frame(0x81, Self.hello, mask: [3, 3, 3, 3]))
    }

    /// What waits isn't given back: a pong for the latest of many pings, and payloads in place.
    @Test(arguments: [false, true]) func `memory given back while something waits`(isReleased: Bool) throws {
        var server = WebSocketConnection(role: .server)
        for round in UInt8(0)..<3 {
            let large = (UInt8(1)...30).map { [UInt8](repeating: $0 + round, count: 125 - Int(round)) }
            for payload in large {
                #expect(receive(frame(0x89, payload, mask: testKey), by: &server, sending: false).items == [.ping(payload)])
                if isReleased { server.releaseMemory() }
            }
            // 2 KB of answers, and then the latest alone.
            #expect(output(of: &server) == Array(large.prefix(17).map { frame(0x8A, $0) }.joined()))
            #expect(output(of: &server) == frame(0x8A, large[29]))
            for count in [3, 5] {
                #expect(try server.sendInPlace(byteCount: count, as: .binary))
                if isReleased { server.releaseMemory() }
            }
            #expect(server.segmentCount == 2 && server.didSend(5) == 3)
            if isReleased { server.releaseMemory() }
            #expect(server.segmentCount == 1 && server.didSend(7) == 5 && !server.hasOutput)
            if isReleased {
                server.releaseMemory()
                #expect(server.outputHeldByteCount == 0)
            }
        }
    }

    /// A server has one for every client: what few connections need isn't in it.
    @Test func `size`() { #expect(MemoryLayout<WebSocketConnection>.stride <= 528) }

    /// The loop in the documentation, with arrays for sockets: what's sent when the peer closes, or breaks a rule.
    @Test(arguments: [
        (close(1000), nil, close(1000)), ([], nil, []), (close(4001, "bye"), nil, close(4001)),
        (close(1000), WebSocketError.reservedBits, close(1002)), (close(1000), .invalidText, close(1007)),
    ] as [([UInt8], WebSocketError?, [UInt8])]) func `the Close is sent before the loop ends`(received: [UInt8], error: WebSocketError?, sent: [UInt8]) throws {
        let hello = frame(0x81, Self.hello)
        let input = switch error {
        case nil: hello + frame(0x88, received)
        case .invalidText: hello + frame(0x81, [0xFF])
        default: hello + frame(0xB1)
        }
        var connection = WebSocketConnection(role: .client), inputs = [input], sentBytes: [UInt8] = [], thrown: WebSocketError?, messages = 0
        while true {
            while connection.hasOutput { sentBytes += output(of: &connection) }
            if connection.isClosed { break }
            let next = inputs.popLast()
            let buffer = try #require(next, "waits for more, and would forever")
            var bytes = buffer.span.bytes
            do throws(WebSocketError) {
                loop: while true {
                    switch try connection.next(in: &bytes) {
                    case .message: messages += 1
                    case .ping, .pong, .close: break
                    case .needsMore: break loop
                    }
                }
            } catch { thrown = error }
        }
        #expect(messages == 1 && thrown == error)
        #expect(sentBytes[0] == 0x88 && Int(sentBytes[1]) == 0x80 | sent.count)
        #expect(zip(sentBytes[6...], 0...).map { byte, index in byte ^ sentBytes[2 + index % 4] } == sent)
    }

    /// The answers that are given for one, given by hand: the same bytes.
    @Test func `pings answered by hand`() throws {
        var options = WebSocketOptions()
        options.answersPings = false
        var server = WebSocketConnection(role: .server, options: options)
        for payload in [[1, 2, 3], [4], [5, 6]] as [[UInt8]] {
            #expect(receive(frame(0x89, payload, mask: testKey), by: &server, sending: false).items == [.ping(payload)])
            // A later header's first byte changes nothing yet.
            #expect(receive([0x89], by: &server, sending: false).items == [])
            try server.answerPing()
            #expect(receive([0x80] + testKey, by: &server, sending: false).items == [.ping([])])
        }
        #expect(output(of: &server) == frame(0x8A, [1, 2, 3]) + frame(0x8A, [4]) + frame(0x8A, [5, 6]))
        #expect(server.hasOutput == false)
        server.close()
        #expect(receive(frame(0x89, [7], mask: testKey), by: &server).items == [.ping([7])])
        #expect(throws: WebSocketSendError.closing) { try server.answerPing() }
    }
}
