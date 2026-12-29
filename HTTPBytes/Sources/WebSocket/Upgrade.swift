public import Bytes
import BytesBase64
import BytesCrypto
public import HTTP1
public import HTTPBytes

/// Why a handshake over HTTP/1.1 failed (RFC 6455 §4).
public enum WebSocketUpgradeError: Error, Sendable, Hashable {
    /// The head isn't HTTP/1's.
    case invalidHead(HTTP1Error)
    /// The server answered something else than 101: a redirect, a refusal. ``WebSocketClientHandshake/refusal`` has its fields.
    case refused(HTTPStatus)
    /// More 1xx responses than ``WebSocketClientHandshake/maximumInterimResponseCount`` came before the one that counts.
    case tooManyInterimResponses
    /// No `Upgrade: websocket`, or no `Connection: Upgrade`; from a server, also a 101 to something else besides, or one of HTTP/1.0.
    case notAnUpgrade
    /// The server's `Sec-WebSocket-Accept` isn't the answer to the key.
    case invalidAccept
    /// The client's `Sec-WebSocket-Key` isn't one, 16 bytes in Base64.
    case invalidKey
    /// A version other than 13.
    case unsupportedVersion
    /// A method other than GET, HTTP/1.0, no single valid `Host`, or a body.
    case invalidRequest
    /// The server chose a subprotocol the client didn't offer, or more than one.
    case invalidSubprotocol
    /// The server chose an extension the client didn't offer, or the same one twice, or one with parameters that don't answer the offer.
    case unofferedExtension
    /// A field's value doesn't follow its grammar.
    case invalidField(HTTPFieldValueError)

    /// What a server answers.
    public var status: HTTPStatus {
        switch self {
        case .unsupportedVersion: .upgradeRequired
        case let .invalidHead(error): error.status
        default: .badRequest
        }
    }
}

/// Why a handshake's head can't be written. Nothing of it was.
public enum WebSocketUpgradeWriterError: Error, Sendable, Hashable {
    /// A target, a host, or another field with bytes it can't have, or too little room.
    case head(HTTP1HeadWriterError)
    /// A subprotocol that isn't a token, one offered twice, or one agreed to that the client didn't offer.
    case invalidSubprotocol
    /// An extension whose name or parameters aren't tokens, or one agreed to that the client didn't offer, or twice.
    case invalidExtension
    /// A field among the others that's the handshake's own (`Host`, `Upgrade`, `Connection`, `Sec-WebSocket-…`), or that announces a body.
    case reservedField
}

/// What a server answered instead of 101 (RFC 6455 §4.1): for a redirect's `Location`, or the `WWW-Authenticate` of a 401.
public struct WebSocketUpgradeRefusal: Sendable {
    public let status: HTTPStatus
    public let fields: HTTPFieldStore
    /// Where the head ends, and the body, if it has one, begins.
    public let headByteCount: Int
}

/// A client's handshake over HTTP/1.1 (RFC 6455 §4.1): its request, and the server's response checked.
///
/// ```swift
/// var handshake = WebSocketClientHandshake(subprotocols: ["chat"])
/// try handshake.writeRequest(target: path, host: host, fields: fields, to: &writer)
/// …
/// guard let response = try handshake.response(in: buffer.unread) else { … }      // receive more, and give all of it again
/// buffer.consume(response.headByteCount)                                         // the rest is the connection's
/// var connection = WebSocketConnection(role: .client)
/// ```
public struct WebSocketClientHandshake: Sendable {
    /// `Sec-WebSocket-Key`: 16 bytes nobody has seen, in Base64.
    public let key: InlineArray<24, UInt8>
    /// The subprotocols offered, the one preferred first.
    public let subprotocols: [String]
    /// The extensions offered, the one preferred first.
    public let extensions: [WebSocketExtension]

    /// How many 1xx responses (103's hints, 100's go-ahead) may come before the one that counts.
    public let maximumInterimResponseCount: Int
    /// What the server answered, after ``WebSocketUpgradeError/refused(_:)``.
    public private(set) var refusal: WebSocketUpgradeRefusal?

