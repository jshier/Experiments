public import Bytes
public import HTTPBytes

/// A client's side of an HTTP/2 connection (RFC 9113), without I/O: bytes received go in and events come out, requests go in
/// and bytes to send come out. It keeps the streams' states, both directions' flow control, HPACK's tables, and the
/// protocol's rules; whoever drives it has the socket, the clock, and the bodies.
///
/// ```swift
/// var connection = HTTP2ClientConnection()          // the preface and SETTINGS wait to be sent
/// let stream = try connection.openStream(method: get, scheme: https, authority: host, path: path, fields: fields, endStream: true)
/// loop: while true {
///     while connection.hasOutput { … }              // send `segment(at:)`s, then `didSend(_:)`
///     receive(into: &buffer)                        // the end of the stream before `.end` is a truncated response
///     while true {
///         var consumed = 0                          // (bytes that don't move have `next(in: &bytes)`, which keeps no count)
///         switch try connection.next(in: buffer.unread, consumed: &consumed) {
///         case .head(_, let status): …
///         case .field(_, let field): …
///         case .data(_, let bytes): …
///         case .end: break loop
///         case .reset(_, let reset): …
///         case .needsMore: buffer.consume(consumed); continue loop
///         …
///         }
///         buffer.consume(consumed)
///     }
/// }
/// ```
///
/// **Receiving.** ``next(in:)`` takes what it's done with from the unread bytes, however few they are; ``next(in:consumed:)`` says how many that is. A DATA
/// frame's payload is handed out as it arrives; other frames must arrive whole, so the buffer needs
/// ``minimumReceiveCapacity``. Header blocks are copied once and decoded from the copy, so nothing depends on the
/// caller's bytes staying where they were between calls. The events don't depend on how the bytes were cut, only `data`'s
/// slices do.
///
/// **Sending.** All there is to send, requests and replies alike, waits in one queue of ``segment(at:)``s, for one
/// `sendmsg`: bytes of the connection's own, and between them the caller's body bytes, never copied. Send it before
/// receiving again: a server may be waiting for a window update or an acknowledgment.
///
/// **Errors.** What's wrong with one stream resets it: a ``HTTP2ClientEvent/reset(_:_:)`` event, RST_STREAM queued, and the
/// connection goes on. What's wrong with the connection is thrown, once GOAWAY is queued: send that if it's easy, and
/// close. Then every call throws it again, and the open streams are lost.
///
/// **Memory** is allocated when the connection is made, and grows to the largest header block and the most streams it has
/// had: nothing per frame, nor per request after the first few. A field flagged ``HTTPFieldStore/neverIndexed`` (credentials) stays out of HPACK's
/// table, and what it was encoded to is cleared once it's sent.
public struct HTTP2ClientConnection: ~Copyable {
    /// (Kilobytes, asked at every step.)
    private let staysInPlace = StaysInPlace()

    /// An open or half-closed stream.
    ///
    /// (`package` only for its metadata's symbol, as HTTP3's.)
    package struct Stream {
        let id: UInt32
        /// What may still be sent: negative after the server lowered its initial window (RFC 9113 §6.9.2).
        var sendWindow: Int
        /// What the server may still send.
        var receiveWindow: Int
        /// What's left of the response's `content-length`, or -1 without one.
        var remainingContent = -1
        var interimCount = 0
        let isHead: Bool
        /// Whether another protocol has it: its window is ``HTTP2ClientOptions/tunnelWindowSize``. (Beside the others, where it takes no room: 64 bytes a stream, or finding one costs more.)
        let isTunnel: Bool
        /// Whether the request is a CONNECT; from the final head on, whether the server accepted it: nothing but DATA comes on it then (RFC 9113 §8.5).
        var isConnect: Bool
        var hasSentEnd: Bool
        var hasFinalHead = false
        var hasReceivedEnd = false
        /// What was consumed since the window was last opened, of a stream that holds it.
        var consumed = 0
        /// At this much of its window or less, DATA may have to open it; -1 where DATA never does.
        var lowWindow: Int

        /// Whether its window opens with what ``HTTP2ClientConnection/didConsume(_:on:now:)`` counts, not with what arrives.
        var holdsWindow: Bool { lowWindow < 0 }
    }

    /// A stream this end gave up: the server may not know yet, and what it sent meanwhile is ignored, up to the window it
    /// had (RFC 9113 §5.1).
    struct AbandonedStream {
        var id: UInt32 = 0
        var receiveWindow = 0
    }

    /// A DATA frame framed and not wholly sent: the connection's bytes before its payload, then the payload's.
    struct Splice {
        var ownByteCount = 0
        var bodyByteCount = 0
        var stream: UInt32 = 0
    }

    /// How far the measuring of a round trip is.
    enum Measuring {
        case off, queued, sent, answered
    }

