import Bytes
public import HTTPBytes

/// What an ``HTTP2ClientConnection`` advertises, and its limits against hostile servers.
public struct HTTP2ClientOptions: Sendable, Hashable {
    /// SETTINGS_INITIAL_WINDOW_SIZE: how much of one response a server may send ahead of what's been read. Nothing here
    /// buffers data, so a window costs no memory: the driver holds a server back by not receiving. Large, so that a
    /// transfer never waits for an update; updates go out once half a window has arrived.
    public var streamWindowSize = 32 << 20
    /// Whether, where windows open as ``HTTP2ClientConnection/didConsume(_:on:now:)`` says, a long response's server is told of less than that once more only fills the queue before the
    /// narrowest place on the path (`ReceiveWindow`), so that what else comes over the connection doesn't wait there. Each response has all of its window at first.
    public var windowsFollowPath = false
    /// The window of a stream another protocol has (``HTTP2ClientConnection/openTunnel(protocol:scheme:authority:path:fields:)``): what its reader may have to
    /// hold, since the server's window opens only as that says. A megabyte.
    public var tunnelWindowSize = 1 << 20
    /// Whether a response's window opens again as its data arrives, which is for a reader that keeps nothing. If not, it opens as ``HTTP2ClientConnection/didConsume(_:on:now:)``
    /// says, as a tunnel's always does: then ``streamWindowSize``, more than 0, is what a response may have to be held of, and whatever arrives of one must be
    /// counted there in the end, wanted or not, or the server stops. The connection's window opens as data arrives in any case: one that isn't read stops no other.
    public var opensWindowsOnArrival = true
    /// The connection's window, over all its streams: raised from RFC 9113's 65,535 by a WINDOW_UPDATE sent with SETTINGS.
    public var connectionWindowSize = 64 << 20
    /// SETTINGS_MAX_FRAME_SIZE, 16,384 through 2²⁴ − 1. The receive buffer must hold a frame that isn't DATA whole:
    /// ``HTTP2ClientConnection/minimumReceiveCapacity``.
    public var maximumFrameSize = 16_384
    /// SETTINGS_HEADER_TABLE_SIZE: the memory for HPACK's dynamic table.
    public var headerTableSize = 4_096
    /// SETTINGS_MAX_HEADER_LIST_SIZE (name + value + 32 per field): a response with a larger header or trailer section is
    /// reset. The default is what curl accepts of HTTP/1 heads.
    public var maximumHeaderListSize = 300 << 10
    /// Whether a request past the server's SETTINGS_MAX_HEADER_LIST_SIZE is refused with
    /// ``HTTP2OpenStreamError/headerListTooLarge`` rather than sent. The limit is advisory (RFC 9113 §6.5.2): curl, for one,
    /// sends anyway, and leaves the refusal to the server.
    public var checksServerHeaderListSize = true
    /// The replies (acknowledgments, window updates, resets) that may wait unsent. A server that asks for more without
    /// reading them gets ENHANCE_YOUR_CALM; a driver sends what waits before it receives again, so an honest one never
    /// comes near.
    public var maximumPendingReplyByteCount = 16 << 10
    /// The frames that carry nothing (PING, SETTINGS, WINDOW_UPDATE, PRIORITY, empty DATA, unknown types, …) a server may
    /// send without progress between them: a response's head clears the count, and data either way lowers it, by 16 and
    /// one more for each 64 bytes (a whole body sent, a small message's say, by at least four), and time by one each tenth of a second
    /// (``HTTP2ClientConnection/passTime(to:)``). Past it, ENHANCE_YOUR_CALM.
    public var maximumIdleFrameCount = 10_000
    /// The interim (1xx) responses before a final one.
    public var maximumInterimResponseCount = 100

    public init() {}
}

/// What ``HTTP2ClientConnection/next(in:consumed:)`` found. For each stream: any number of interim heads (``head(_:_:)``,
/// ``field(_:_:)``…, ``headEnd(_:_:)``), the final one, data, trailers (``trailers(_:)`` and fields) if there are any, then
/// ``end(_:)``; or ``reset(_:_:)`` at any point, after which nothing comes for the stream.
public enum HTTP2ClientEvent: ~Escapable {
    /// A response's head begins: its status.
    case head(HTTP2StreamID, HTTPStatus)
    /// A field of the head or of the trailers begun last: valid until the next call.
    case field(HTTP2StreamID, HTTPFieldView)
    /// The head's end. An interim one (``HTTP2ResponseHead/isInterim``) is followed by another.
    case headEnd(HTTP2StreamID, HTTP2ResponseHead)
    /// The next bytes of the body: what has arrived of a DATA frame, not always a whole one.
    case data(HTTP2StreamID, RawSpan)
    /// Trailers begin: their fields follow, then the end.
    case trailers(HTTP2StreamID)
    /// The response is complete, its length as its head said. The request may still have body to send: go on sending it, or
    /// ``HTTP2ClientConnection/cancel(_:_:)`` the stream with NO_ERROR.
    case end(HTTP2StreamID)
    /// The stream is over before its response was complete (or, after ``end(_:)``, before the whole request was sent:
    /// the server doesn't want the rest). What was framed of it and not begun is taken back
    /// (``HTTP2ClientConnection/framedByteCount(on:)``).
    case reset(HTTP2StreamID, HTTP2StreamReset)
    /// GOAWAY: no new streams. Those up to `lastStream` go on; a ``reset(_:_:)`` follows for each one after it.
    case goingAway(lastStream: HTTP2StreamID, HTTP2ErrorCode, debugData: RawSpan)
    /// Nothing more in these bytes: send what ``HTTP2ClientConnection/hasOutput`` says waits, then receive.
    case needsMore
}

