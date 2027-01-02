import Bytes
import BytesCrypto
import BytesTesting
import Foundation
import HTTPBytes
import SwurlCore
import Testing

/// What a program says about its requests (``RequestOptions``), and what a server hears of it.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct RequestOptionsTests {
    private static let close = "Connection: close\r\n"
    private static func answer(_ status: String = "200 OK", _ fields: String = "") -> [UInt8] { Array("HTTP/1.1 \(status)\r\n\(fields)Content-Length: 0\r\n\r\n".utf8) }

    /// What a server gets of a request that it answers.
    private static func sent(_ change: (inout TransferOptions) throws -> Void) async throws -> String {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(answer("200 OK", close)), .close]])
        var options = TransferOptions()
        try change(&options)
        #expect(try await AsyncClient().response(to: HTTPURL("http://127.0.0.1:\(server.port)/a"), options).status == .ok)
        return String(decoding: server.stop().first ?? [], as: UTF8.self)
    }

    private static func refusal(_ change: (inout TransferOptions) -> Void) async throws -> TransferError? {
        var options = TransferOptions()
        change(&options)
        let nobody = try HTTPURL("http://127.0.0.1:1/")
        do throws(TransferError) { _ = try await AsyncClient().response(to: nobody, options) } catch { return error }
        return nil
    }

    private static let methods: [HTTPMethod] = [.get, .head, .post, .put, .delete, .options, .patch, .trace, HTTPMethod(Array("PURGE".utf8).span.bytes)!]

    /// A body goes with its length, whatever the method is, and nothing is said of one where there's none.
    @Test(arguments: methods, [false, true]) func framing(_ method: HTTPMethod, hasBody: Bool) async throws {
        let request = try await Self.sent { options in
            options.request.method = method
            #expect(options.request.method == method)
            if hasBody { options.request.body = .bytes(Array("abc".utf8)) }
        }
        #expect(request.hasPrefix("\(method) /a HTTP/1.1\r\n"))
        #expect(request.contains("Content-Length: 3\r\n") == hasBody && request.hasSuffix(hasBody ? "\r\n\r\nabc" : "\r\n\r\n"))
        #expect(request.contains("Content-Length: 0\r\n") == (!hasBody && (method == .post || method == .put)))
        #expect(!request.contains("Content-Type"))
    }

    /// The type goes with every body, unless a field says another.
    @Test func contentType() async throws {
        let patch = try await Self.sent { options in
            options.request.method = .patch
            (options.request.body, options.request.contentType) = (.bytes([0x7B, 0x7D]), "application/merge-patch+json; charset=utf-8")
        }
        #expect(patch.contains("Content-Type: application/merge-patch+json; charset=utf-8\r\n"))
        let other = try await Self.sent { options in
            (options.request.method, options.request.body, options.request.contentType) = (.put, .bytes([1]), "a/b")
            try options.request.setHeader(.contentType, "c/d")
        }
        #expect(other.contains("Content-Type: c/d\r\n") && !other.contains("a/b"))
    }

    /// Another method than the four goes on through a redirect as it is, but for a 303, which asks for something else.
    @Test(arguments: [301, 302, 303, 307, 308]) func redirects(_ status: Int) async throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.answer("\(status) There", "Location: /b\r\n")), .readRequest, .send(Self.answer("200 OK", Self.close)), .close]])
        var options = TransferOptions()
        options.request.method = .delete
        options.request.body = .bytes(Array("abc".utf8))
        options.redirects.follows = true
        #expect(try await AsyncClient().response(to: HTTPURL("http://127.0.0.1:\(server.port)/a"), options).status == .ok)
        let text = String(decoding: server.stop().first ?? [], as: UTF8.self), second = try #require(text.range(of: " /b HTTP/1.1"))
        #expect(text.hasPrefix("DELETE /a ") && text[..<second.lowerBound].hasSuffix(status == 303 ? "abcGET" : "abcDELETE"))
        #expect(text[second.upperBound...].contains("Content-Length: 3") == (status != 303))
    }

    @Test func headers() async throws {
        let request = try await Self.sent { options in
            options.request.headers = [CustomHeader("X-A", "1")!, CustomHeader("Accept", "a/b")!, CustomHeader("x-a", "2")!]
            try options.request.setHeader("X-a", "3")
            try options.request.setHeader(.accept, nil)
            try options.request.setHeader(.userAgent, "me/1")
            try options.request.setHeader("X-Empty", "")
            try options.request.setBearerToken("abc.def-ghi~")
        }
        let fields = request.components(separatedBy: "\r\n")
        #expect(fields.filter { $0.lowercased().hasPrefix("x-a:") } == ["X-a: 3"])
        #expect(!fields.contains { $0.hasPrefix("Accept:") } && fields.filter { $0.hasPrefix("User-Agent:") || $0.hasPrefix("user-agent:") }.count == 1)
        #expect(fields.contains("X-Empty:") && fields.contains("Authorization: Bearer abc.def-ghi~"))
        let login = try await Self.sent { try $0.request.setCredentials(user: "me", password: "a:b") }
        #expect(login.contains("Authorization: Basic \(Data("me:a:b".utf8).base64EncodedString())\r\n"))
    }

    /// The kind said last counts, and with it its method.
    @Test func kindAfterMethod() async throws {
        let request = try await Self.sent { options in
            options.request.method = .delete
            options.request.kind = .get
        }
        #expect(request.hasPrefix("GET /a "))
    }

    /// What a proxy is told, a form's type, and what's signed are in heads, too; and a connection that's made ahead has one for the proxy.
    @Test func refusedElsewhere() async throws {
        let bad = Array("a\r\nX: y".utf8), line = CustomHeader(Array("X: a\r\nY: b".utf8))!
        let changes: [(String, (inout TransferOptions) throws -> Void)] = [
            ("a proxy's field", { options in
                var proxies = ProxySettings(), proxy = try ProxyOptions(url: HTTPURL("http://127.0.0.1:1"))
                proxy.headers = [line]
                proxies.plain = proxy
                options.proxies = proxies
            }),
            ("a proxy's user", { options in
                var proxies = ProxySettings()
                proxies.secure = try ProxyOptions(url: HTTPURL("http://127.0.0.1:1"), credentials: Credentials(user: bad, password: SecretBytes(copying: bad.span.bytes)))
                options.proxies = proxies
            }),
            ("a form's type", { options in
                var form = MultipartForm()
                try form.add(Array("a=b".utf8))
                options.request.kind = .post
                options.request.body = try .multipart(form.body(contentType: bad))
            }),
            ("a region", { $0.request.signing = Array("aws:amz:\r\nX:y".utf8) }),
        ]
        for (name, change) in changes {
            var options = TransferOptions()
            try change(&options)
            let error = try await Self.refusal { $0 = options }
            #expect(error?.code == .badArgument, "\(name): \(String(describing: error))")
        }
        let server = try ScriptedServer(), client = AsyncClient()
        server.start([[.readRequest, .send(Self.answer("200 OK", Self.close)), .close]])
        var options = TransferOptions(), proxies = ProxySettings()
        options.request.userAgent = bad
        proxies.secure = try ProxyOptions(url: HTTPURL("http://127.0.0.1:\(server.port)"))
        options.proxies = proxies
        try client.prepareConnection(to: HTTPURL("https://a.test/"), options)
        // (The client has looked at that by then; the only connection there is is this one's.)
        #expect(try await client.response(to: HTTPURL("http://127.0.0.1:\(server.port)/only")).status == .ok)
        #expect(server.stop().map { String(decoding: $0, as: UTF8.self).hasPrefix("GET /only ") } == [true])
    }

    /// What isn't one field's value, or is none of the caller's business, is refused where it's said.
    @Test func refusedWhereSaid() {
        var request = RequestOptions()
        for (name, value) in [("X", "a\r\nY: b"), ("X", "a\nb"), ("X", "a\0"), ("X", " a"), ("X y", "a"), ("", "a"), ("X:", "a"), ("Content-Length", "3"), ("transfer-encoding", "chunked"), ("Connection", "close")] {
            #expect(throws: TransferError.self, "\(name): \(value)") { try request.setHeader(name, value) }
        }
        for name in ["X y", "X\r\nY", "content-length", "Upgrade", ":path"] { #expect(throws: TransferError.self) { try request.setHeader(name, nil) } }
        for token in ["", "a b", "a\r\nX: y", "ä"] { #expect(throws: TransferError.self) { try request.setBearerToken(token) } }
        for user in ["a:b", "a\r\nb"] { #expect(throws: TransferError.self) { try request.setCredentials(user: user, password: "") } }
        #expect(request.headers.isEmpty && request.bearer == nil && request.credentials == nil)
    }

    /// Whatever else ends up in a head is looked at before the request is made: nobody listens at the port, and nobody is asked.
    @Test func refusedBeforeItsMade() async throws {
        let bad = Array("a\r\nX: y".utf8)
        let changes: [(String, (inout TransferOptions) -> Void)] = [
            ("userAgent", { $0.request.userAgent = bad }), ("referer", { $0.request.referer = bad }), ("cookies", { $0.request.cookies = bad }), ("range", { $0.request.range = bad }),
            ("condition", { $0.request.condition = bad }), ("target", { $0.request.target = bad }), ("empty target", { $0.request.target = [] }), ("target with a blank", { $0.request.target = Array("/a b".utf8) }),
            ("contentType", { $0.request.contentType = "a/b\r\nX: y" }), ("bearer", { $0.request.bearer = SecretBytes(copying: bad.span.bytes) }), ("headers", { $0.request.headers = [CustomHeader(Array("X: a\r\nY: b".utf8))!] }),
            ("user", { $0.request.credentials = Credentials(user: bad, password: SecretBytes(copying: bad.span.bytes)) }), ("CONNECT", { $0.request.method = .connect }), ("no method", { $0.request.kind = .other }),
        ]
        for (name, change) in changes {
            let error = try await Self.refusal(change)
            #expect(error?.code == .badArgument && error?.mayHaveReachedServer == false, "\(name): \(String(describing: error))")
        }
        #expect(try await Self.refusal { _ in }?.code == .couldNotConnect)
        // The blocking client's, too.
        var options = TransferOptions()
        options.request.userAgent = bad
        let error = #expect(throws: TransferError.self) { _ = try Client().response(to: HTTPURL("http://127.0.0.1:1/"), options, atMost: 1) }
        #expect(error?.code == .badArgument)
    }
}