    /// Where in the received bytes ``next(in:consumed:)`` is.
    enum Phase {
        /// Between frames, or in a field block whose CONTINUATION frames haven't all come.
        case frames
        /// Before a whole field block: its stream may be gone, or trailers begin.
        case block
        /// Decoding one, of a stream that's there.
        case fields
        /// In a DATA frame's payload.
        case data
        /// After a frame that ended `current`.
        case ending
        /// Of a connection that failed: no phase goes on from here.
        case failed
    }

    /// An event's parts, before they become views.
    enum Step {
        case proceed
        case needsMore
        case data(HTTP2StreamID, Range<Int>)
        case trailers(HTTP2StreamID)
        case end(HTTP2StreamID)
        case reset(HTTP2StreamID, HTTP2StreamReset)
        case goingAway(HTTP2StreamID, HTTP2ErrorCode, Range<Int>)
    }

    /// The most DATA frames that wait to be sent at once: 256 KiB of the usual size, about what a socket takes.
    static let maximumSplices = 16
    /// How many of them one stream may have while others are open: what's left is for those that have none.
    static let maximumSplicesPerStream = 12
    /// The largest DATA frame sent, whatever the server allows: replies wait behind a frame that's begun.
    static let maximumDataFrameSize = 256 << 10
    static let maximumWindow = 0x7FFF_FFFF

    public let options: HTTP2ClientOptions
    /// The settings the server has sent.
    public internal(set) var peerSettings = HTTP2Settings()
    /// Whether the server's first SETTINGS have arrived. Requests needn't wait for them.
    public internal(set) var hasPeerSettings = false
    /// Why the connection failed, if it did.
    public internal(set) var failure: HTTP2Error?

    var parser: HTTP2FrameParser
    var decoder: HPACKDecoder
    var encoder = HPACKEncoder()
    var streams = UniqueArray<Stream>()
    /// Where the last stream asked for was: usually the next one too.
    var lastSlot = 0
    var nextStreamID: UInt32 = 1

    var phase = Phase.frames
    /// The stream of the field block or the DATA frame at hand; 0 once what's left of either is only to be skipped.
    var current: UInt32 = 0
    /// Whether the frame at hand ends `current`.
    var endsCurrent = false
    var remainingData = 0
    var remainingPadding = 0
    var block: HTTP2FieldBlockBuffer
    /// The field block at hand: a head or trailers of `current`.
    var section = HTTPResponseSection(isTrailers: false)

    var connectionSendWindow = 65_535
    var connectionReceiveWindow: Int
    /// How much of the windows that open with what's consumed the server is told of.
    var receiveWindow = ReceiveWindow()
    /// The least round trip there was, in nanoseconds, 0 before the first; and when what measures the next one went out.
    private var leastRoundTrip: UInt64 = 0, measuringTime: UInt64 = 0
    /// The SETTINGS measure the first one, a PING each other. Only for windows that follow the path.
    var measuring = Measuring.off, isMeasuredBySettings = true
    /// The largest stream the server will process, from GOAWAY.
    var lastProcessedStream: UInt32?
    /// Whether streams past it are still to be reported.
    var hasRefusedStreams = false
    /// Whether this end sent GOAWAY.
    var isClosing = false
    /// The SETTINGS sent that the server hasn't acknowledged: one, and another when the first tunnel opens.
    var unacknowledgedSettings: UInt8 = 1
    /// The SETTINGS_INITIAL_WINDOW_SIZE the server goes by, or will once it reads what's queued.
    var initialWindowSize: Int
    var abandoned = InlineArray<16, AbandonedStream>(repeating: AbandonedStream())
    var abandonedCount = 0
    /// The largest identifier no longer remembered in `abandoned`: closed streams up to it get the benefit of the doubt.
    var forgottenStream: UInt32 = 0
    var idleFrames = IdleFrames()

    /// The connection's own bytes to send.
    var output: ByteBuffer
    var splices = InlineArray<16, Splice>(repeating: Splice())
    var firstSplice = 0
    var spliceCount = 0
    /// The bytes of `output` that belong to splices; those after them follow the last payload.
    var splicedOwnByteCount = 0
    /// How many of `output`'s bytes answer the server.
    var replyByteCount = 0
    /// Whether a request with credentials was written into `output` since it was last empty: it's cleared then.
    var hasSecretOutput = false

