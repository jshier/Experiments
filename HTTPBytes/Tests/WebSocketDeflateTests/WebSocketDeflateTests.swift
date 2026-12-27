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
}
