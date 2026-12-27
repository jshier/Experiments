public import HTTPBytes

/// A QUIC stream's identifier (RFC 9000 §2.1), 0 through 2⁶² − 1: its low two bits say who opened it (0: the client) and whether
/// it goes both ways (0) or one.
@frozen
public struct HTTP3StreamID: Sendable, Hashable, Comparable, RawRepresentable, CustomStringConvertible {
    public let rawValue: UInt64
    @inlinable public init(rawValue: UInt64) { self.rawValue = rawValue }
    @inlinable public init(_ rawValue: UInt64) { self.rawValue = rawValue }

    /// Whether it's a request's: opened by the client, both ways.
    @inlinable public var isRequest: Bool { rawValue & 3 == 0 }
    @inlinable public var isServerInitiated: Bool { rawValue & 1 != 0 }
    @inlinable public var isBidirectional: Bool { rawValue & 2 == 0 }

    @inlinable public static func <(lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String { "stream \(rawValue)" }
}

/// What an ``HTTP3ClientConnection`` advertises, and its limits against hostile servers.
public struct HTTP3ClientOptions: Sendable, Hashable {
    /// SETTINGS_QPACK_MAX_TABLE_CAPACITY: the memory for the dynamic table of the server's encoder.
    public var tableCapacity = 4_096
    /// SETTINGS_QPACK_BLOCKED_STREAMS, up to 1,024: the responses whose fields may wait for the server's encoder stream.
    public var maximumBlockedStreams = 100
    /// The most of the server's memory for a dynamic table to use for requests' fields. Requests never wait for it: they
    /// refer only to what the server said it has.
    public var encoderTableCapacity = 4_096
    /// SETTINGS_MAX_FIELD_SECTION_SIZE (name + value + 32 per field): a response with a larger header or trailer section is
    /// reset. The default is what curl accepts of HTTP/1 heads.
    public var maximumFieldSectionSize = 300 << 10
    /// The replies (QPACK's acknowledgments) that may wait unsent. A server that asks for more without reading them gets
    /// H3_EXCESSIVE_LOAD.
    public var maximumPendingReplyByteCount = 16 << 10
    /// The frames and streams that carry nothing (empty DATA, unknown types, GOAWAY, …) a server may send without progress
    /// between them: a response's head clears the count, and data either way lowers it, by 16 a frame and one more for
    /// each 64 bytes, and time by one each tenth of a second (``HTTP3ClientConnection/passTime(to:)``). Past it, H3_EXCESSIVE_LOAD.
    public var maximumIdleFrameCount = 10_000
    /// The interim (1xx) responses before a final one.
    public var maximumInterimResponseCount = 100
    /// SETTINGS_H3_DATAGRAM (RFC 9297): whether this end takes HTTP datagrams. The transport has to take QUIC's DATAGRAM frames then.
    public var receivesDatagrams = false
    /// Whether the server may open WebTransport streams, both ways and one, told by ``HTTP3ClientEvent/webTransportStream(_:)``. Without it one
    /// that goes both ways is an error, and one that doesn't is refused.
    public var acceptsWebTransportStreams = false
    /// Settings of protocols over HTTP/3, sent after those above: at most eight, none of them HTTP/3's own, one of HTTP/2's (RFC 9114 §7.2.4.1), or there twice.
    public var additionalSettings: [HTTP3Setting] = []

    public init() {}
}

/// What ``HTTP3ClientConnection/next(in:isFinished:on:consumed:)`` found. For each request: any number of interim heads
/// (``head(_:_:)``, ``field(_:_:)``…, ``headEnd(_:_:)``), the final one, data, trailers (``trailers(_:)`` and fields) if there
/// are any, then ``end(_:)``; or ``reset(_:_:)`` at any point, after which nothing comes for the stream.
public enum HTTP3ClientEvent: ~Escapable {
    /// A response's head begins: its status.
    case head(HTTP3StreamID, HTTPStatus)
    /// A field of the head or of the trailers begun last: valid until the next call.
    case field(HTTP3StreamID, HTTPFieldView)
    /// The head's end. An interim one (``HTTP3ResponseHead/isInterim``) is followed by another.
    case headEnd(HTTP3StreamID, HTTP3ResponseHead)
    /// The next bytes of the body: what has arrived of a DATA frame, not always a whole one.
    case data(HTTP3StreamID, RawSpan)
    /// Trailers begin: their fields follow, then the end.
    case trailers(HTTP3StreamID)
    /// The response is complete, its length as its head said. The request may still have body to send: go on sending it, or
    /// ``HTTP3ClientConnection/cancel(_:)`` it, and reset the transport's stream with H3_NO_ERROR.
    case end(HTTP3StreamID)
    /// The stream is over before its response was complete. Unless the server reset it, do so in the transport, both ways, with
    /// the reset's code.
    case reset(HTTP3StreamID, HTTP3StreamReset)
    /// A response that waited for the server's encoder stream can go on: read its stream again, even if nothing new arrived on
    /// it.
    case unblocked(HTTP3StreamID)
    /// A stream of the server's that says nothing to this client (an unknown or reserved type, RFC 9114 §6.2), or one of too many that are cut in their first
    /// bytes: ask the transport to stop receiving on it, with the code (and, if it goes both ways, reset it), and give no more of it to the connection.
    case stopReceiving(HTTP3StreamID, HTTP3ErrorCode)
    /// The server opened a stream for a WebTransport session, whose identifier has been read: what follows the bytes consumed is the session's, and so is the
    /// stream from now on. Don't give any more of it to the connection.
    case webTransportStream(HTTP3WebTransportStream)
    /// GOAWAY: no new requests. Those on streams before `firstRefused` go on; a ``reset(_:_:)`` follows for each other one.
    case goingAway(firstRefused: HTTP3StreamID)
    /// Nothing more in these bytes: write what ``HTTP3ClientConnection/nextSegment`` says waits, then wait for more.
    case needsMore
}

/// A response's head, when it ends. (Whether a body follows only the stream's end tells, unless ``contentLength`` is 0.)
@frozen
public struct HTTP3ResponseHead: Sendable, Hashable {
    public let status: HTTPStatus
    /// The body's length as `content-length` gives it: `nil` if it doesn't, 0 for a response that has no body whatever
    /// the field says (to HEAD, 204, 304). DATA is held to it.
    public let contentLength: Int?

