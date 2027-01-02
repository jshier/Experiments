internal import BytesSockets
internal import Darwin
public import HTTPBytes

/// What a transfer did, for `--write-out`, the progress meter, and `--retry`. Times are `now()`'s, 0 for what didn't
/// happen; counts cover the last request unless they say otherwise.
public struct TransferInfo: Sendable {
    // MARK: Times

    /// The transfer's start, redirects included: when it was asked for, where it had to wait for its turn.
    public var started: UInt64 = 0
    /// Its turn had come.
    var begun: UInt64 = 0
    /// The last request's start: what comes before it was spent on redirects.
    public var requestStarted: UInt64 = 0
    /// The name was resolved.
    public var resolved: UInt64 = 0
    /// The connection was made.
    public var connected: UInt64 = 0
    /// The TLS handshake ended.
    public var secured: UInt64 = 0
    /// The request was about to be sent.
    public var readyToSend: UInt64 = 0
    /// The request, body included, was sent.
    public var sent: UInt64 = 0
    /// The response's first byte came.
    public var firstByte: UInt64 = 0
    /// The transfer ended.
    public var ended: UInt64 = 0

    // MARK: Counts

    /// Body bytes received, as sent (before content decoding).
    public var downloaded = 0
    /// Body bytes sent.
    public var uploaded = 0
    /// The body's size as announced, or -1: for a request's answer that hasn't begun, too.
    public var expectedDownload = -1
    /// The body's size to send, or -1.
    public var expectedUpload = -1
    /// Bytes of every head received, redirects and interim responses included.
    public var headerByteCount = 0
    /// Bytes of every request head sent, and of the bodies but the last request's, which is ``uploaded``.
    public var requestByteCount = 0
    /// Fields in the last response's head.
    public var headerCount = 0
    /// Connections made.
    public var connectionCount = 0
    /// Which of the client's connections it was last on, from 0; -1 without one.
    public var connectionNumber = -1
    /// Whether the last request went over one that was there already, or was made for another.
    public var isConnectionReused = false
    /// Those of them whose TLS session is an earlier one's.
    public private(set) var resumedSessionCount = 0
    /// Whether the one that was made for the last request is among them.
    public internal(set) var isSessionResumed = false
    /// The request's bytes the server took as early data; less than 0 if it left as many aside.
    public var earlyDataByteCount = 0
    /// Redirects followed.
    public var redirectCount = 0
    /// Attempts after the first (`--retry`).
    public var retryCount = 0
    /// How often the request went out, or was about to, but for those times that its server said it did nothing with it.
    var openTryCount = 0
    /// Whether a server may have acted on it, or on one that it was redirected from.
    var mayHaveArrived: Bool { openTryCount > 0 || redirectCount > 0 }

    /// The server did nothing with the last try, as it says. (Not for one that went as early data: who says so then may be anybody.)
    mutating func wasLeftUndone() { if earlyDataByteCount == 0, openTryCount > 0 { openTryCount &-= 1 } }

    // MARK: The last response

    /// Its status code, or 0 without one.
    public var status = 0
    /// A proxy's answer to `CONNECT`, or 0.
    public var connectStatus = 0
    /// Whether a proxy was on the way to the last server, of any kind, or was to be.
    public var usesProxy = false
    /// Its version, or `nil` without one.
    public var version: HTTPVersion?
    /// Its `Content-Type`'s bytes, empty without one.
    public var contentType: [UInt8] = []
    /// Where it would have redirected to, when redirects aren't followed or the limit was reached: an absolute URL.
    public var redirectURL: [UInt8] = []
    /// The URL last requested.
    public var effectiveURL: [UInt8] = []
    /// The method last used.
    public var method: [UInt8] = []
    /// The `Referer` a redirect made (``RequestOptions/refersAutomatically``), or empty: then it's the one that was asked for.
    public internal(set) var referer: [UInt8] = []
    /// Its fields' names and values as received, `name: value` lines with CR LF, kept only when asked for
    /// (`%{header_json}`, `%header{…}`).
    public var headerLines: [UInt8] = []

    // MARK: The connection

    /// The addresses of both ends as text, empty without a connection.
    public var remoteAddress = "", localAddress = ""
    public var remotePort = 0, localPort = 0
    /// What the server of the connection that was last made for it showed of itself, and the `https` proxy on the way, if ``TransferOptions/wantsCertificates`` asked for
    /// it: also of one that wasn't trusted. `nil` over a connection that was there already.
    public internal(set) var certificates: ServerCertificates?, proxyCertificates: ServerCertificates?

    public init() {}

    /// Before a request: nothing of its bodies has come or gone, and nobody has said how much will.
    mutating func resetCounts() {
        requestByteCount &+= uploaded
        (downloaded, uploaded, expectedDownload, expectedUpload) = (0, 0, -1, -1)
    }

    /// The connection just made for it went on from an earlier one's TLS session.
    mutating func didResumeSession() {
        resumedSessionCount &+= 1
        isSessionResumed = true
    }
}