    private var parser: HTTP1ResponseParser
    private var status = HTTPStatus.switchingProtocols
    private var version = HTTPVersion.http1_1
    private var fields = HTTPFieldStore()
    private var interimResponseCount = 0
    /// Where the response at hand begins, after the interim ones.
    private var start = 0

    /// - Parameters:
    ///   - subprotocols: Tokens (RFC 6455 §11.5), no two the same: checked when the request is written.
    ///   - nonce: The key's bytes, in place of the system generator's: for tests.
    public init(subprotocols: [String] = [], extensions: [WebSocketExtension] = [], nonce: InlineArray<16, UInt8>? = nil,
                maximumInterimResponseCount: Int = 100, options: HTTP1ParserOptions = HTTP1ParserOptions()) {
        var bytes = nonce ?? InlineArray(repeating: 0)
        if nonce == nil {
            var span = bytes.mutableSpan
            var room = span.mutableBytes
            MaskingKeys.drawFromSystem(&room)
        }
        key = WebSocketAccept.encoded(bytes.span.bytes)
        self.subprotocols = subprotocols
        self.extensions = extensions
        self.maximumInterimResponseCount = maximumInterimResponseCount
        parser = HTTP1ResponseParser(options: options)
    }

    /// Writes the request's head.
    ///
    /// - Parameters:
    ///   - target: The path and query, starting with `/`. (Through a proxy, `CONNECT` comes before.)
    ///   - host: `Host`: the port too unless it's the scheme's.
    ///   - fields: The others: `Origin`, `Cookie`, `Authorization`. None of the handshake's own (checked).
    /// - Throws: ``WebSocketUpgradeWriterError``, and then the writer is where it was.
    public func writeRequest(target: RawSpan, host: RawSpan, fields: borrowing HTTPFieldStore = HTTPFieldStore(),
                             to writer: inout AlignedBytesWriter) throws(WebSocketUpgradeWriterError) {
        guard Set(subprotocols).count == subprotocols.count else { throw .invalidSubprotocol }
        try WebSocketHead.check(subprotocols: subprotocols, extensions: extensions, fields: fields)
        try WebSocketHead.write(to: &writer) { writer throws(HTTP1HeadWriterError) in
            try HTTP1HeadWriter.writeRequestLine(.get, target: target, to: &writer)
            try HTTP1HeadWriter.writeField(name: ("Host" as StaticString).bytes, value: host, to: &writer)
            try WebSocketHead.writeUpgrade(to: &writer)
            try HTTP1HeadWriter.writeField(name: ("Sec-WebSocket-Key" as StaticString).bytes, value: key.span.bytes, to: &writer)
            try HTTP1HeadWriter.writeField(name: ("Sec-WebSocket-Version" as StaticString).bytes, value: ("13" as StaticString).bytes, to: &writer)
            try WebSocketHead.write(subprotocols: subprotocols, extensions: extensions, to: &writer)
            try HTTP1HeadWriter.writeFields(fields, to: &writer)
        }
    }

    /// Reads the server's response, and checks it.
    ///
    /// - Parameter bytes: What was received, from the response's first byte on: at each call the same, with more after it.
    /// - Returns: `nil` if the head isn't all there yet. Other 1xx responses before it are skipped, and are part of what `headByteCount` counts.
    /// - Throws: ``WebSocketUpgradeError``; after ``WebSocketUpgradeError/refused(_:)``, ``refusal`` has the rest of the answer.
    public mutating func response(in bytes: RawSpan) throws(WebSocketUpgradeError) -> WebSocketUpgradeResponse? {
        if let refusal { throw .refused(refusal.status) }
        guard var byteCount = try headByteCount(in: bytes.extracting(droppingFirst: start)) else { return nil }
        while status.kind == .informational, status != .switchingProtocols {
            interimResponseCount += 1
            guard interimResponseCount <= maximumInterimResponseCount else { throw .tooManyInterimResponses }
            start += byteCount
            parser.reset()
            fields.removeAll()
            guard let next = try headByteCount(in: bytes.extracting(droppingFirst: start)) else { return nil }
            byteCount = next
        }
        byteCount += start
        guard status == .switchingProtocols else {
            refusal = WebSocketUpgradeRefusal(status: status, fields: fields, headByteCount: byteCount)
            throw .refused(status)
        }
        guard version == .http1_1 else { throw .notAnUpgrade }
        return try WebSocketUpgradeResponse(fields: fields, headByteCount: byteCount, to: self)
    }

