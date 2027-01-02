internal import Bytes
public import BytesJSON
public import HTTPBytes
public import SwurlCore

// The `SwurlJSON` product: JSON in responses and requests, apart from SwurlCore so that the command doesn't have it.

public extension Response {
    /// The body as a type that reads itself from JSON: a `@JSONRecord` (BytesJSONMacros), or an array of them, a ``BytesJSON/JSONValue``…
    ///
    /// ```swift
    /// let posts = try await client.response(to: url).decoded(as: [Post].self)
    /// ```
    ///
    /// Whatever the response's status and `Content-Type` say: servers send errors as JSON too, and JSON as text. Whether the status is one to go on with is for who asks (``status``). If it can't be read,
    /// the error has both.
    ///
    /// - Parameter maximumDepth: How many arrays and objects may be inside each other.
    func decoded<Value: JSONReadable>(as _: Value.Type = Value.self, maximumDepth: Int = 128) throws(JSONResponseError) -> Value {
        do throws(JSONReadingError) {
            return try Value(json: body.span.bytes, maximumDepth: maximumDepth)
        } catch {
            throw JSONResponseError(self, error)
        }
    }

    /// The body as any `Decodable` type.
    ///
    /// - Parameter decoder: How names and types are read; BytesJSONFoundation has one for dates, `Data`, `URL`, and `Decimal`.
    @_disfavoredOverload
    func decoded<Value: Decodable>(as type: Value.Type = Value.self, by decoder: JSONTextDecoder = JSONTextDecoder()) throws(JSONResponseError) -> Value {
        do {
            return try decoder.decode(type, from: body.span.bytes)
        } catch {
            throw JSONResponseError(self, error)
        }
    }
}

/// A response's body isn't the JSON that was wanted: what was wrong with it, and what the server had said of it, which often explains it (a proxy's page for a 502).
public struct JSONResponseError: Error, CustomStringConvertible {
    public let status: HTTPStatus
    /// The `Content-Type` as it came; `nil` without one.
    public let contentType: String?
    /// Where the response came from.
    public let url: HTTPURL
    /// What was wrong: a ``BytesJSON/JSONReadingError``, a `DecodingError`, or whatever the type throws.
    public let reason: any Error

    init(_ response: Response, _ reason: any Error) {
        (status, url, self.reason) = (response.status, response.url, reason)
        contentType = response.fields.firstIndex(of: .contentType).map { String(decoding: [UInt8](copying: response.fields.field(at: $0).value), as: UTF8.self) }
    }

    /// Whether the server called it JSON: `application/json`, `text/json`, or any type that ends in `+json`.
    public var saysJSON: Bool {
        guard let contentType else { return false }
        let type = contentType.utf8.prefix { $0 != UInt8(ascii: ";") && $0 != UInt8(ascii: " ") }
        guard let separator = type.lastIndex(where: { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "+") }) else { return false }
        return Array(type[type.index(after: separator)...]).span.bytes.equalsIgnoringASCIICase(("json" as StaticString).bytes)
    }

    public var description: String {
        let kind = saysJSON ? "" : contentType.map { " of type \($0)" } ?? " without a Content-Type"
        return "A response\(kind) with status \(status.code) couldn't be read as JSON: \(reason)"
    }
}

public extension RequestOptions {
    /// Has a value sent as the request's body, as JSON: `Content-Type: application/json`, unless ``headers`` say something else. A GET or a HEAD is a POST then:
    /// another ``method`` is set before it, or one of those two after.
    ///
    /// ```swift
    /// var options = TransferOptions.api()
    /// options.request.setBody(json: post)
    /// let created = try await client.response(to: url, options).decoded(as: Post.self)
    /// ```
    ///
    /// - Parameter value: A `@JSONRecord`, or an array of them, a ``BytesJSON/JSONValue``…
    mutating func setBody(json value: some JSONWritable) {
        var writer = JSONTextWriter()
        value.write(to: &writer)
        setBody(text: [UInt8](copying: writer.bytes))
    }

    /// The same for any `Encodable` type.
    ///
    /// - Parameter encoder: How names and types are written; BytesJSONFoundation has one for dates, `Data`, `URL`, and `Decimal`.
    /// - Throws: What encoding does (``BytesJSON/JSONTextEncoder/encode(_:)``). The request is as it was then.
    @_disfavoredOverload
    mutating func setBody(json value: some Encodable, by encoder: JSONTextEncoder = JSONTextEncoder()) throws {
        try setBody(text: encoder.encode(value))
    }

    private mutating func setBody(text: [UInt8]) {
        body = .bytes(text)
        contentType = "application/json"
        if kind == .get || kind == .head { kind = .post }
    }
}