    /// A connection with its preface, SETTINGS, and window waiting to be sent (RFC 9113 §3.4): open a stream before
    /// sending, and the first request goes along with them.
    public init(options: HTTP2ClientOptions = HTTP2ClientOptions()) {
        precondition(options.streamWindowSize >= 0 && options.streamWindowSize <= Self.maximumWindow, "a window is 0 through 2³¹ − 1")
        precondition(options.opensWindowsOnArrival || options.streamWindowSize > 0, "a window that opens with what's consumed needs something to consume")
        precondition(!options.windowsFollowPath || !options.opensWindowsOnArrival, "windows that follow the path open with what's consumed")
        precondition(options.tunnelWindowSize > 0 && options.tunnelWindowSize <= Self.maximumWindow, "a tunnel's window is 1 through 2³¹ − 1")
        precondition(options.connectionWindowSize >= 65_535 && options.connectionWindowSize <= Self.maximumWindow,
                     "a connection's window is 65,535 through 2³¹ − 1: it starts there, and only grows")
        precondition(options.maximumFrameSize >= 16_384 && options.maximumFrameSize <= 0xFF_FFFF, "a maximum frame size is 2¹⁴ through 2²⁴ − 1")
        self.options = options
        initialWindowSize = options.streamWindowSize
        if options.windowsFollowPath { measuring = .queued }
        parser = HTTP2FrameParser(maximumFrameSize: options.maximumFrameSize)
        decoder = HPACKDecoder(maximumTableSize: options.headerTableSize, maximumHeaderListSize: options.maximumHeaderListSize)
        block = HTTP2FieldBlockBuffer(maximumByteCount: 2 * options.maximumHeaderListSize)
        connectionReceiveWindow = options.connectionWindowSize
        output = ByteBuffer(capacity: 4_096)
        streams.reserveCapacity(4)
        output.append(copying: HTTP2ConnectionPreface.bytes.bytes)
        appendSettings()
        if options.connectionWindowSize > 65_535 {
            appendWindowUpdate(options.connectionWindowSize &- 65_535, stream: 0)
        }
    }

    /// The room a receive buffer needs: a frame of ``HTTP2ClientOptions/maximumFrameSize`` and its header. (More makes for
    /// fewer calls.)
    public var minimumReceiveCapacity: Int { options.maximumFrameSize &+ 9 }

    /// The streams open or half closed: those with a response still to end, or a request still to send.
    public var streamCount: Int { streams.count }

    /// Whether ``openStream(method:scheme:authority:path:fields:endStream:)`` could open a stream now. Until the server's
    /// settings arrive, as many as asked for (it can refuse the ones past its limit: ``HTTP2StreamReset/isUnprocessed``).
    public var canOpenStream: Bool { openStreamError == nil }

    /// Whether the connection takes no more streams: GOAWAY came or went, it failed, or identifiers ran out.
    public var isClosingOrFailed: Bool {
        failure != nil || isClosing || lastProcessedStream != nil || nextStreamID > 0x7FFF_FFFF
    }

    private var openStreamError: HTTP2OpenStreamError? {
        if isClosingOrFailed { return .connectionClosing }
        if let limit = peerSettings.maxConcurrentStreams, streams.count >= Int(limit) { return .tooManyStreams }
        return nil
    }

    // MARK: - Requests

    /// Opens a stream with a request's head: validated, encoded, and queued to be sent.
    ///
    /// - Parameters:
    ///   - scheme: Empty for CONNECT, as is `path` (RFC 9113 §8.5).
    ///   - authority: The host, and the port unless it's the scheme's: no userinfo. Empty to leave it out.
    ///   - path: The path and query, starting with `/`; or `*`, for OPTIONS.
    ///   - fields: The other fields. HTTP/1's names are lowercased, and connection-specific fields left out
    ///     (``HPACKEncoder/encode(_:indexing:into:)``).
    ///   - endStream: Whether that's the whole request. If not, its body follows:
    ///     ``sendData(byteCount:endStream:on:)``.
    /// - Throws: ``HTTP2OpenStreamError``: nothing was sent, so the request can go elsewhere.
    public mutating func openStream(method: RawSpan, scheme: RawSpan, authority: RawSpan, path: RawSpan, fields: borrowing HTTPFieldStore,
                                    endStream: Bool) throws(HTTP2OpenStreamError) -> HTTP2StreamID {
        if let openStreamError { throw openStreamError }
        let isConnect = method.bytesEqual(("CONNECT" as StaticString).bytes)
        guard HTTPRequestRules.isValid(method: method, scheme: scheme, authority: authority, path: path, isConnect: isConnect) else {
            throw .invalidRequest
        }
        return try open(method: method, protocolName: RawSpan(), scheme: scheme, authority: authority, path: path, fields: fields, isConnect: isConnect,
                        endStream: endStream)
    }

    /// The same for strings: `openStream(method: "GET", scheme: "https", authority: "example.com", path: "/", fields: fields, endStream: true)`.
    public mutating func openStream(method: String, scheme: String, authority: String, path: String, fields: borrowing HTTPFieldStore,
                                    endStream: Bool) throws(HTTP2OpenStreamError) -> HTTP2StreamID {
        try openStream(method: method.utf8Span.span.bytes, scheme: scheme.utf8Span.span.bytes, authority: authority.utf8Span.span.bytes,
                       path: path.utf8Span.span.bytes, fields: fields, endStream: endStream)
    }