    // MARK: Over HTTP/2 and HTTP/3

    /// The fields of the handshake as an extended CONNECT (RFC 8441, RFC 9220), with the `:protocol` `websocket`: neither a key nor `Upgrade`, which the new stream makes
    /// needless.
    ///
    /// - Parameter fields: As ``writeRequest(target:host:fields:to:)``'s.
    /// - Throws: ``WebSocketUpgradeWriterError``.
    public func streamFields(adding fields: borrowing HTTPFieldStore = HTTPFieldStore()) throws(WebSocketUpgradeWriterError) -> HTTPFieldStore {
        guard Set(subprotocols).count == subprotocols.count else { throw .invalidSubprotocol }
        try WebSocketHead.check(subprotocols: subprotocols, extensions: extensions, fields: fields)
        var result = HTTPFieldStore()
        do throws(HTTPFieldError) {
            try result.append(.secWebsocketVersion, value: ("13" as StaticString).bytes)
            if !subprotocols.isEmpty {
                try result.append(.secWebsocketProtocol, value: subprotocols.joined(separator: ", ").utf8Span.span.bytes)
            }
            if !extensions.isEmpty {
                try result.append(.secWebsocketExtensions, value: extensions.map(\.text).joined(separator: ", ").utf8Span.span.bytes)
            }
            for index in 0..<fields.count { try result.append(fields.field(at: index)) }
        } catch { throw .head(.invalidFieldValue) }
        return result
    }

    /// Checks the final response to an extended CONNECT.
    ///
    /// - Throws: ``WebSocketUpgradeError``; after ``WebSocketUpgradeError/refused(_:)``, for anything but a 2xx, ``refusal`` has the rest of the answer.
    public mutating func response(status: HTTPStatus, fields: HTTPFieldStore) throws(WebSocketUpgradeError) -> WebSocketUpgradeResponse {
        guard status.kind == .successful else {
            refusal = WebSocketUpgradeRefusal(status: status, fields: fields, headByteCount: 0)
            throw .refused(status)
        }
        return try WebSocketUpgradeResponse(agreedIn: fields, headByteCount: 0, to: self)
    }

    private mutating func headByteCount(in bytes: RawSpan) throws(WebSocketUpgradeError) -> Int? {
        do throws(HTTP1Error) {
            while true {
                switch try parser.next(in: bytes) {
                case let .statusLine(line):
                    status = line.status
                    version = line.version
                case let .field(field): try WebSocketHead.append(field, to: &fields)
                case .needsMore: return nil
                case let .end(byteCount): return byteCount
                }
            }
        } catch {
            throw .invalidHead(error)
        }
    }
}

/// A server's agreement to a ``WebSocketClientHandshake``.
public struct WebSocketUpgradeResponse: Sendable {
    /// The subprotocol the server chose, if any, of those offered.
    public let subprotocol: String?
    /// The extensions it agreed to, of those offered: their parameters are for whoever offered them to check.
    public let extensions: [WebSocketExtension]
    /// All its fields: `Set-Cookie` may be among them.
    public let fields: HTTPFieldStore
    /// Where the head ends and the connection begins.
    public let headByteCount: Int

    init(fields: HTTPFieldStore, headByteCount: Int, to handshake: borrowing WebSocketClientHandshake) throws(WebSocketUpgradeError) {
        // To a WebSocket, and nothing else (§4.1).
        guard let upgrade = WebSocketHead.onlyIndex(of: .upgrade, in: fields), fields.field(at: upgrade).value.equalsIgnoringASCIICase(("websocket" as StaticString).bytes),
              WebSocketHead.connectsUpgrade(fields) else { throw .notAnUpgrade }
        let expected = WebSocketAccept.value(forKey: handshake.key.span.bytes)
        guard let accept = WebSocketHead.onlyIndex(of: .secWebsocketAccept, in: fields),
              fields.field(at: accept).value.bytesEqual(expected.span.bytes) else { throw .invalidAccept }
        try self.init(agreedIn: fields, headByteCount: headByteCount, to: handshake)
    }

