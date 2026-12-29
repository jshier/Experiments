import Bytes
import BytesTestSupport
import Testing
import WebSocket
import WebSocketDeflate

@Suite struct WebSocketDeflateTests {
    // MARK: - Agreeing

    private func request(_ extensions: String) throws -> WebSocketUpgradeRequest {
        let head = """
        GET / HTTP/1.1\r
        Host: x\r
        Upgrade: websocket\r
        Connection: Upgrade\r
        Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r
        Sec-WebSocket-Version: 13\r
        Sec-WebSocket-Extensions: \(extensions)\r
        \r

        """
        var handshake = WebSocketServerHandshake()
        let bytes = Array(head.utf8)
        return try #require(try handshake.request(in: bytes.span.bytes))
    }

    private func parameters(_ offer: WebSocketExtension) -> String { offer.parameters.map { $0.name + ($0.value.map { "=" + $0 } ?? "") }.joined(separator: "; ") }

    @Test(arguments: [
        ("permessage-deflate", ""),
        ("permessage-deflate; client_max_window_bits", ""),
        ("permessage-deflate; client_max_window_bits=10; server_max_window_bits=9", "server_max_window_bits=9; client_max_window_bits=10"),
        ("permessage-deflate; server_max_window_bits=15", "server_max_window_bits=15"),
        ("permessage-deflate; server_no_context_takeover; client_no_context_takeover", "server_no_context_takeover; client_no_context_takeover"),
        ("permessage-deflate; server_max_window_bits=\"12\"", "server_max_window_bits=12"),
        // The first can't be had.
        ("permessage-deflate; server_max_window_bits=16, permessage-deflate; server_no_context_takeover", "server_no_context_takeover"),
        ("other, permessage-deflate; unknown, permessage-deflate", ""),
    ]) func answers(offers: String, expected: String) throws {
        let agreed = try #require(PerMessageDeflate().answer(to: request(offers)))
        #expect(parameters(agreed.response) == expected)
    }

    @Test(arguments: ["server_max_window_bits", "server_max_window_bits=7", "server_max_window_bits=08", "server_max_window_bits=x", "client_max_window_bits=16",
                      "server_no_context_takeover=1", "server_no_context_takeover; server_no_context_takeover", "client_max_window_bits; client_max_window_bits=9", "what"])
    func declines(parameters: String) throws {
        #expect(try PerMessageDeflate().answer(to: request("permessage-deflate; \(parameters)")) == nil)
    }