    /// Opens a stream for another protocol, with an extended CONNECT (RFC 8441): WebSocket's `websocket`, say. If the response is a 2xx, the stream's
    /// data both ways is the protocol's; any other is a response like any.
    ///
    /// The server's window for the stream, ``HTTP2ClientOptions/tunnelWindowSize``, opens again as ``didConsume(_:on:now:)`` says, not as data arrives: a
    /// protocol's messages can wait for whoever reads them, while the connection's other streams go on. (If it's smaller than an ordinary stream's, the first
    /// tunnel lowers SETTINGS_INITIAL_WINDOW_SIZE, and the ordinary streams' windows are made up for one by one.)
    ///
    /// - Parameters:
    ///   - name: The protocol, for `:protocol`.
    ///   - scheme: `https` or `http`, whatever scheme the protocol has of its own (`wss`, `ws`).
    ///   - authority: As ``openStream(method:scheme:authority:path:fields:endStream:)``'s; needed.
    /// - Throws: ``HTTP2OpenStreamError/extendedConnectUnsupported`` unless the server's settings have come and allow it; otherwise as `openStream`.
    public mutating func openTunnel(protocol name: RawSpan, scheme: RawSpan, authority: RawSpan, path: RawSpan,
                                    fields: borrowing HTTPFieldStore) throws(HTTP2OpenStreamError) -> HTTP2StreamID {
        if let openStreamError { throw openStreamError }
        guard peerSettings.enableConnectProtocol else { throw .extendedConnectUnsupported }
        guard HTTPRequestRules.isValid(protocolName: name, scheme: scheme, authority: authority, path: path) else { throw .invalidRequest }
        return try open(method: ("CONNECT" as StaticString).bytes, protocolName: name, scheme: scheme, authority: authority, path: path, fields: fields,
                        isConnect: true, endStream: false)
    }

    /// Before a tunnel: has the server start streams with its window, if that's the smaller one. Those open keep theirs: the server takes the difference off each
    /// (RFC 9113 §6.9.2), and is given it back.
    private mutating func lowerInitialWindow() {
        let window = options.tunnelWindowSize, difference = initialWindowSize &- window
        guard difference > 0 else { return }
        append(15) { writer throws(BytesError) in
            try HTTP2FrameWriter.writeHeader(length: 6, type: .settings, flags: [], stream: .connection, to: &writer)
            try HTTP2FrameWriter.writeSetting(.initialWindowSize, UInt32(window), to: &writer)
        }
        for slot in streams.indices where !streams[slot].hasReceivedEnd { appendWindowUpdate(difference, stream: streams[slot].id) }
        initialWindowSize = window
        unacknowledgedSettings &+= 1
    }

    /// Queues a request's head, judged but for its fields.
    @inline(__always)
    private mutating func open(method: RawSpan, protocolName: RawSpan, scheme: RawSpan, authority: RawSpan, path: RawSpan, fields: borrowing HTTPFieldStore,
                               isConnect: Bool, endStream: Bool) throws(HTTP2OpenStreamError) -> HTTP2StreamID {
        if let index = HTTPRequestRules.firstInvalidField(in: fields) { throw .invalidField(at: index) }

        let byteCount = method.byteCount + protocolName.byteCount + scheme.byteCount + authority.byteCount + path.byteCount + fields.byteCount
        if options.checksServerHeaderListSize, let limit = peerSettings.maxHeaderListSize {
            // `:method`; `:authority`; `:scheme` and `:path`; `:protocol`.
            let hasAuthority = authority.byteCount > 0, hasPath = path.byteCount > 0, hasProtocol = protocolName.byteCount > 0
            let pseudoCount = 1 + (hasAuthority ? 1 : 0) + (hasPath ? 2 : 0) + (hasProtocol ? 1 : 0)
            let nameByteCount = 7 + (hasAuthority ? 10 : 0) + (hasPath ? 12 : 0) + (hasProtocol ? 9 : 0)
            guard byteCount + nameByteCount + 32 * (fields.count + pseudoCount) <= Int(limit) else { throw .headerListTooLarge }
        }

        if protocolName.byteCount > 0 { lowerInitialWindow() }
        let id = nextStreamID
        // No string is written longer than it is, and no integer in more than six bytes, three to a field.
        let bound = byteCount + 18 * (fields.count + 6)
        let limit = Int(peerSettings.maxFrameSize)
        if fields.hasNeverIndexed { hasSecretOutput = true }
        makeRoom(for: 9 + bound + 9 * (bound / limit))
        if protocolName.byteCount == 0 {
            Self.appendHeaders(to: &output, encoder: &encoder, bound: bound, limit: limit, stream: id, endStream: endStream) { encoder, output throws(HPACKError) in
                // (CONNECT has no scheme or path: `isValid` said so.)
                try encoder.encodeRequest(method: method, scheme: scheme, authority: authority, path: path, fields: fields, into: &output)
            }
        } else {
            Self.appendHeaders(to: &output, encoder: &encoder, bound: bound, limit: limit, stream: id, endStream: endStream) { encoder, output throws(HPACKError) in
                try encoder.encodeTunnel(protocolName: protocolName, scheme: scheme, authority: authority, path: path, fields: fields, into: &output)
            }
        }
        let isTunnel = protocolName.byteCount > 0, window = isTunnel ? options.tunnelWindowSize : options.streamWindowSize
        streams.append(Stream(id: id, sendWindow: Int(peerSettings.initialWindowSize), receiveWindow: window,
                              isHead: method.bytesEqual(("HEAD" as StaticString).bytes), isTunnel: isTunnel, isConnect: isConnect, hasSentEnd: endStream,
                              lowWindow: isTunnel || !options.opensWindowsOnArrival ? -1 : window &>> 1))
        lastSlot = streams.count &- 1
        nextStreamID &+= 2
        if window > initialWindowSize { appendWindowUpdate(window &- initialWindowSize, stream: id) }
        return HTTP2StreamID(uncheckedRawValue: id)
    }

