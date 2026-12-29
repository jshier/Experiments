import Bytes
import HTTPBytes
import SwurlCore
import Testing

/// Whole responses (``Client/response(to:_:atMost:)``), from a server that says what it's told.
@Suite struct ResponseTests {
    private static func respond(_ scripts: [[ScriptedServer.Step]], atMost limit: Int = 100, path: String = "/", _ configure: (inout TransferOptions) -> Void = { _ in }) throws -> Response {
        let server = try ScriptedServer()
        server.start(scripts)
        var options = TransferOptions()
        configure(&options)
        return try Client().response(to: HTTPURL(parsing: Array("http://127.0.0.1:\(server.port)\(path)".utf8).span.bytes), options, atMost: limit)
    }

    private static func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    private static func lines(_ fields: HTTPFieldStore) -> [String] {
        (0..<fields.count).map { index in
            let field = fields.field(at: index)
            return String(decoding: field.name, as: UTF8.self) + "=" + String(decoding: field.value, as: UTF8.self)
        }
    }

    /// Of an interim head and a chunked body's trailer nothing's left.
    @Test func whole() throws {
        let response = try Self.respond([[
            .readRequest,
            .send(Self.bytes("HTTP/1.1 103 Early Hints\r\nLink: </a>\r\n\r\nHTTP/1.1 404 No\r\nTransfer-Encoding: chunked\r\nX-One: 1\r\nx-one: 2\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\nAfter: 1\r\n\r\n")),
        ]])
        #expect(response.status.code == 404 && response.version == .http1_1 && response.body == Self.bytes("abcde"))
        #expect(Self.lines(response.fields) == ["Transfer-Encoding=chunked", "X-One=1", "x-one=2"])
    }

    @Test func overHTTP2() throws {
        let response = try Self.respond([HTTP2Script.answer(HTTP2Script.head(1, 201, [("a", "b")]), HTTP2Script.data(1, "ok"))]) { $0.assumesHTTP2 = true }
        #expect(response.status.code == 201 && response.version == .http2 && response.body == Self.bytes("ok") && Self.lines(response.fields) == ["a=b"])
    }

    /// Only what the last one said: of a redirect that's followed, and of a refused `Expect`, whose request is made again.
    @Test func last() throws {
        let final = ScriptedServer.Step.send(Self.bytes("HTTP/1.1 200 OK\r\nContent-Length: 1\r\nB: 2\r\n\r\nb"))
        let redirected = try Self.respond([[.readRequest, .send(Self.bytes("HTTP/1.1 302 Found\r\nLocation: /b\r\nContent-Length: 1\r\nA: 1\r\n\r\na")), .readRequest, final]]) { $0.redirects.follows = true }
        #expect(redirected.status.code == 200 && redirected.body == Self.bytes("b") && Self.lines(redirected.fields) == ["Content-Length=1", "B=2"])

        let resent = try Self.respond([[.readHead, .send(Self.bytes("HTTP/1.1 417 No\r\nContent-Length: 0\r\nA: 1\r\n\r\n")), .readRequest, final]]) {
            $0.request.kind = .post
            $0.request.body = .bytes([1])
            $0.request.headers = [CustomHeader("Expect", "100-continue")!]
        }
        #expect(resent.status.code == 200 && resent.body == Self.bytes("b") && Self.lines(resent.fields) == ["Content-Length=1", "B=2"])
    }

    /// A body of 1,000 bytes, however it comes: taken whole or not at all.
    enum Framing: CaseIterable { case length, chunked, untilClose, coded, streamed }

    private static func script(_ framing: Framing) throws -> [ScriptedServer.Step] {
        let text = String(repeating: "a", count: 1000)
        // (Of the coded one the size that's announced says nothing.)
        let coded = try [UInt8](hexadecimal: "1f8b08000000000002034b4c1c05a360140c77000003da389ae8030000")
        switch framing {
        case .length: return [.readRequest, .send(bytes("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n\(text)"))]
        case .chunked: return [.readRequest, .send(bytes("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3E8\r\n\(text)\r\n0\r\n\r\n"))]
        case .untilClose: return [.readRequest, .send(bytes("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n\(text)")), .close]
        case .coded: return [.readRequest, .send(bytes("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: \(coded.count)\r\n\r\n") + coded)]
        case .streamed: return HTTP2Script.answer(HTTP2Script.head(1), HTTP2Script.data(1, text))
        }
    }

    @Test(arguments: Framing.allCases) func limit(_ framing: Framing) throws {
        func body(atMost limit: Int, andAtMost other: Int = .max) throws -> [UInt8] {
            try Self.respond([Self.script(framing)], atMost: limit) {
                $0.request.acceptsCompression = framing == .coded
                $0.assumesHTTP2 = framing == .streamed
                $0.maximumBodyByteCount = other
            }.body
        }
        #expect(try body(atMost: 1000) == [UInt8](repeating: 0x61, count: 1000))
        for (limit, other) in [(999, Int.max), (5000, 999), (0, .max)] {
            let error = #expect(throws: TransferError.self) { _ = try body(atMost: limit, andAtMost: other) }
            #expect(error?.code == .fileSizeExceeded)
        }
    }

    /// What isn't a response, whatever's allowed.
    @Test func withoutAHead() {
        let error = #expect(throws: TransferError.self) { _ = try Self.respond([[.readRequest, .send(Self.bytes("hello")), .close]]) { $0.acceptsHeadless = true } }
        #expect(error?.code == .unsupportedProtocol)
    }

    @Test(arguments: [("Accept", "*/*", "Accept: */*"), ("X-Empty", "", "X-Empty:"), ("X", "a, b\tc", "X: a, b\tc")]) func header(_ name: String, _ value: String, _ line: String) throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.bytes("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")), .waitForClose]])
        var options = TransferOptions()
        options.request.headers = try [#require(CustomHeader(name, value))]
        do {
            let client = Client()
            _ = try client.response(to: HTTPURL(parsing: Array("http://127.0.0.1:\(server.port)/".utf8).span.bytes), options, atMost: 0)
        }
        let request = server.stop().map { String(decoding: $0, as: UTF8.self) }.joined()
        #expect(request.contains("\r\n\(line)\r\n"))
    }

    /// Nothing that would be another header, or another request.
    @Test(arguments: [("", "a"), ("A:", "a"), ("A B", "a"), ("A\r\nB", "a"), ("A;", ""), ("A", "a\r\nB: b"), ("A", "a\nb"), ("A", "a\0"), ("A", " a"), ("A", "a "), ("A", "a\u{1}")])
    func notAHeader(_ name: String, _ value: String) { #expect(CustomHeader(name, value) == nil) }
}