    /// What's the same whatever the version of HTTP.
    fileprivate init(agreedIn fields: HTTPFieldStore, headByteCount: Int, to handshake: borrowing WebSocketClientHandshake) throws(WebSocketUpgradeError) {
        var subprotocol: String?
        if fields.firstIndex(of: .secWebsocketProtocol) != nil {
            guard let index = WebSocketHead.onlyIndex(of: .secWebsocketProtocol, in: fields) else { throw .invalidSubprotocol }
            let value = fields.field(at: index).value
            guard let offered = handshake.subprotocols.firstIndex(where: { value.bytesEqual($0.utf8Span.span.bytes) }) else { throw .invalidSubprotocol }
            subprotocol = handshake.subprotocols[offered]
        }
        let extensions = try WebSocketHead.extensions(in: fields)
        guard WebSocketHead.isAnswer(extensions, to: handshake.extensions) else { throw .unofferedExtension }

        self.subprotocol = subprotocol
        self.extensions = extensions
        self.fields = fields
        self.headByteCount = headByteCount
    }
}

/// A server's handshake over HTTP/1.1 (RFC 6455 §4.2): a client's request read and checked, then answered.
///
/// ```swift
/// var handshake = WebSocketServerHandshake()
/// guard let request = try handshake.request(in: buffer.unread) else { … }        // receive more, and give all of it again
/// try request.writeResponse(subprotocol: request.subprotocol(from: ["chat.v2", "chat"]), to: &writer)
/// buffer.consume(request.headByteCount)
/// var connection = WebSocketConnection(role: .server)
/// ```
public struct WebSocketServerHandshake: Sendable {
    private var parser: HTTP1RequestParser
    private var isGet = false
    private var target: [UInt8] = []
    private var fields = HTTPFieldStore()

    public init(options: HTTP1ParserOptions = HTTP1ParserOptions()) { parser = HTTP1RequestParser(options: options) }

    /// Reads a client's request, and checks it.
    ///
    /// - Parameter bytes: What was received, from the request's first byte on: at each call the same, with more after it.
    /// - Returns: `nil` if the head isn't all there yet.
    /// - Throws: ``WebSocketUpgradeError``: ``writeRefusal(_:to:)`` answers it.
    public mutating func request(in bytes: RawSpan) throws(WebSocketUpgradeError) -> WebSocketUpgradeRequest? {
        guard let byteCount = try headByteCount(in: bytes) else { return nil }
        guard isGet else { throw .invalidRequest }
        return try WebSocketUpgradeRequest(target: target, fields: fields, headByteCount: byteCount)
    }

    private mutating func headByteCount(in bytes: RawSpan) throws(WebSocketUpgradeError) -> Int? {
        do throws(HTTP1Error) {
            while true {
                switch try parser.next(in: bytes) {
                case let .requestLine(line):
                    isGet = line.knownMethod == .get && line.version == .http1_1
                    target = [UInt8](copying: line.target)
                case let .field(field): try WebSocketHead.append(field, to: &fields)
                case .needsMore: return nil
                case let .end(byteCount): return byteCount
                }
            }
        } catch {
            throw .invalidHead(error)
        }
    }

    /// Writes the response to a request that was refused, after which the connection closes: 400, or 426 with the version there is (RFC 6455 §4.4).
    public static func writeRefusal(_ error: WebSocketUpgradeError, to writer: inout AlignedBytesWriter) throws(WebSocketUpgradeWriterError) {
        try writeRefusal(error.status, to: &writer)
    }

    /// Writes the response to a request that the application doesn't want, whatever its reason: 403 for an origin or a user that may not, 404 for a target there isn't,
    /// 503 for too many clients. The connection closes after it.
    ///
    /// - Parameter status: 300 or above. (426 comes with the version there is, as it has to.)
    public static func writeRefusal(_ status: HTTPStatus, to writer: inout AlignedBytesWriter) throws(WebSocketUpgradeWriterError) {
        precondition(status.code >= 300, "a refusal that isn't one")
        try WebSocketHead.write(to: &writer) { writer throws(HTTP1HeadWriterError) in
            try HTTP1HeadWriter.writeStatusLine(status, to: &writer)
            if status == .upgradeRequired {
                try WebSocketHead.writeUpgrade(to: &writer, connection: "Upgrade, close")
                try HTTP1HeadWriter.writeField(name: ("Sec-WebSocket-Version" as StaticString).bytes, value: ("13" as StaticString).bytes, to: &writer)
            } else {
                try HTTP1HeadWriter.writeField(name: ("Connection" as StaticString).bytes, value: ("close" as StaticString).bytes, to: &writer)
            }
            try HTTP1HeadWriter.writeField(name: ("Content-Length" as StaticString).bytes, value: ("0" as StaticString).bytes, to: &writer)
        }
    }
}