    /// Frames a request's next body bytes, as many as fit both windows and the queue, without taking them: they're sent
    /// from the caller's memory, where the queue's ``segment(at:)``s have room for them, and must stay there until
    /// ``didSend(_:)`` has counted them.
    ///
    /// When the stream is cancelled or reset, whoever did it, its frames that no byte was sent of are taken back: ``didSend(_:)`` never counts them. One that's
    /// begun must be finished, whatever became of the stream. So after a ``cancel(_:_:)`` and a ``HTTP2ClientEvent/reset(_:_:)``, a caller that counts what it
    /// has framed sets the count to ``framedByteCount(on:)``, and keeps those bytes, the first of its queue.
    ///
    /// - Parameters:
    ///   - byteCount: How many bytes there are to send, past those framed already.
    ///   - endStream: Whether they're the last. With no bytes, ends the request with an empty frame.
    /// - Returns: How many were framed. All of them: the end, if asked for, too. Fewer: go on when what's queued has been
    ///   sent, or, with nothing queued, when more has been received (the server's window is full). `nil`: the stream takes no
    ///   more (it was reset, cancelled, or ended).
    ///
    /// Several streams' can wait at once: each segment says whose bytes it takes (``HTTP2OutputSegment/stream``). One stream doesn't get all the queue while others
    /// are open.
    public mutating func sendData(byteCount: Int, endStream: Bool, on stream: HTTP2StreamID) -> Int? {
        precondition(byteCount >= 0, "sending a negative number of bytes")
        guard failure == nil, let slot = slot(of: stream.rawValue), !streams[slot].hasSentEnd else { return nil }
        if byteCount == 0 {
            if endStream {
                append(9) { writer throws(BytesError) in
                    try HTTP2FrameWriter.writeHeader(length: 0, type: .data, flags: .endStream, stream: stream, to: &writer)
                }
                sentEnd(at: slot)
            }
            return 0
        }
        let limit = Swift.min(Int(peerSettings.maxFrameSize), Self.maximumDataFrameSize)
        var framed = 0
        var window = Swift.min(streams[slot].sendWindow, connectionSendWindow)
        let places = streams.count == 1 ? Self.maximumSplices : places(for: stream.rawValue)
        while framed < byteCount, window > 0, spliceCount < places {
            let count = Swift.min(byteCount &- framed, limit, window)
            framed &+= count
            window &-= count
            let isLast = endStream && framed == byteCount
            append(9) { writer throws(BytesError) in
                try HTTP2FrameWriter.writeHeader(length: count, type: .data, flags: isLast ? .endStream : [], stream: stream, to: &writer)
            }
            let own = output.unreadByteCount &- splicedOwnByteCount
            splices[(firstSplice &+ spliceCount) & 15] = Splice(ownByteCount: own, bodyByteCount: count, stream: stream.rawValue)
            spliceCount &+= 1
            splicedOwnByteCount &+= own
        }
        guard framed > 0 else { return 0 }
        streams[slot].sendWindow &-= framed
        connectionSendWindow &-= framed
        // Four for all there was to send, a small message often: the window updates it brings, the stream's and the connection's, and a ping to measure the
        // way (as gRPC's servers do) add up to less. None for a part: a server that opens its window a byte at a time makes work, not progress.
        idleFrames.count = Swift.max(0, idleFrames.count &- framed &>> 6 &- (framed == byteCount ? 4 : 0))
        if endStream, framed == byteCount { sentEnd(at: slot) }
        return framed
    }

    /// How many splices there may be, once `stream` has added its next: all but the last places for one that has some, and each of those for one that has none.
    @inline(never)
    private func places(for stream: UInt32) -> Int {
        guard spliceCount >= Self.maximumSplicesPerStream else { return Self.maximumSplicesPerStream }
        for index in 0..<spliceCount where splices[(firstSplice &+ index) & 15].stream == stream { return 0 }
        return Swift.min(spliceCount &+ 1, Self.maximumSplices)
    }

