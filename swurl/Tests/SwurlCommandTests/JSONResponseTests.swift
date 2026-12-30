import Bytes
import BytesJSON
import BytesTesting
import HTTPBytes
import SwurlCore
import SwurlJSON
import Testing

/// JSON in an ``AsyncClient``'s requests and responses.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct JSONResponseTests {
    /// As `@JSONRecord` would have it.
    private struct Point: JSONReadable, JSONWritable, Equatable {
        var x, y: Double

        static func read(from scanner: inout JSONScanner) -> Point? {
            guard scanner.beginArray(), let x = Double.read(from: &scanner), scanner.nextElement(),
                  let y = Double.read(from: &scanner), !scanner.nextElement() else { return scanner.refuse("a point has two numbers") }
            return Point(x: x, y: y)
        }

        func write(to writer: inout JSONTextWriter) { [x, y].write(to: &writer) }
    }

    private struct Post: Codable, Equatable { var id: Int, title: String }

    private struct Named: Encodable { var isLarge = true, size = 0.5 }

    private static func response(_ body: String, _ fields: String = "Content-Type: application/json\r\n", status: String = "200 OK", request: RequestOptions = RequestOptions()) async throws -> (Response, sent: String) {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Array("HTTP/1.1 \(status)\r\n\(fields)Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8))]])
        var options = TransferOptions()
        options.request = request
        let response = try await AsyncClient().response(to: HTTPURL(parsing: Array("http://127.0.0.1:\(server.port)/".utf8).span.bytes), options)
        return (response, String(decoding: server.stop()[0], as: UTF8.self))
    }

    /// By the type's own reading where it has one, by `Decodable` if not, and whatever the server calls it.
    @Test(arguments: ["Content-Type: application/json\r\n", "Content-Type: text/plain\r\n", ""]) func decoded(_ fields: String) async throws {
        let points = try await Self.response("[[1,2],[3.5,4]]", fields).0
        #expect(try points.decoded(as: [Point].self) == [Point(x: 1, y: 2), Point(x: 3.5, y: 4)])
        #expect(try points.decoded() as [[Double]] == [[1, 2], [3.5, 4]])
        let post = try await Self.response(#"{"id": 7, "title": "é"}"#, fields).0
        #expect(try post.decoded(as: Post.self) == Post(id: 7, title: "é"))
        #expect(try post.decoded(as: JSONValue.self)["id"] == 7)
    }

    /// The error says what the server had said, which is only a problem if the text isn't JSON.
    @Test func errors() async throws {
        let page = try await Self.response("<html>Bad gateway</html>", "Content-Type: text/html; charset=utf-8\r\n", status: "502 Bad Gateway").0
        let refused = #expect(throws: JSONResponseError.self) { try page.decoded(as: [Point].self) }
        #expect(refused?.status.code == 502 && refused?.contentType == "text/html; charset=utf-8" && refused?.saysJSON == false && refused?.reason is JSONReadingError && refused?.url.path.byteCount == 1)
        #expect(refused?.description.contains("of type text/html; charset=utf-8 with status 502") == true)
        let decoded = #expect(throws: JSONResponseError.self) { try page.decoded(as: Post.self) }
        #expect(decoded?.reason is DecodingError)
        for (type, isJSON) in [("application/json", true), ("Application/Problem+JSON; charset=utf-8", true), ("text/json ;a=b", true), ("application/jsonp", false), ("json", false)] {
            let response = try await Self.response("{", "Content-Type: \(type)\r\n").0
            #expect(#expect(throws: JSONResponseError.self) { try response.decoded(as: Post.self) }?.saysJSON == isJSON, "\(type)")
        }
        let untyped = try await Self.response("{", "").0
        #expect(#expect(throws: JSONResponseError.self) { try untyped.decoded(as: Post.self) }?.description.contains("without a Content-Type") == true)
    }

    /// A body makes a POST of what would have none, and leaves any other as it is; a header of the user's counts.
    @Test func sent() async throws {
        var request = RequestOptions()
        request.setBody(json: [Point(x: 1, y: 2.5)])
        var text = try await Self.response("{}", request: request).sent
        #expect(text.hasPrefix("POST / HTTP/1.1\r\n") && text.contains("\r\nContent-Type: application/json\r\n") && text.hasSuffix("\r\n\r\n[[1,2.5]]"))
        request = RequestOptions()
        request.kind = .put
        try request.headers.append(#require(CustomHeader("Content-Type", "application/merge-patch+json")))
        request.setBody(json: ["a": 1] as JSONValue)
        text = try await Self.response("{}", request: request).sent
        #expect(text.hasPrefix("PUT / HTTP/1.1\r\n") && text.contains("\r\nContent-Type: application/merge-patch+json\r\n") && !text.contains("application/json") && text.hasSuffix(#"{"a":1}"#))
        // Any other type by `Encodable`; one that can't be written leaves the request alone.
        request = RequestOptions()
        try request.setBody(json: Post(id: 7, title: "é"))
        #expect(throws: EncodingError.self) { try request.setBody(json: Named(size: .nan)) }
        text = try await Self.response("{}", request: request).sent
        #expect(text.hasPrefix("POST / HTTP/1.1\r\n") && text.contains("\r\nContent-Type: application/json\r\n") && text.hasSuffix("\r\n\r\n" + #"{"id":7,"title":"é"}"#))
        var encoder = JSONTextEncoder()
        encoder.nameStyle = .toSnakeCase
        try request.setBody(json: ["points": Named()], by: encoder)
        text = try await Self.response("{}", request: request).sent
        #expect(text.hasSuffix(#"{"points":{"is_large":true,"size":0.5}}"#))
    }
}