/// A client's request for a WebSocket, as it should be.
public struct WebSocketUpgradeRequest: Sendable {
    /// The request target, as sent.
    public let target: [UInt8]
    /// All the request's fields: `Host`; `Origin`, which a server that browsers can reach has to look at (RFC 6455 §10.2); cookies.
    public let fields: HTTPFieldStore
    /// The subprotocols the client speaks, the one it prefers first.
    public let subprotocols: [String]
    /// The extensions it offers, the one it prefers first.
    public let extensions: [WebSocketExtension]
    /// Where the head ends. (A client waits for the answer before it sends more.)
    public let headByteCount: Int
    /// `Sec-WebSocket-Accept`'s value.
    private let accept: InlineArray<28, UInt8>

    init(target: [UInt8], fields: HTTPFieldStore, headByteCount: Int) throws(WebSocketUpgradeError) {
        // A body would be read as frames.
        guard let host = WebSocketHead.onlyIndex(of: .host, in: fields), WebSocketHead.isHost(fields.field(at: host).value), fields.firstIndex(of: .transferEncoding) == nil,
              WebSocketHead.hasNoContent(fields) else { throw .invalidRequest }
        guard try WebSocketHead.offersWebSocket(fields), WebSocketHead.connectsUpgrade(fields) else { throw .notAnUpgrade }
        guard let version = WebSocketHead.onlyIndex(of: .secWebsocketVersion, in: fields),
              fields.field(at: version).value.bytesEqual(("13" as StaticString).bytes) else { throw .unsupportedVersion }
        guard let key = WebSocketHead.onlyIndex(of: .secWebsocketKey, in: fields),
              WebSocketAccept.isKey(fields.field(at: key).value) else { throw .invalidKey }
        accept = WebSocketAccept.value(forKey: fields.field(at: key).value)

        var subprotocols: [String] = []
        do throws(HTTPFieldValueError) {
            for index in 0..<fields.count where fields.field(at: index).knownName == .secWebsocketProtocol {
                var tokens = HTTPTokenList(fields.field(at: index).value)
                while let token = try tokens.next() { subprotocols.append(String(validUTF8PrefixOf: token)) }
            }
        } catch {
            throw .invalidField(error)
        }
        self.subprotocols = subprotocols
        extensions = try WebSocketHead.extensions(in: fields)
        self.target = target
        self.fields = fields
        self.headByteCount = headByteCount
    }

    /// The subprotocol to agree to: of those the server speaks, the one the client prefers, or `nil` if it asked for none of them. (Then agree to none, and see if the
    /// client goes on, or refuse.)
    public func subprotocol(from supported: [String]) -> String? { subprotocols.first(where: supported.contains) }

