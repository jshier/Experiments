import Bytes
import BytesTestSupport
import HTTP1
import HTTPBytes
import Testing
import WebSocket

struct WebSocketUpgradeTests {
    /// RFC 6455 §1.3's nonce.
    private static let nonce: InlineArray<16, UInt8> = [0x74, 0x68, 0x65, 0x20, 0x73, 0x61, 0x6D, 0x70, 0x6C, 0x65, 0x20, 0x6E, 0x6F, 0x6E, 0x63, 0x65]
    private static let request = """
    GET /chat HTTP/1.1\r\nHost: server.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r
    Origin: http://example.com\r\nSec-WebSocket-Protocol: chat, superchat\r\nSec-WebSocket-Version: 13\r\n\r\n
    """
    private static let response = """
    HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r
    Sec-WebSocket-Protocol: chat\r\n\r\n
    """

    private static func written(_ body: (inout AlignedBytesWriter) throws -> Void) rethrows -> String {
        var bytes = [UInt8](repeating: 0, count: 2_000)
        var span = bytes.mutableSpan
        var writer = AlignedBytesWriter(&span)
        try body(&writer)
        let count = writer.position.byteOffset
        return String(decoding: bytes[..<count], as: UTF8.self)
    }

    private static func read(_ text: String, _ handshake: WebSocketClientHandshake) throws -> WebSocketUpgradeResponse? {
        var handshake = handshake
        return try handshake.response(in: text.utf8Span.span.bytes)
    }

    private static func read(_ text: String) throws -> WebSocketUpgradeRequest? {
        var handshake = WebSocketServerHandshake()
        return try handshake.request(in: text.utf8Span.span.bytes)
    }