    /// What a server wants of its own accord. (A smaller client window only of a client that knows the parameter.)
    @Test func serversWishes() throws {
        var wanted = PerMessageDeflate.withoutHistory
        (wanted.clientWindowBits, wanted.serverWindowBits) = (9, 10)
        #expect(try parameters(#require(wanted.answer(to: request("permessage-deflate; client_max_window_bits"))).response)
            == "server_no_context_takeover; client_no_context_takeover; server_max_window_bits=10; client_max_window_bits=9")
        #expect(try parameters(#require(wanted.answer(to: request("permessage-deflate"))).response)
            == "server_no_context_takeover; client_no_context_takeover; server_max_window_bits=10")
    }

    private func response(_ extensions: String?, to wanted: PerMessageDeflate) throws(WebSocketUpgradeError) -> PerMessageDeflate? {
        var handshake = WebSocketClientHandshake(extensions: [wanted.offer], nonce: InlineArray { [UInt8]("the sample nonce".utf8)[$0] })
        let head = "HTTP/1.1 101 S\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"
            + (extensions.map { "Sec-WebSocket-Extensions: \($0)\r\n" } ?? "") + "\r\n"
        let bytes = Array(head.utf8)
        return try wanted.agreed(in: handshake.response(in: bytes.span.bytes)!)
    }

    @Test func clientsView() throws {
        let plain = PerMessageDeflate()
        #expect(parameters(plain.offer) == "client_max_window_bits")
        #expect(try response(nil, to: plain) == nil)
        #expect(try response("permessage-deflate", to: plain) == plain)
        let told = try #require(try response("permessage-deflate; client_no_context_takeover; client_max_window_bits=9; server_max_window_bits=11", to: plain))
        #expect(!told.clientKeepsHistory && told.serverKeepsHistory && told.clientWindowBits == 9 && told.serverWindowBits == 11)
        // More than the client said it would use isn't an answer.
        var modest = plain
        modest.clientWindowBits = 12
        #expect(throws: WebSocketUpgradeError.unofferedExtension) { _ = try response("permessage-deflate; client_max_window_bits=13", to: modest) }
        #expect(try response("permessage-deflate; client_max_window_bits=12", to: modest)?.clientWindowBits == 12)
        for wrong in ["client_max_window_bits", "server_max_window_bits=7", "x", "server_no_context_takeover=0"] {
            #expect(throws: WebSocketUpgradeError.unofferedExtension) { _ = try response("permessage-deflate; \(wrong)", to: plain) }
        }
        // What was asked has to be granted.
        var small = PerMessageDeflate.withoutHistory
        small.serverWindowBits = 10
        #expect(parameters(small.offer) == "server_no_context_takeover; client_no_context_takeover; server_max_window_bits=10; client_max_window_bits")
        for wrong in ["", "; server_no_context_takeover", "; server_max_window_bits=10", "; server_no_context_takeover; server_max_window_bits=11"] {
            #expect(throws: WebSocketUpgradeError.unofferedExtension) { _ = try response("permessage-deflate\(wrong)", to: small) }
        }
        #expect(try response("permessage-deflate; server_no_context_takeover; server_max_window_bits=9", to: small)?.serverWindowBits == 9)
    }

    // MARK: - Messages

    /// One end: a connection and its compression.
    private struct End: ~Copyable {
        var socket: WebSocketConnection, deflate: WebSocketDeflate, message = ByteBuffer(capacity: 0), scratch = ByteBuffer(capacity: 0), plain: [UInt8] = []

        init(_ role: WebSocketRole, _ agreed: PerMessageDeflate, maximum: Int = 1 << 20) {
            var options = WebSocketOptions()
            options.allowsCompressedMessages = true
            socket = WebSocketConnection(role: role, options: options)
            deflate = WebSocketDeflate(agreed, role: role, maximumMessageByteCount: maximum)
        }

        mutating func send(_ text: String) throws -> [UInt8] {
            let payload = Array(text.utf8)
            try deflate.send(payload.span.bytes, as: .text, on: &socket, scratch: &scratch)
            return output()
        }

        mutating func output() -> [UInt8] {
            var result: [UInt8] = []
            while socket.hasOutput {
                let bytes = [UInt8](copying: socket.segment(at: 0).bytes)
                socket.didSend(bytes.count)
                result += bytes
            }
            return result
        }

        /// The messages in `bytes`, given in pieces. (Of a client, whose bytes aren't unmasked in place.)
        mutating func receive(_ bytes: [UInt8], cut: Int = .max) throws(WebSocketError) -> [String] {
            var result: [String] = []
            for start in stride(from: 0, to: bytes.count, by: min(cut, bytes.count)) {
                var piece = bytes.span.bytes.extracting(start..<min(bytes.count, start + min(cut, bytes.count)))
                reading: while true {
                    switch try socket.next(in: &piece) {
                    case let .message(part):
                        guard part.isCompressed else {
                            if part.isFirst { plain = [] }
                            plain += [UInt8](copying: part.bytes)
                            if part.isLast { result.append(String(decoding: plain, as: UTF8.self)) }
                            continue
                        }
                        if try deflate.open(part, into: &message, &socket) { result.append(String(validUTF8PrefixOf: message.unread)) }
                    case .needsMore: break reading
                    default: continue
                    }
                }
            }
            return result
        }
    }

    @Test(arguments: [PerMessageDeflate(), .withoutHistory], [1, 7, 4_096]) func roundTrips(agreed: PerMessageDeflate, cut: Int) throws {
        var server = End(.server, agreed), client = End(.client, agreed), random = SplitMix64(seed: 3)
        for index in 0..<40 {
            let text = (0..<Int(random.next() % 200)).map { _ in ["alpha", "beta", "grüße", "{\"id\":", "1234"][Int(random.next() % 5)] }.joined(separator: " ")
            #expect(try client.receive(server.send(text), cut: cut) == [text], "message \(index)")
            if index % 10 == 9 {
                server.deflate.releaseMemory()
                client.deflate.releaseMemory()
            }
        }
    }

    /// A message that couldn't be sent isn't in the history the next refers to.
    @Test func refusedSends() throws {
        var server = End(.server, PerMessageDeflate()), client = End(.client, PerMessageDeflate())
        let first = String(repeating: "one, two, three. ", count: 20), second = String(repeating: "four, five, six. ", count: 20)
        #expect(try client.receive(server.send(first)) == [first])
        try server.socket.sendFragment(("be" as StaticString).bytes, as: .text, isLast: false)
        let canSend = server.socket.canSendMessage
        #expect(!canSend)
        #expect(throws: WebSocketSendError.unfinishedMessage) { _ = try server.send(second) }
        try server.socket.sendFragment(("gun" as StaticString).bytes, as: .text, isLast: true)
        #expect(try client.receive(server.output()) == ["begun"])
        for text in [second, first, second] { #expect(try client.receive(server.send(text)) == [text]) }
    }

    /// What an end's own messages are compressed with: its role's half of the agreement.
    @Test func sending() {
        var agreed = PerMessageDeflate()
        (agreed.level, agreed.minimumByteCount, agreed.clientWindowBits, agreed.serverWindowBits, agreed.clientKeepsHistory) = (2, 100, 9, 10, false)
        let client = WebSocketDeflate(agreed, role: .client, maximumMessageByteCount: 1_000).sending, server = WebSocketDeflate(agreed, role: .server, maximumMessageByteCount: 1_000).sending
        #expect(client.level == 2 && client.minimumByteCount == 100 && client.windowBits == 9 && !client.keepsHistory)
        #expect(server.level == 2 && server.minimumByteCount == 100 && server.windowBits == 10 && server.keepsHistory)
        // The other end's half, and how large a message may be, make no difference.
        agreed.clientWindowBits = 15
        #expect(WebSocketDeflate(agreed, role: .server, maximumMessageByteCount: 2_000).sending == server && client != server)
    }

    /// A message for all, compressed for the first of those that compress alike: each gets what it would have got by itself.
    @Test func compressedOnce() throws {
        var first = End(.server, .withoutHistory), second = End(.server, .withoutHistory), alone = End(.server, .withoutHistory)
        #expect(first.deflate.sending == second.deflate.sending)
        var random = SplitMix64(seed: 7)
        let messages = [String(repeating: "one, two, three. ", count: 20), "short", String((0..<80).map { _ in Character(UnicodeScalar(UInt8(33 + random.next() % 94))) })]
        for (message, isCompressed) in zip(messages, [true, false, false]) {
            let payload = Array(message.utf8)
            let wasCompressed = try first.deflate.send(payload.span.bytes, as: .text, on: &first.socket, scratch: &first.scratch)
            #expect(wasCompressed == isCompressed)
            if wasCompressed { try second.socket.send(first.scratch.unread, as: .text, isCompressed: true) } else { try second.socket.send(payload.span.bytes, as: .text) }
            let expected = try alone.send(message)
            #expect(first.output() == expected && second.output() == expected)
        }
    }

    /// RFC 7692 §7.2.3: "Hello" as one frame, in two, in a stored block, with a final block, and again from history.
    @Test func examples() throws {
        var client = End(.client, PerMessageDeflate())
        #expect(try client.receive([0xC1, 0x07, 0xF2, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00]) == ["Hello"])
        #expect(try client.receive([0x41, 0x03, 0xF2, 0x48, 0xCD, 0x80, 0x04, 0xC9, 0xC9, 0x07, 0x00]) == ["Hello"])
        #expect(try client.receive([0xC1, 0x05, 0xF2, 0x00, 0x11, 0x00, 0x00]) == ["Hello"])
        #expect(try client.receive([0xC1, 0x0B, 0x00, 0x05, 0x00, 0xFA, 0xFF, 0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x00]) == ["Hello"])
        #expect(try client.receive([0xC1, 0x08, 0xF3, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00, 0x00]) == ["Hello"])
        #expect(try client.receive([0x81, 0x02, 0x68, 0x69]) == ["hi"], "one that isn't compressed")
    }

    /// What can't be opened ends the connection, and says why.
    @Test func failures() throws {
        var bomb = End(.client, PerMessageDeflate(), maximum: 10_000), sender = End(.server, PerMessageDeflate())
        let large = try sender.send(String(repeating: "a", count: 10_001))
        #expect(large.count < 100)
        #expect(throws: WebSocketError.messageTooBig) { _ = try bomb.receive(large) }
        #expect(bomb.socket.failure == .messageTooBig && bomb.socket.hasOutput)

        var exact = End(.client, PerMessageDeflate(), maximum: 10_001), again = End(.server, PerMessageDeflate())
        #expect(try exact.receive(again.send(String(repeating: "a", count: 10_001))).first?.utf8.count == 10_001)

        var corrupt = End(.client, PerMessageDeflate())
        #expect(throws: WebSocketError.invalidCompression) { _ = try corrupt.receive([0xC1, 0x03, 0xFF, 0xFF, 0xFF]) }
        #expect(corrupt.socket.hasOutput && corrupt.socket.failure == .invalidCompression)
        corrupt.deflate.releaseMemory()

        // Matches of 258 bytes in a block without an end, in two frames: the last fills what the decoder keeps of its input.
        for last in 376...382 {
            var hostile = End(.client, PerMessageDeflate())
            let start: [UInt8] = [0x41, 15, 0xEC, 0xC0, 0x81, 0, 0, 0, 0, 0x80, 0x20, 0xD6, 0xFD, 0x25, 0x16, 0xA9, 0]
            #expect(throws: WebSocketError.invalidCompression) {
                _ = try hostile.receive(start + [0x80, 126, UInt8(last >> 8), UInt8(last & 0xFF)] + [UInt8](repeating: 0, count: last))
            }
        }

        // No limit is one too.
        var unlimited = End(.client, PerMessageDeflate(), maximum: .max)
        #expect(try unlimited.receive([0xC1, 0x07, 0xF2, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00]) == ["Hello"])

        // A stored block of one byte that isn't UTF-8: in a text, and in one that's binary.
        let stored: [UInt8] = [0x00, 0x01, 0x00, 0xFE, 0xFF, 0xFF, 0x00]
        var text = End(.client, PerMessageDeflate()), binary = End(.client, PerMessageDeflate())
        #expect(throws: WebSocketError.invalidText) { _ = try text.receive([0xC1, 7] + stored) }
        #expect(try binary.receive([0xC2, 7] + stored).count == 1)
    }

    // MARK: - Coders that are lent

    /// An end that borrows its coders, beside one with its own: both are given the same, and have to say the same.
    private struct Pair: ~Copyable {
        var own: End, borrowing: End

        init(_ role: WebSocketRole, _ agreed: PerMessageDeflate, maximum: Int = 1 << 20) {
            own = End(role, agreed, maximum: maximum)
            borrowing = End(role, agreed, maximum: maximum)
        }

        mutating func send(_ text: String, _ coders: inout WebSocketDeflateCoders) throws -> [UInt8] {
            let expected = try own.send(text), payload = Array(text.utf8)
            try borrowing.deflate.send(payload.span.bytes, as: .text, on: &borrowing.socket, scratch: &borrowing.scratch, lending: &coders)
            #expect(borrowing.output() == expected)
            return expected
        }

        /// One frame; the message, once it's whole.
        @discardableResult
        mutating func receive(_ frame: [UInt8], _ coders: inout WebSocketDeflateCoders) throws -> String? {
            var expected: String?, expectedError: WebSocketError?, message: String?
            do throws(WebSocketError) { expected = try own.receive(frame).first } catch { expectedError = error }
            var bytes = frame.span.bytes
            do throws(WebSocketError) {
                while case let .message(part) = try borrowing.socket.next(in: &bytes) {
                    guard part.isCompressed else {
                        message = String(validUTF8PrefixOf: part.bytes)
                        continue
                    }
                    if try borrowing.deflate.open(part, into: &borrowing.message, &borrowing.socket, lending: &coders) { message = String(validUTF8PrefixOf: borrowing.message.unread) }
                }
            } catch {
                #expect(error == expectedError)
                throw error
            }
            #expect(expectedError == nil && message == expected)
            return message
        }

        /// A message's frames.
        mutating func receive(_ frames: [[UInt8]], _ coders: inout WebSocketDeflateCoders) throws -> String? {
            var message: String?
            for frame in frames {
                #expect(message == nil)
                message = try receive(frame, &coders)
            }
            return message
        }
    }

    /// A message in frames of `count` bytes, as a server without history sends it.
    private func frames(_ text: String, _ count: Int, _ agreed: PerMessageDeflate = .withoutHistory) throws -> [[UInt8]] {
        var sender = End(.server, agreed)
        let whole = try sender.send(text), payload = Array(whole[(whole[1] < 126 ? 2 : 4)...])
        #expect(whole[0] == 0xC1, "a compressed text")
        return stride(from: 0, to: payload.count, by: count).map { start in
            let part = payload[start..<min(payload.count, start + count)]
            return [(start == 0 ? 0x41 : 0) | (part.endIndex == payload.count ? 0x80 : 0), UInt8(part.count)] + part
        }
    }

    private func text(_ seed: UInt64, _ count: Int = 60) -> String {
        var random = SplitMix64(seed: seed)
        return (0..<count).map { _ in ["alpha", "beta", "grüße", "{\"id\":", "\(random.next() % 1_000)"][Int(random.next() % 5)] }.joined(separator: " ")
    }

    /// Connections that take turns, with every agreement, have what they'd have with coders of their own; and those are few.
    @Test func takingTurns() throws {
        var coders = WebSocketDeflateCoders()
        var agreements: [PerMessageDeflate] = [.withoutHistory, .withoutHistory, PerMessageDeflate()]
        agreements[1].serverWindowBits = 9
        var mixed = PerMessageDeflate()
        (mixed.serverKeepsHistory, mixed.level) = (false, 3)
        agreements.append(mixed)
        mixed.serverKeepsHistory = true
        mixed.clientKeepsHistory = false
        agreements.append(mixed)
        var servers = UniqueArray<Pair>(), clients = UniqueArray<Pair>()
        for index in 0..<10 {
            servers.append(Pair(.server, agreements[index % 5]))
            clients.append(Pair(.client, agreements[index % 5]))
        }
        for index in 0..<60 {
            let message = text(UInt64(index), 1 + index * 7), end = index % 10
            #expect(try clients[end].receive(servers[end].send(message, &coders), &coders) == message)
        }
        // Encoders: levels 1 and 3 with 15 bits, and 1 with 9. Decoders: 15 bits, and 9.
        #expect(coders.encoderCount == 3 && coders.decoderCount == 2)
        coders.releaseMemory()
        #expect(coders.encoderCount == 0 && coders.decoderCount == 0)
        #expect(try clients[0].receive(servers[0].send(text(1), &coders), &coders) == text(1))
    }

    /// Messages in frames that alternate: each keeps its decoder to the last.
    @Test func interleavedFragments() throws {
        var coders = WebSocketDeflateCoders(), first = Pair(.client, .withoutHistory), second = Pair(.client, .withoutHistory)
        for round in 0..<4 {
            let texts = [text(UInt64(round)), text(UInt64(round) + 100)], count = [5, 40, 1, 60][round]
            let one = try frames(texts[0], count), other = try frames(texts[1], count)
            var messages: [String?] = [nil, nil]
            for index in 0..<max(one.count, other.count) {
                if index < one.count { messages[0] = try first.receive(one[index], &coders) }
                if index < other.count { messages[1] = try second.receive(other[index], &coders) }
                #expect(index > 0 || coders.decoderCount == 0, "both are in use")
            }
            #expect(messages == texts && coders.decoderCount == 2)
        }
    }

    /// A connection that ends within a message, or for one, leaves nothing of it to the next.
    @Test func endingWithinAMessage() throws {
        var coders = WebSocketDeflateCoders()
        let cut = try frames(text(1), 40), next = text(2)
        for isBroken in [false, true] {
            var ended = Pair(.client, .withoutHistory)
            try ended.receive(cut[0], &coders)
            #expect(coders.decoderCount == 0)
            if isBroken {
                #expect(throws: WebSocketError.invalidCompression) { try ended.receive([0x80, 0x03, 0xFF, 0xFF, 0xFF], &coders) }
            } else { coders.give(&ended.borrowing.deflate) }
            #expect(coders.decoderCount == 1)
            coders.give(&ended.borrowing.deflate)
            #expect(coders.decoderCount == 1, "given once")
            var other = Pair(.client, .withoutHistory)
            #expect(try other.receive(frames(next, 125), &coders) == next)
            #expect(try other.receive(cut, &coders) == text(1))
            #expect(coders.decoderCount == 1)
        }
    }

    /// A decoder has the limit of the connection that borrows it; and of coders for too many windows, those not used for longest go.
    @Test func windowsAndLimits() throws {
        var coders = WebSocketDeflateCoders(maximumCount: 2)
        let long = String(repeating: "a", count: 10_001), frame = try frames(long, 125)[0]
        for maximum in [1 << 20, 10_000, 10_001, 9_000, .max] {
            var client = Pair(.client, .withoutHistory, maximum: maximum)
            if maximum < 10_001 {
                #expect(throws: WebSocketError.messageTooBig) { try client.receive(frame, &coders) }
            } else { #expect(try client.receive(frame, &coders) == long) }
            #expect(coders.decoderCount == 1)
        }
        for bits in [9, 10, 15, 8, 15, 12, 9] {
            var agreed = PerMessageDeflate.withoutHistory
            agreed.serverWindowBits = bits
            var server = Pair(.server, agreed), client = Pair(.client, agreed)
            let message = text(UInt64(bits), 900)
            #expect(try client.receive(server.send(message, &coders), &coders) == message)
        }
        #expect(coders.encoderCount == 2 && coders.decoderCount == 2)
    }
}