    /// How many of the caller's bytes framed for a stream (``sendData(byteCount:endStream:on:)``) are still to be sent, whether the stream is open or over.
    public func framedByteCount(on stream: HTTP2StreamID) -> Int {
        var count = 0
        for index in 0..<spliceCount where splices[(firstSplice &+ index) & 15].stream == stream.rawValue {
            count &+= splices[(firstSplice &+ index) & 15].bodyByteCount
        }
        return count
    }

    /// Takes back the DATA frames of a stream that's over, all but one that's begun: nothing is sent after a reset (RFC 9113 §6.4). What the connection's window
    /// had for them is there again.
    @inline(never)
    mutating func dropFrames(of id: UInt32) {
        // `start`: where in `output` a splice's bytes begin. `orphaned`: those before a frame that's gone, which belong to the next.
        var kept = 0, start = 0, orphaned = 0
        for index in 0..<spliceCount {
            var splice = splices[(firstSplice &+ index) & 15]
            // A frame's header is the last of them.
            let isBegun = splice.ownByteCount < 9
            splice.ownByteCount &+= orphaned
            let end = start &+ splice.ownByteCount
            orphaned = 0
            if splice.stream == id, !isBegun {
                output.withMutableUnread { $0.copyBytes(within: 0..<end &- 9, toByteOffset: 9) }
                output.consume(9)
                orphaned = splice.ownByteCount &- 9
                connectionSendWindow &+= splice.bodyByteCount
            } else {
                splices[(firstSplice &+ kept) & 15] = splice
                kept &+= 1
                start = end
            }
        }
        spliceCount = kept
        splicedOwnByteCount = start
        replyByteCount = Swift.min(replyByteCount, output.unreadByteCount)
    }

    /// Says that `byteCount` more bytes of a stream's data are done with: a tunnel's (``openTunnel(protocol:scheme:authority:path:fields:)``), or, without
    /// ``HTTP2ClientOptions/opensWindowsOnArrival``, any one's. Once that's half a window, the server gets room for as many again, unless what it has left covers
    /// the rest of the response. For any other stream, and one that's over, nothing.
    ///
    /// With ``HTTP2ClientOptions/windowsFollowPath`` a long response's server gets less, by the time and the round trip (``wantsTime``).
    ///
    /// - Parameter now: The time in nanoseconds, by any clock that only goes on; 0 for unknown: then nothing is measured.
    public mutating func didConsume(_ byteCount: Int, on stream: HTTP2StreamID, now: UInt64 = 0) {
        precondition(byteCount >= 0, "consumed a negative number of bytes")
        guard failure == nil, let slot = slot(of: stream.rawValue), streams[slot].holdsWindow, !streams[slot].hasReceivedEnd else { return }
        let isTunnel = streams[slot].isTunnel, window = isTunnel ? options.tunnelWindowSize : options.streamWindowSize, remaining = streams[slot].remainingContent
        let consumed = streams[slot].consumed &+ byteCount
        precondition(consumed <= window &- streams[slot].receiveWindow, "consumed more than arrived")
        let credit = options.windowsFollowPath && !isTunnel ? followingCredit(byteCount, consumed, on: stream, now) : consumed >= window &- window &>> 1 ? consumed : 0
        // (With room for a frame of padding, as where data opens it.)
        guard credit > 0, remaining < 0 || streams[slot].receiveWindow &- 256 < remaining else {
            streams[slot].consumed = consumed
            return
        }
        streams[slot].consumed = consumed &- credit
        streams[slot].receiveWindow &+= credit
        // (Not a reply: only what this end reads brings another.)
        appendWindowUpdate(credit, stream: stream.rawValue)
    }

    /// What a response's server is told of where windows follow the path.
    private mutating func followingCredit(_ byteCount: Int, _ consumed: Int, on stream: HTTP2StreamID, _ now: UInt64) -> Int {
        let window = options.streamWindowSize
        let begins = now > 0 && receiveWindow.didConsume(byteCount, withheld: consumed, of: window, on: UInt64(stream.rawValue), now: now, roundTrip: leastRoundTrip)
        // (With much on its way it takes longer than the way does: that's why the SETTINGS came first. But they may have been unlucky.)
        if begins, measuring == .off {
            (measuring, isMeasuredBySettings) = (.queued, false)
            append(17) { writer throws(BytesError) in try HTTP2FrameWriter.writePing(Self.measuringPing, ack: false, to: &writer) }
        }
        return receiveWindow.credit(withheld: consumed, of: window)
    }

    /// Whether ``measureRoundTrip(now:)`` has something to do. Never without ``HTTP2ClientOptions/windowsFollowPath``.
    ///
    /// Round trips are measured to the server itself, whatever proxies are on the way: from this end's SETTINGS, which go out before anything can wait on the path, to their
    /// acknowledgement; and with a PING when a response turns out to be long. The least of them counts.
    public var wantsTime: Bool { @inline(__always) get { measuring == .queued || measuring == .answered } }