    @Test func `the RFC's handshake, both ends`() throws {
        let deflate = WebSocketExtension("permessage-deflate", [.init("client_max_window_bits"), .init("server_max_window_bits", "10")])
        let handshake = WebSocketClientHandshake(subprotocols: ["chat", "superchat"], extensions: [deflate], nonce: Self.nonce)
        var fields = HTTPFieldStore()
        try fields.append(.origin, value: ("http://example.com" as StaticString).bytes)
        let text = try Self.written { writer in
            try handshake.writeRequest(target: ("/chat" as StaticString).bytes, host: ("server.example.com" as StaticString).bytes, fields: fields, to: &writer)
        }
        #expect(text == """
        GET /chat HTTP/1.1\r\nHost: server.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r
        Sec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: chat, superchat\r
        Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits; server_max_window_bits=10\r\nOrigin: http://example.com\r\n\r\n
        """)
        let request = try #require(try Self.read(text))
        #expect(request.target == Array("/chat".utf8))
        #expect(request.subprotocols == ["chat", "superchat"])
        #expect(request.extensions == [deflate])
        #expect(request.headByteCount == text.utf8.count)
        let origin = try #require(request.fields.firstIndex(of: .origin))
        #expect([UInt8](copying: request.fields.field(at: origin).value) == Array("http://example.com".utf8))

        let answer = try Self.written { try request.writeResponse(subprotocol: "chat", extensions: [WebSocketExtension("permessage-deflate")], to: &$0) }
        #expect(answer.contains("\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"))
        let response = try #require(try Self.read(answer + "\u{1}\u{2}", handshake))
        #expect(response.subprotocol == "chat" && response.extensions == [WebSocketExtension("permessage-deflate")])
        #expect(response.headByteCount == answer.utf8.count)

        #expect(try Self.read(Self.response, handshake)?.subprotocol == "chat")
        #expect(try Self.read(Self.request)?.extensions == [])
    }

    /// As a stream of HTTP/2 or HTTP/3 (RFC 8441, RFC 9220): no key, no `Upgrade`, and a 2xx for an agreement.
    @Test func `as a stream`() throws {
        var handshake = WebSocketClientHandshake(subprotocols: ["chat", "superchat"], extensions: [WebSocketExtension("permessage-deflate")], nonce: Self.nonce)
        var own = HTTPFieldStore()
        try own.append(.origin, value: ("http://example.com" as StaticString).bytes)
        #expect(try Self.lines(handshake.streamFields(adding: own)) == [
            "sec-websocket-version: 13", "sec-websocket-protocol: chat, superchat", "sec-websocket-extensions: permessage-deflate", "origin: http://example.com",
        ])
        var bare = WebSocketClientHandshake(nonce: Self.nonce)
        #expect(try Self.lines(bare.streamFields()) == ["sec-websocket-version: 13"])
        var reserved = HTTPFieldStore()
        try reserved.append(.upgrade, value: ("websocket" as StaticString).bytes)
        #expect(throws: WebSocketUpgradeWriterError.reservedField) { _ = try handshake.streamFields(adding: reserved) }

        var answer = HTTPFieldStore()
        try answer.append(.secWebsocketProtocol, value: ("superchat" as StaticString).bytes)
        let agreed = try handshake.response(status: .ok, fields: answer)
        #expect(agreed.subprotocol == "superchat" && agreed.extensions.isEmpty && agreed.headByteCount == 0)
        // What wasn't offered can't be agreed to here either.
        #expect(throws: WebSocketUpgradeError.invalidSubprotocol) { _ = try bare.response(status: .ok, fields: answer) }
        #expect(throws: WebSocketUpgradeError.refused(.notFound)) { _ = try handshake.response(status: .notFound, fields: answer) }
        #expect(handshake.refusal?.status == .notFound && handshake.refusal?.fields.count == 1)
    }

    private static func lines(_ fields: HTTPFieldStore) -> [String] {
        (0..<fields.count).map { index in
            String(decoding: fields.field(at: index).name, as: UTF8.self) + ": " + String(decoding: fields.field(at: index).value, as: UTF8.self)
        }
    }

    @Test func `a byte at a time`() throws {
        var server = WebSocketServerHandshake(), client = WebSocketClientHandshake(subprotocols: ["chat"], nonce: Self.nonce)
        let request = Array(Self.request.utf8), response = Array(Self.response.utf8)
        for end in 0..<request.count { #expect(try server.request(in: request.span.bytes.extracting(..<end)) == nil) }
        #expect(try server.request(in: request.span.bytes)?.headByteCount == request.count)
        for end in 0..<response.count { #expect(try client.response(in: response.span.bytes.extracting(..<end)) == nil) }
        #expect(try client.response(in: response.span.bytes)?.subprotocol == "chat")
    }

    /// Two keys aren't the same, and are 16 bytes.
    @Test func `keys`() {
        let keys = Set((0..<100).map { _ in
            let key = WebSocketClientHandshake().key
            return String(decoding: key.span.bytes, as: UTF8.self)
        })
        #expect(keys.count == 100 && keys.allSatisfy { $0.utf8.count == 24 && $0.hasSuffix("==") })
    }

    @Test(arguments: [
        ("GET /chat", "POST /chat", .invalidRequest), ("HTTP/1.1", "HTTP/1.0", .invalidRequest),
        ("Host: server.example.com\r\n", "", .invalidRequest), ("Host: server.example.com", "Host: a\r\nHost: b", .invalidRequest),
        ("Host: server.example.com", "Host: a b", .invalidRequest), ("Host: server.example.com", "Host: a:99999", .invalidRequest),
        ("Upgrade: websocket", "Upgrade: websocket/13", .notAnUpgrade), ("Upgrade: websocket", "Upgrade: web socket", .invalidField(.invalidToken)),
        ("Origin:", "Content-Length: 5\r\nOrigin:", .invalidRequest), ("Origin:", "Transfer-Encoding: chunked\r\nOrigin:", .invalidRequest),
        ("Upgrade: websocket\r\n", "", .notAnUpgrade), ("Upgrade: websocket", "Upgrade: h2c", .notAnUpgrade), ("Connection: Upgrade", "Connection: close", .notAnUpgrade),
        ("Version: 13", "Version: 8", .unsupportedVersion), ("Sec-WebSocket-Version: 13\r\n", "", .unsupportedVersion),
        ("dGhlIHNhbXBsZSBub25jZQ==", "dGhlIHNhbXBsZSBub25jZQ", .invalidKey), ("dGhlIHNhbXBsZSBub25jZQ==", "dGhlIHNhbXBsZSBub25jZSEh", .invalidKey),
        ("dGhlIHNhbXBsZSBub25jZQ==", "dGhlIHNhbXBsZSBub25jZ!==", .invalidKey), ("Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n", "", .invalidKey),
        ("chat, superchat", "chat, super chat", .invalidField(.invalidToken)),
        ("Host: ", "Host : ", .invalidHead(.invalidFieldName)),
    ] as [(String, String, WebSocketUpgradeError)]) func `requests that aren't one`(old: String, new: String, error: WebSocketUpgradeError) throws {
        let text = Self.request.replacing(old, with: new)
        #expect(text != Self.request)
        #expect(throws: error) { _ = try Self.read(text) }
        let refusal = try Self.written { try WebSocketServerHandshake.writeRefusal(error, to: &$0) }
        #expect(refusal.hasPrefix(error == .unsupportedVersion ? "HTTP/1.1 426 " : "HTTP/1.1 400 "))
        #expect(refusal.contains("Sec-WebSocket-Version: 13\r\n") == (error == .unsupportedVersion))
    }

    /// A status of the server's choice.
    @Test func `requests that aren't wanted`() throws {
        func refusal(_ code: Int) throws -> String { try Self.written { try WebSocketServerHandshake.writeRefusal(HTTPStatus(code: code)!, to: &$0) } }
        #expect(try refusal(403) == "HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
        #expect(try refusal(503) == "HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
        #expect(try refusal(426) == Self.written { try WebSocketServerHandshake.writeRefusal(.unsupportedVersion, to: &$0) })
    }

    @Test(arguments: [("Connection: Upgrade", "Connection: keep-alive, upgrade"), ("Upgrade: websocket", "Upgrade: WebSocket"), ("Upgrade: websocket", "Upgrade: h2c, websocket"),
                      ("Upgrade: websocket", "Upgrade: websocket, HTTP/2.0"), ("Upgrade: websocket", "Upgrade: HTTP/2.0\r\nUpgrade: websocket"),
                      ("Origin:", "Content-Length: 0\r\nOrigin:"), ("chat, superchat", "chat\r\nSec-WebSocket-Protocol: superchat")])
    func `requests in other words`(old: String, new: String) throws {
        #expect(try Self.read(Self.request.replacing(old, with: new))?.subprotocols == ["chat", "superchat"])
    }

    @Test(arguments: [
        ("101 Switching Protocols", "302 Found", .refused(HTTPStatus(code: 302)!)), ("Upgrade: websocket", "Upgrade: h2c", .notAnUpgrade), ("Connection: Upgrade\r\n", "", .notAnUpgrade),
        ("Upgrade: websocket", "Upgrade: h2c, websocket", .notAnUpgrade), ("Upgrade: websocket", "Upgrade: websocket\r\nUpgrade: h2c", .notAnUpgrade),
        ("HTTP/1.1", "HTTP/1.0", .notAnUpgrade),
        ("Upgrade: websocket", "Upgrade: websocket\r\nSec-WebSocket-Extensions: permessage-deflate, permessage-deflate", .unofferedExtension),
        ("s3pPLMBi", "s3pPLMBj", .invalidAccept), ("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n", "", .invalidAccept),
        ("Protocol: chat", "Protocol: Chat", .invalidSubprotocol), ("Protocol: chat", "Protocol: chat, superchat", .invalidSubprotocol),
        ("Upgrade: websocket", "Upgrade: websocket\r\nSec-WebSocket-Extensions: x-other", .unofferedExtension),
        ("Upgrade: websocket", "Upgrade: websocket\r\nSec-WebSocket-Extensions: ;", .invalidField(.invalidToken)),
    ] as [(String, String, WebSocketUpgradeError)]) func `responses that don't agree`(old: String, new: String, error: WebSocketUpgradeError) {
        let handshake = WebSocketClientHandshake(subprotocols: ["chat", "superchat"], extensions: [WebSocketExtension("permessage-deflate")], nonce: Self.nonce)
        #expect(throws: error) { _ = try Self.read(Self.response.replacing(old, with: new), handshake) }
    }

    /// 103 and 100 before the 101, in one read or a byte at a time; not without end.
    @Test func `interim responses`() throws {
        let hint = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>\r\nUpgrade: x\r\n\r\n", goAhead = "HTTP/1.1 100 Continue\r\n\r\n"
        let text = hint + goAhead + Self.response, handshake = WebSocketClientHandshake(subprotocols: ["chat"], nonce: Self.nonce)
        let response = try #require(try Self.read(text + "\u{1}", handshake))
        #expect(response.headByteCount == text.utf8.count && response.subprotocol == "chat")
        #expect(response.fields.firstIndex(of: .link) == nil)

        var client = handshake
        let bytes = Array(text.utf8)
        for end in 0..<bytes.count { #expect(try client.response(in: bytes.span.bytes.extracting(..<end)) == nil) }
        #expect(try client.response(in: bytes.span.bytes)?.headByteCount == bytes.count)

        let two = WebSocketClientHandshake(subprotocols: ["chat"], nonce: Self.nonce, maximumInterimResponseCount: 2)
        #expect(try Self.read(text, two) != nil)
        #expect(throws: WebSocketUpgradeError.tooManyInterimResponses) { _ = try Self.read(hint + text, two) }
        #expect(throws: WebSocketUpgradeError.tooManyInterimResponses) { _ = try Self.read(String(repeating: goAhead, count: 1_000), handshake) }
    }

    @Test func `a refusal's fields`() throws {
        var client = WebSocketClientHandshake(nonce: Self.nonce)
        let head = "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic\r\nContent-Length: 2\r\n\r\n", text = "HTTP/1.1 100 Continue\r\n\r\n" + head
        let refused = try #require(HTTPStatus(code: 401))
        // Again, too.
        for _ in 0..<2 { #expect(throws: WebSocketUpgradeError.refused(refused)) { _ = try client.response(in: (text + "no").utf8Span.span.bytes) } }
        let refusal = try #require(client.refusal)
        #expect(refusal.status == refused && refusal.headByteCount == text.utf8.count)
        let index = try #require(refusal.fields.firstIndex(of: .wwwAuthenticate))
        #expect([UInt8](copying: refusal.fields.field(at: index).value) == Array("Basic".utf8))
    }

    /// What was asked for that can't be written, or agreed to: an error, and nothing in the writer.
    @Test func `heads that can't be written`() throws {
        func store(_ name: String, _ value: String = "1") throws -> HTTPFieldStore {
            var fields = HTTPFieldStore()
            try fields.append(name: name.utf8Span.span.bytes, value: value.utf8Span.span.bytes)
            return fields
        }
        func expect(_ error: WebSocketUpgradeWriterError, room: Int = 1_000, _ body: (inout AlignedBytesWriter) throws(WebSocketUpgradeWriterError) -> Void) throws {
            var bytes = [UInt8](repeating: 0, count: room)
            var span = bytes.mutableSpan
            var writer = AlignedBytesWriter(&span)
            try writer.write(7 as UInt8)
            var thrown: WebSocketUpgradeWriterError?
            do throws(WebSocketUpgradeWriterError) { try body(&writer) } catch { thrown = error }
            #expect(thrown == error && writer.position.byteOffset == 1)
        }
        func request(_ handshake: WebSocketClientHandshake, _ fields: HTTPFieldStore = HTTPFieldStore(), host: String = "a",
                     to writer: inout AlignedBytesWriter) throws(WebSocketUpgradeWriterError) {
            try handshake.writeRequest(target: ("/" as StaticString).bytes, host: host.utf8Span.span.bytes, fields: fields, to: &writer)
        }
        for wrong in [["a, b"], [""], ["a", "a"], ["a\r\nX: y"]] {
            try expect(.invalidSubprotocol) { writer throws(WebSocketUpgradeWriterError) in try request(WebSocketClientHandshake(subprotocols: wrong), to: &writer) }
        }
        for wrong in [WebSocketExtension("x; p=1, evil"), WebSocketExtension(""), WebSocketExtension("x", [.init("a b")]), WebSocketExtension("x", [.init("a", "")])] {
            try expect(.invalidExtension) { writer throws(WebSocketUpgradeWriterError) in try request(WebSocketClientHandshake(extensions: [wrong]), to: &writer) }
        }
        let offer = WebSocketClientHandshake(subprotocols: ["chat"])
        let answer = try #require(try Self.read(Self.request.replacing("Version: 13", with: "Version: 13\r\nSec-WebSocket-Extensions: x, x; a")))
        for name in ["Host", "upgrade", "Connection", "Content-Length", "Transfer-Encoding", "Sec-WebSocket-Extensions", "sec-websocket-key", "Sec-WebSocket-Anything"] {
            let fields = try store(name)
            try expect(.reservedField) { writer throws(WebSocketUpgradeWriterError) in try request(offer, fields, to: &writer) }
            try expect(.reservedField) { writer throws(WebSocketUpgradeWriterError) in try answer.writeResponse(fields: fields, to: &writer) }
        }
        try expect(.head(.invalidFieldValue)) { writer throws(WebSocketUpgradeWriterError) in try request(offer, host: "a\r\nb", to: &writer) }
        try expect(.head(.outOfRoom), room: 100) { writer throws(WebSocketUpgradeWriterError) in try request(offer, to: &writer) }
        try expect(.head(.outOfRoom), room: 100) { writer throws(WebSocketUpgradeWriterError) in try answer.writeResponse(to: &writer) }
        try expect(.head(.outOfRoom), room: 30) { writer throws(WebSocketUpgradeWriterError) in try WebSocketServerHandshake.writeRefusal(.invalidKey, to: &writer) }

        try expect(.invalidSubprotocol) { writer throws(WebSocketUpgradeWriterError) in try answer.writeResponse(subprotocol: "other", to: &writer) }
        for wrong in [["y"], ["x", "x"]] {
            try expect(.invalidExtension) { writer throws(WebSocketUpgradeWriterError) in
                try answer.writeResponse(extensions: wrong.map { WebSocketExtension($0) }, to: &writer)
            }
        }
        #expect(answer.subprotocol(from: ["superchat", "chat"]) == "chat")
        #expect(answer.subprotocol(from: ["other", "superchat"]) == "superchat")
        #expect(answer.subprotocol(from: ["other"]) == nil)
    }

    @Test func `extensions`() throws {
        func parse(_ text: String) throws -> [WebSocketExtension] { try WebSocketExtension.parse(text.utf8Span.span.bytes) }
        #expect(try parse("foo, bar; baz=2") == [WebSocketExtension("foo"), WebSocketExtension("bar", [.init("baz", "2")])])
        #expect(try parse(" permessage-deflate ; a ; b=\"10\" ; c = 3".replacing(" = ", with: "=")) == [WebSocketExtension("permessage-deflate", [.init("a"), .init("b", "10"), .init("c", "3")])])
        #expect(try parse("a; b=\"1\\0\", a") == [WebSocketExtension("a", [.init("b", "10")]), WebSocketExtension("a")])
        #expect(try parse("") == [])
        for wrong in ["a b", "a; b=", "a; =b", "a; b=\"1;2\"", "a; b=\"1", "a; b=\"\"", "a;; b", "a; b=1 2", "é"] {
            #expect(throws: HTTPFieldValueError.self, "\(wrong)") { _ = try parse(wrong) }
        }
    }
}