    /// Whether the final response is still to come (1xx).
    @inlinable public var isInterim: Bool { status.code < 200 }
}

/// Why a stream ended early.
@frozen
public struct HTTP3StreamReset: Sendable, Hashable {
    @frozen
    public enum Cause: Sendable, Hashable {
        /// The server reset the stream.
        case peer
        /// The server's GOAWAY said it won't process the request.
        case goingAway
        /// A field RFC 9114 §4.2–4.3 doesn't allow, or a missing `:status`.
        case malformedFields(HTTP3FieldError)
        /// No HTTP response (§4.1.2): an end before the final head, a 101 (§4.5), or an invalid `content-length`.
        case malformedMessage
        /// More or less DATA than `content-length` said (§4.1.2).
        case contentLengthMismatch
        /// Fields past ``HTTP3ClientOptions/maximumFieldSectionSize``.
        case fieldSectionTooLarge
        /// More than ``HTTP3ClientOptions/maximumInterimResponseCount``.
        case tooManyInterimResponses
    }

    public let cause: Cause
    /// The code received (``Cause-swift.enum/peer``), or to reset the transport's stream with.
    public let code: HTTP3ErrorCode

    @inlinable
    public init(cause: Cause, code: HTTP3ErrorCode) {
        self.cause = cause
        self.code = code
    }

    /// Whether the server promises it did nothing with the request (RFC 9114 §4.1.1, §5.2: H3_REQUEST_REJECTED, or a stream
    /// GOAWAY refused): it can be sent again, whatever its method, on another connection. For any other reset, as for a
    /// connection that closes or fails, only an idempotent request can.
    @inlinable
    public var isUnprocessed: Bool { cause == .goingAway || cause == .peer && code == .requestRejected }
}

/// Why ``HTTP3ClientConnection/openStream(_:method:scheme:authority:path:fields:endStream:)`` queued nothing. Nothing about the
/// connection changed.
@frozen
public enum HTTP3OpenStreamError: Error, Sendable, Hashable {
    /// The connection takes no new requests (GOAWAY either way, or a connection error): use another.
    case connectionClosing
    /// The request can't be sent as HTTP/3: a method that isn't a token; a scheme or path missing, or present with CONNECT; no
    /// authority; a control character, space, or userinfo where none may be.
    case invalidRequest
    /// The field at this index has a name or value HTTP/3 doesn't allow, is a pseudo-header field, or is `host`
    /// (`authority` says it).
    case invalidField(at: Int)
    /// The server doesn't allow extended CONNECT (RFC 9220), or hasn't said so yet (``HTTP3ClientConnection/hasPeerSettings``).
    case extendedConnectUnsupported
    /// More fields than the server's SETTINGS_MAX_FIELD_SECTION_SIZE allows (RFC 9114 §4.2.2).
    case fieldSectionTooLarge
}

/// The next of what a connection has to write on one of its streams: `bytes` of its own, then `bodyByteCount` of the
/// caller's, then the stream's end if ``endsStream``.
public struct HTTP3OutputSegment: ~Escapable {
    public let stream: HTTP3StreamID
    public let bytes: RawSpan
    /// The caller's bytes that come right after `bytes`: the next ones of those
    /// ``HTTP3ClientConnection/sendData(byteCount:endStream:on:)`` framed that haven't been written.
    public let bodyByteCount: Int
    /// Whether the stream's sending side ends after these: finish it in the transport once all of them are written. There may
    /// be none.
    public let endsStream: Bool

    /// All of its bytes, the connection's and the caller's.
    public var byteCount: Int { bytes.byteCount &+ bodyByteCount }

    @_lifetime(copy bytes)
    init(stream: HTTP3StreamID, bytes: RawSpan, bodyByteCount: Int, endsStream: Bool) {
        self.stream = stream
        self.bytes = bytes
        self.bodyByteCount = bodyByteCount
        self.endsStream = endsStream
    }
}