/// A response's head, when it ends.
@frozen
public struct HTTP2ResponseHead: Sendable, Hashable {
    public let status: HTTPStatus
    /// The body's length as `content-length` gives it: `nil` if it doesn't, 0 for a response that has no body whatever
    /// the field says (to HEAD, 204, 304). DATA is held to it.
    public let contentLength: Int?
    /// Whether nothing follows but ``HTTP2ClientEvent/end(_:)``: no body and no trailers.
    public let endsStream: Bool

    /// Whether the final response is still to come (1xx).
    @inlinable public var isInterim: Bool { status.code < 200 }
}

/// Why a stream ended early.
@frozen
public struct HTTP2StreamReset: Sendable, Hashable {
    @frozen
    public enum Cause: Sendable, Hashable {
        /// The server's RST_STREAM.
        case peer
        /// The server's GOAWAY said it won't process the stream.
        case goingAway
        /// A field RFC 9113 §8.2–8.3 doesn't allow, or a missing `:status`.
        case malformedFields(HTTP2FieldError)
        /// Frames that make no HTTP response (§8.1): data before the head, trailers that don't end the stream, an
        /// interim response that does, trailers in a tunnel (§8.5), a 101 (§8.6), or an invalid `content-length`.
        case malformedMessage
        /// More or less DATA than `content-length` said (§8.1.1).
        case contentLengthMismatch
        /// Fields past ``HTTP2ClientOptions/maximumHeaderListSize``.
        case headerListTooLarge
        /// More than ``HTTP2ClientOptions/maximumInterimResponseCount``.
        case tooManyInterimResponses
        /// A frame its stream couldn't take: past the window, after the end, or malformed (§5.4.2).
        case frame
    }

    public let cause: Cause
    /// The code received (``Cause-swift.enum/peer``, ``Cause-swift.enum/goingAway``), or sent in RST_STREAM.
    public let code: HTTP2ErrorCode

    @inlinable
    public init(cause: Cause, code: HTTP2ErrorCode) {
        self.cause = cause
        self.code = code
    }

    /// Whether the server promises it did nothing with the request (RFC 9113 §8.7: REFUSED_STREAM, or a stream past
    /// GOAWAY's last): it can be sent again, whatever its method, on another connection or a later stream. For any other
    /// reset, as for a connection that closes or fails, only an idempotent request can.
    @inlinable
    public var isUnprocessed: Bool { cause == .goingAway || cause == .peer && code == .refusedStream }
}

/// Why ``HTTP2ClientConnection/openStream(method:scheme:authority:path:fields:endStream:)`` sent nothing. Nothing about the
/// connection changed.
@frozen
public enum HTTP2OpenStreamError: Error, Sendable, Hashable {
    /// As many streams are open as the server allows: wait for one to end.
    case tooManyStreams
    /// The connection takes no new streams (GOAWAY either way, a connection error, or no identifiers left): use another.
    case connectionClosing
    /// The request can't be sent as HTTP/2: a method that isn't a token; a scheme or path missing, or present with CONNECT;
    /// a control character, space, or userinfo where none may be.
    case invalidRequest
    /// The field at this index has a name or value HTTP/2 doesn't allow, is a pseudo-header field, or is `host`
    /// (`authority` says it).
    case invalidField(at: Int)
    /// The server doesn't allow extended CONNECT (RFC 8441), or hasn't said so yet (``HTTP2ClientConnection/hasPeerSettings``).
    case extendedConnectUnsupported
    /// More fields than the server's SETTINGS_MAX_HEADER_LIST_SIZE allows (RFC 9113 §6.5.2), with
    /// ``HTTP2ClientOptions/checksServerHeaderListSize``.
    case headerListTooLarge
}

/// A piece of what a connection has to send: `bytes` of its own, then `bodyByteCount` of the caller's for `stream`.
public struct HTTP2OutputSegment: ~Escapable {
    public let bytes: RawSpan
    /// The caller's bytes that come right after `bytes`: the next ones of those
    /// ``HTTP2ClientConnection/sendData(byteCount:endStream:on:)`` framed that haven't been sent.
    public let bodyByteCount: Int
    /// Whose bytes they are (stream 0 when there are none).
    public let stream: HTTP2StreamID

    @_lifetime(copy bytes)
    init(bytes: RawSpan, bodyByteCount: Int, stream: HTTP2StreamID) {
        self.bytes = bytes
        self.bodyByteCount = bodyByteCount
        self.stream = stream
    }
}
