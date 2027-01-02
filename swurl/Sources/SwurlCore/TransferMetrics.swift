/// How a request went: what of its time went where, and over which connection.
///
/// ```swift
/// let answer = try await client.response(to: url)
/// print(answer.metrics.total ?? .zero, answer.metrics.isConnectionReused)
/// ```
///
/// The parts are the last request's, where redirects led to several: what came before it is ``redirecting``. A connection that was there already took no time to make: then ``nameLookup``, ``connecting``, and
/// ``securing`` are `nil`.
///
/// A response in one piece has all of them. One that's read as it comes has those that are known with its head (``StreamingResponse/metrics``), and all once it's over
/// (``ResponseBody/metrics``), however it ended. A request that failed before that has none.
public struct TransferMetrics: Sendable {
    // MARK: Time

    /// From when the request was asked for to the response's end, redirects included; `nil` until that has come.
    public var total: Duration?
    /// Until it was its turn: as many were under way as there may be (``AsyncClientLimits/maximumCount``).
    public var queued: Duration
    /// What was spent on the requests before the last one.
    public var redirecting: Duration
    /// Until the host's name had an address. (Waiting for a connection that somebody else gave back or was making is in here if one had to be made after all.)
    public var nameLookup: Duration?
    /// From there until the connection was made, a proxy's tunnel left out.
    public var connecting: Duration?
    /// From there until TLS' handshake was over: nothing over HTTP/3, whose connection and handshake are one.
    public var securing: Duration?
    /// From the last request's start, connection and all, until its response's first byte.
    public var firstByte: Duration

    // MARK: Bytes

    /// The body's bytes that came, as they were sent: before they were decoded, if it was compressed.
    public var receivedByteCount: Int
    /// The request's body's bytes that went out.
    public var sentByteCount: Int

    // MARK: Connection

    /// Whether the last request went over a connection that was there, or on its way, for another.
    public var isConnectionReused: Bool
    /// Whether a connection that was made for it went on from an earlier one's TLS session.
    public var isSessionResumed: Bool
    /// How many redirects were followed. (A server that asked who's there, and was told, counts as one, as in curl.)
    public var redirectCount: Int
    /// The other end's address, a proxy's if there's one, if ``TransferOptions/wantsAddresses`` asked for it; empty if not.
    public var remoteAddress: String
    /// Its port, or 0.
    public var remotePort: Int

    /// - Parameter isOver: Whether the response has ended.
    init(_ info: borrowing TransferInfo, isOver: Bool) {
        func time(_ from: UInt64, _ to: UInt64) -> Duration { .nanoseconds(to > from ? Int64(clamping: to &- from) : 0) }
        // (Before that it's an earlier request's end that's there, if any.)
        total = !isOver || info.ended == 0 ? nil : time(info.started, info.ended)
        queued = time(info.started, info.begun)
        redirecting = time(info.begun, info.requestStarted)
        isConnectionReused = info.isConnectionReused
        if info.isConnectionReused || info.connected == 0 {
            (nameLookup, connecting, securing) = (nil, nil, nil)
        } else {
            nameLookup = time(info.requestStarted, info.resolved)
            connecting = time(info.resolved, info.connected)
            // (An earlier hop's isn't this one's.)
            securing = info.secured < info.connected ? nil : time(info.connected, info.secured)
        }
        firstByte = time(info.requestStarted, info.firstByte)
        (receivedByteCount, sentByteCount) = (info.downloaded, info.uploaded)
        isSessionResumed = info.isSessionResumed
        redirectCount = info.redirectCount
        (remoteAddress, remotePort) = (info.remoteAddress, info.remotePort)
    }
}