    /// Writes the response that agrees: 101. After it the connection is a WebSocket.
    ///
    /// - Parameters:
    ///   - subprotocol: One of the client's (checked), or `nil`: ``subprotocol(from:)``.
    ///   - extensions: Those agreed to, of the client's offers (checked by name), none twice, with the parameters agreed.
    ///   - fields: The others, such as `Set-Cookie`. None of the handshake's own (checked).
    /// - Throws: ``WebSocketUpgradeWriterError``, and then the writer is where it was: a refusal can be written instead.
    public func writeResponse(subprotocol: String? = nil, extensions: [WebSocketExtension] = [], fields: borrowing HTTPFieldStore = HTTPFieldStore(),
                              to writer: inout AlignedBytesWriter) throws(WebSocketUpgradeWriterError) {
        guard subprotocol.map(subprotocols.contains) ?? true else { throw .invalidSubprotocol }
        guard WebSocketHead.isAnswer(extensions, to: self.extensions) else { throw .invalidExtension }
        let subprotocols = subprotocol.map { [$0] } ?? []
        try WebSocketHead.check(subprotocols: subprotocols, extensions: extensions, fields: fields)
        try WebSocketHead.write(to: &writer) { writer throws(HTTP1HeadWriterError) in
            try HTTP1HeadWriter.writeStatusLine(.switchingProtocols, to: &writer)
            try WebSocketHead.writeUpgrade(to: &writer)
            try HTTP1HeadWriter.writeField(name: ("Sec-WebSocket-Accept" as StaticString).bytes, value: accept.span.bytes, to: &writer)
            try WebSocketHead.write(subprotocols: subprotocols, extensions: extensions, to: &writer)
            try HTTP1HeadWriter.writeFields(fields, to: &writer)
        }
    }
}

/// `Sec-WebSocket-Key` and what answers it (RFC 6455 §4.2.2).
enum WebSocketAccept {
    static func encoded<let count: Int>(_ bytes: RawSpan) -> InlineArray<count, UInt8> {
        var text = InlineArray<count, UInt8>(repeating: 0)
        var span = text.mutableSpan
        var writer = AlignedBytesWriter(&span)
        // (24 characters for 16 bytes, 28 for 20: there's room.)
        do throws(BytesError) { try Base64.encode(bytes, into: &writer) } catch { preconditionFailure("no room for a key") }
        return text
    }

    /// The SHA-1 of the key as it's written and a constant, in Base64.
    static func value(forKey key: RawSpan) -> InlineArray<28, UInt8> {
        var hash = SHA1()
        hash.update(key)
        hash.update(("258EAFA5-E914-47DA-95CA-C5AB0DC85B11" as StaticString).bytes)
        var digest = InlineArray<20, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var room = span.mutableBytes
        hash.finalize(into: &room)
        return encoded(digest.span.bytes)
    }

    /// Whether it's 16 bytes in Base64.
    static func isKey(_ key: RawSpan) -> Bool {
        guard key.byteCount == 24 else { return false }
        var bytes = InlineArray<18, UInt8>(repeating: 0)
        var span = bytes.mutableSpan
        var writer = AlignedBytesWriter(&span)
        do throws(LocatedBytesError) { try Base64.decode(key, into: &writer) } catch { return false }
        return writer.position.byteOffset == 16
    }
}

/// What both ends do with heads.
enum WebSocketHead {
    static func append(_ field: HTTPFieldView, to fields: inout HTTPFieldStore) throws(HTTP1Error) {
        // (The parser has checked it; only a store past its limits, beyond a head's, refuses one.)
        do throws(HTTPFieldError) { try fields.append(field) } catch { throw .headTooLarge }
    }

    /// Where the field is, if there's one of it.
    static func onlyIndex(of name: HTTPFieldName, in fields: borrowing HTTPFieldStore) -> Int? {
        guard let index = fields.firstIndex(of: name), fields.firstIndex(of: name, from: index &+ 1) == nil else { return nil }
        return index
    }

    /// Whether `websocket` is among the protocols the client would change to (RFC 9110 §7.8), of any case, and of no version: `websocket, HTTP/2.0`.
    static func offersWebSocket(_ fields: borrowing HTTPFieldStore) throws(WebSocketUpgradeError) -> Bool {
        var isOffered = false
        do throws(HTTPFieldValueError) {
            for index in 0..<fields.count where fields.field(at: index).knownName == .upgrade {
                var protocols = HTTPUpgradeList(fields.field(at: index).value)
                while let offered = try protocols.next() {
                    if offered.version == nil, offered.name.equalsIgnoringASCIICase(("websocket" as StaticString).bytes) { isOffered = true }
                }
            }
        } catch {
            throw .invalidField(error)
        }
        return isOffered
    }

    /// Whether `Connection` has `Upgrade`, among others and in any case.
    static func connectsUpgrade(_ fields: borrowing HTTPFieldStore) -> Bool {
        for index in 0..<fields.count where fields.field(at: index).knownName == .connection {
            if HTTPTokenList.contains(fields.field(at: index).value, "upgrade") { return true }
        }
        return false
    }