    /// Says what time it is, in the nanoseconds of ``didConsume(_:on:now:)``: when ``wantsTime`` is set, each time before what's queued is sent, and once what was received is read.
    public mutating func measureRoundTrip(now: UInt64) {
        switch measuring {
        case .queued: (measuring, measuringTime) = (.sent, now)
        case .answered:
            let roundTrip = now > measuringTime ? now &- measuringTime : 1
            leastRoundTrip = leastRoundTrip == 0 ? roundTrip : Swift.min(leastRoundTrip, roundTrip)
            measuring = .off
        case .off, .sent: break
        }
    }

    /// The answer is here. (Of what went out without anybody saying when, it says nothing.)
    mutating func didAnswer(bySettings: Bool) {
        guard measuring != .off, isMeasuredBySettings == bySettings else { return }
        measuring = measuring == .queued ? .off : .answered
    }

    /// What a PING has that measures a round trip. (``ping()``'s has 0.)
    static var measuringPing: UInt64 { 1 }

    /// Tells the connection what time it is, which it can't see itself: each tenth of a second since the last call forgives the server a frame that carries
    /// nothing (``HTTP2ClientOptions/maximumIdleFrameCount``). Without it, a connection on which nothing but pings comes would be closed in the end. As often as
    /// it's convenient, once in some minutes at least: how often makes no difference to what's forgiven. The first call only sets the clock; a time before the
    /// last one's changes nothing.
    public mutating func passTime(to now: ContinuousClock.Instant) { idleFrames.passTime(to: now) }

    /// Gives a stream up with RST_STREAM: nothing more comes for it. (Nothing to do for one that's over.) Of the body bytes framed
    /// already, those of a frame that's begun are still to be sent: ``framedByteCount(on:)``.
    public mutating func cancel(_ stream: HTTP2StreamID, _ code: HTTP2ErrorCode = .cancel) {
        guard failure == nil, let slot = slot(of: stream.rawValue) else { return }
        abandon(at: slot)
        appendResetStream(stream, code)
    }

    /// Queues a PING, which a server answers at once whatever it's busy with: for whoever wonders whether it's still there. (Any byte from it says so: the answer isn't an
    /// event. How often one may be sent is the server's to say, and it needn't: some close the connection after a few with nothing in between.)
    public mutating func ping() {
        guard failure == nil else { return }
        idleFrames.count = Swift.max(0, idleFrames.count &- 1)
        append(17) { writer throws(BytesError) in try HTTP2FrameWriter.writePing(0, ack: false, to: &writer) }
    }

    /// Queues GOAWAY, before closing: no new streams (those open go on, if the connection stays).
    public mutating func close() {
        guard failure == nil, !isClosing else { return }
        isClosing = true
        appendGoaway(.noError)
    }

    // MARK: - Memory

    /// Gives back what a connection doesn't need while it's idle: what long heads and many requests at once took, and the buffer for compressed strings. For when it's
    /// kept with no stream open; it may be called at any time between two events, and then keeps what's in use. HPACK's tables stay, and what's needed is made again.
    public mutating func releaseMemory() {
        streams.releaseCapacity()
        if spliceCount == 0 { output.releaseIfEmpty() }
        // (A block whose CONTINUATION frames haven't all come, or that's being decoded, is in there.)
        guard block.isEmpty else { return }
        block.bytes.releaseIfEmpty()
        decoder.releaseScratch()
    }

    // MARK: - Output

    /// Makes room for `byteCount` more bytes in ``output``.
    mutating func makeRoom(for byteCount: Int) {
        if hasSecretOutput { output.makeRoomClearing(for: byteCount) } else { output.makeRoom(for: byteCount) }
    }

    /// Whether anything waits to be sent.
    public var hasOutput: Bool { !output.isEmpty || spliceCount > 0 }

    /// How many segments wait to be sent.
    public var segmentCount: Int { spliceCount &+ (output.unreadByteCount > splicedOwnByteCount ? 1 : 0) }

    /// Segment `index` of those to send, in order: its bytes, then as many of the caller's.
    @_lifetime(borrow self)
    public func segment(at index: Int) -> HTTP2OutputSegment {
        precondition(index >= 0 && index < segmentCount, "a segment that isn't there")
        var start = 0
        for earlier in 0..<Swift.min(index, spliceCount) { start &+= splices[(firstSplice &+ earlier) & 15].ownByteCount }
        guard index < spliceCount else {
            return HTTP2OutputSegment(bytes: output.unread.extracting(start...), bodyByteCount: 0, stream: .connection)
        }
        let splice = splices[(firstSplice &+ index) & 15]
        return HTTP2OutputSegment(bytes: output.unread.extracting(start..<start &+ splice.ownByteCount), bodyByteCount: splice.bodyByteCount,
                                  stream: HTTP2StreamID(uncheckedRawValue: splice.stream))
    }