    static func isHost(_ value: RawSpan) -> Bool {
        do throws(HTTPFieldValueError) { _ = try HTTPHost(parsing: value) } catch { return false }
        return true
    }

    /// Whether each of `chosen` was offered, and none is there twice: what's offered more than once is one extension with other parameters (RFC 7692 §5.1).
    static func isAnswer(_ chosen: [WebSocketExtension], to offered: [WebSocketExtension]) -> Bool {
        let names = Set(chosen.map(\.name))
        return names.count == chosen.count && names.isSubset(of: offered.map(\.name))
    }

    /// What a head's writer wouldn't see: values that are two, and fields that contradict the handshake's.
    static func check(subprotocols: [String], extensions: [WebSocketExtension], fields: borrowing HTTPFieldStore) throws(WebSocketUpgradeWriterError) {
        func isToken(_ text: String) -> Bool { WebSocketExtension.isToken(text.utf8Span.span.bytes) }
        guard subprotocols.allSatisfy(isToken) else { throw .invalidSubprotocol }
        guard extensions.allSatisfy({ isToken($0.name) && $0.parameters.allSatisfy { isToken($0.name) && ($0.value.map(isToken) ?? true) } }) else { throw .invalidExtension }
        for index in 0..<fields.count {
            let field = fields.field(at: index), prefix = ("sec-websocket-" as StaticString).bytes
            if field.name.byteCount >= prefix.byteCount, field.name.extracting(..<prefix.byteCount).equalsIgnoringASCIICase(prefix) { throw .reservedField }
            switch field.knownName {
            case .host, .upgrade, .connection, .contentLength, .transferEncoding: throw .reservedField
            default: break
            }
        }
    }

    /// Writes a head and its end, or nothing.
    static func write(to writer: inout AlignedBytesWriter,
                      _ body: (inout AlignedBytesWriter) throws(HTTP1HeadWriterError) -> Void) throws(WebSocketUpgradeWriterError) {
        let start = writer.position
        do throws(HTTP1HeadWriterError) {
            try body(&writer)
            try HTTP1HeadWriter.writeEnd(to: &writer)
        } catch {
            writer.rewind(to: start)
            throw .head(error)
        }
    }

    static func hasNoContent(_ fields: borrowing HTTPFieldStore) -> Bool {
        guard fields.firstIndex(of: .contentLength) != nil else { return true }
        guard let index = onlyIndex(of: .contentLength, in: fields) else { return false }
        return HTTPToken.contentLength(fields.field(at: index).value) == 0
    }

    static func extensions(in fields: borrowing HTTPFieldStore) throws(WebSocketUpgradeError) -> [WebSocketExtension] {
        var result: [WebSocketExtension] = []
        for index in 0..<fields.count where fields.field(at: index).knownName == .secWebsocketExtensions {
            do throws(HTTPFieldValueError) { result += try WebSocketExtension.parse(fields.field(at: index).value) } catch { throw .invalidField(error) }
        }
        return result
    }

    static func writeUpgrade(to writer: inout AlignedBytesWriter, connection: StaticString = "Upgrade") throws(HTTP1HeadWriterError) {
        try HTTP1HeadWriter.writeField(name: ("Upgrade" as StaticString).bytes, value: ("websocket" as StaticString).bytes, to: &writer)
        try HTTP1HeadWriter.writeField(name: ("Connection" as StaticString).bytes, value: connection.bytes, to: &writer)
    }

    static func write(subprotocols: [String], extensions: [WebSocketExtension], to writer: inout AlignedBytesWriter) throws(HTTP1HeadWriterError) {
        if !subprotocols.isEmpty {
            let value = subprotocols.joined(separator: ", ")
            try HTTP1HeadWriter.writeField(name: ("Sec-WebSocket-Protocol" as StaticString).bytes, value: value.utf8Span.span.bytes, to: &writer)
        }
        if !extensions.isEmpty {
            let value = extensions.map(\.text).joined(separator: ", ")
            try HTTP1HeadWriter.writeField(name: ("Sec-WebSocket-Extensions" as StaticString).bytes, value: value.utf8Span.span.bytes, to: &writer)
        }
    }
}