    /// Counts `byteCount` bytes, from the first segment on, as sent.
    ///
    /// - Returns: How many of them were the caller's.
    @discardableResult
    public mutating func didSend(_ byteCount: Int) -> Int { didSend(byteCount) { _, _ in } }

    /// Counts `byteCount` bytes, from the first segment on, as sent.
    ///
    /// - Parameter body: Given each stream whose bytes were among them, and how many: once for each frame, in order.
    /// - Returns: How many of them were the caller's.
    @discardableResult
    @inline(__always)
    public mutating func didSend(_ byteCount: Int, body report: (HTTP2StreamID, Int) -> Void) -> Int {
        precondition(byteCount >= 0, "sent a negative number of bytes")
        var left = byteCount, body = 0
        while spliceCount > 0, left > 0 {
            var splice = splices[firstSplice]
            let own = Swift.min(left, splice.ownByteCount)
            output.consume(own)
            splicedOwnByteCount &-= own
            splice.ownByteCount &-= own
            left &-= own
            let payload = splice.ownByteCount == 0 ? Swift.min(left, splice.bodyByteCount) : 0
            splice.bodyByteCount &-= payload
            body &+= payload
            if payload > 0 { report(HTTP2StreamID(uncheckedRawValue: splice.stream), payload) }
            left &-= payload
            guard splice.ownByteCount == 0, splice.bodyByteCount == 0 else {
                splices[firstSplice] = splice
                break
            }
            firstSplice = (firstSplice &+ 1) & 15
            spliceCount &-= 1
        }
        precondition(left == 0 || spliceCount == 0, "sent more than there was")
        if left > 0 { output.consume(left) }
        replyByteCount = Swift.min(replyByteCount, output.unreadByteCount)
        if hasSecretOutput, output.isEmpty {
            output.clear()
            hasSecretOutput = false
        }
        return body
    }

    // MARK: - Input

    /// The next event in `bytes`, the unread bytes received. What's done with is taken from them, also for ``HTTP2ClientEvent/needsMore``: call it until it gives that, and with what's
    /// left and more after it then.
    ///
    /// - Throws: A connection error (``HTTP2Error/connection(_:)``, never a stream's), again at every later call. GOAWAY waits
    ///   to be sent.
    @_lifetime(copy bytes, &self)
    @inlinable
    public mutating func next(in bytes: inout RawSpan) throws(HTTP2Error) -> HTTP2ClientEvent {
        let given = bytes
        var consumed = 0
        let event = try next(in: given, consumed: &consumed)
        bytes = given.extracting(droppingFirst: consumed)
        return event
    }

    /// The next event in `bytes`, the unread bytes received, for whoever has to let go of them by their number. Call it until it gives ``HTTP2ClientEvent/needsMore``, each time
    /// with the bytes past those consumed.
    ///
    /// - Parameter consumed: Set to how many bytes are done with, once the event has been used (its views may be of them).
    ///   Also for ``HTTP2ClientEvent/needsMore``.
    /// - Throws: A connection error (``HTTP2Error/connection(_:)``, never a stream's), again at every later call. GOAWAY waits
    ///   to be sent.
    @_lifetime(copy bytes, &self)
    public mutating func next(in bytes: RawSpan, consumed: inout Int) throws(HTTP2Error) -> HTTP2ClientEvent {
        consumed = 0
        // (Not of a connection that failed: its phase is none of those that have data.)
        if let range = takeData(bytes, &consumed) { return .data(HTTP2StreamID(uncheckedRawValue: current), bytes.extracting(range)) }
        while true {
            if phase == .fields {
                let stream = HTTP2StreamID(uncheckedRawValue: current)
                let raw = decoder.step(in: block.block)
                if raw.isValidField, section.takesPlainly(raw.knownName) {
                    return .field(stream, HTTPDecodedField(raw, block: block.block, decoder: &decoder).view)
                }
                switch try fieldStep(raw) {
                case let .field(field): return .field(stream, field)
                case let .head(status): return .head(stream, status)
                case let .headEnd(head): return .headEnd(stream, head)
                case let .reset(reset): return .reset(stream, reset)
                case .proceed: continue
                }
            }
            if let failure { throw failure }
            let step: Step
            do throws(HTTP2Error) { step = try advance(bytes, &consumed) } catch { throw fail(error.code) }
            switch step {
            case .proceed: continue
            case .needsMore: return .needsMore
            case let .trailers(stream): return .trailers(stream)
            case let .data(stream, range): return .data(stream, bytes.extracting(range))
            case let .end(stream): return .end(stream)
            case let .reset(stream, reset): return .reset(stream, reset)
            case let .goingAway(last, code, debug): return .goingAway(lastStream: last, code, debugData: bytes.extracting(debug))
            }
        }
    }
}
