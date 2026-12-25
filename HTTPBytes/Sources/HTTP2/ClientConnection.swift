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
///         var consumed = 0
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
/// **Receiving.** ``next(in:consumed:)`` takes the unread bytes, however few, and says how many it's done with. A DATA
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
    struct Stream {
        let id: UInt32
        /// What may still be sent: negative after the server lowered its initial window (RFC 9113 §6.9.2).
        var sendWindow: Int
        /// What the server may still send.
        var receiveWindow: Int
        /// What's left of the response's `content-length`, or -1 without one.
        var remainingContent = -1
        var interimCount = 0
        let isHead: Bool
        let isConnect: Bool
        var hasSentEnd: Bool
        var hasFinalHead = false
        var hasReceivedEnd = false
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
    }

    /// Where in the received bytes ``next(in:consumed:)`` is.
    enum Phase {
        /// Between frames, or in a field block whose CONTINUATION frames haven't all come.
        case frames
        /// Decoding a whole field block.
        case fields
        /// In a DATA frame's payload.
        case data
        /// After a frame that ended `current`.
        case ending
    }

    /// An event's parts, before they become views.
    enum Step {
        case proceed
        case needsMore
        case data(HTTP2StreamID, Range<Int>)
        case end(HTTP2StreamID)
        case reset(HTTP2StreamID, HTTP2StreamReset)
        case goingAway(HTTP2StreamID, HTTP2ErrorCode, Range<Int>)
    }

    /// The most DATA frames that wait to be sent at once: 256 KiB of the usual size, about what a socket takes.
    static let maximumSplices = 16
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
    var streams: [Stream] = []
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
    /// The largest stream the server will process, from GOAWAY.
    var lastProcessedStream: UInt32?
    /// Whether streams past it are still to be reported.
    var hasRefusedStreams = false
    /// Whether this end sent GOAWAY.
    var isClosing = false
    var awaitsAcknowledgment = true
    var abandoned = InlineArray<16, AbandonedStream>(repeating: AbandonedStream())
    var abandonedCount = 0
    /// The largest identifier no longer remembered in `abandoned`: closed streams up to it get the benefit of the doubt.
    var forgottenStream: UInt32 = 0
    var idleFrameCount = 0

    /// The connection's own bytes to send.
    var output: ByteBuffer
    var splices = InlineArray<16, Splice>(repeating: Splice())
    var firstSplice = 0
    var spliceCount = 0
    /// The bytes of `output` that belong to splices; those after them follow the last payload.
    var splicedOwnByteCount = 0
    var splicedStream: UInt32 = 0
    /// How many of `output`'s bytes answer the server.
    var replyByteCount = 0
    /// Whether a request with credentials was written into `output` since it was last empty: it's cleared then.
    var hasSecretOutput = false

    /// A connection with its preface, SETTINGS, and window waiting to be sent (RFC 9113 §3.4): open a stream before
    /// sending, and the first request goes along with them.
    public init(options: HTTP2ClientOptions = HTTP2ClientOptions()) {
        precondition(options.streamWindowSize >= 0 && options.streamWindowSize <= Self.maximumWindow, "a window is 0 through 2³¹ − 1")
        precondition(options.connectionWindowSize >= 65_535 && options.connectionWindowSize <= Self.maximumWindow,
                     "a connection's window is 65,535 through 2³¹ − 1: it starts there, and only grows")
        precondition(options.maximumFrameSize >= 16_384 && options.maximumFrameSize <= 0xFF_FFFF, "a maximum frame size is 2¹⁴ through 2²⁴ − 1")
        self.options = options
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
        if let index = HTTPRequestRules.firstInvalidField(in: fields) { throw .invalidField(at: index) }

        let byteCount = method.byteCount + scheme.byteCount + authority.byteCount + path.byteCount + fields.byteCount
        if options.checksServerHeaderListSize, let limit = peerSettings.maxHeaderListSize {
            // `:method`; `:authority`; `:scheme` and `:path`.
            let hasAuthority = authority.byteCount > 0
            let pseudoCount = 1 + (hasAuthority ? 1 : 0) + (isConnect ? 0 : 2)
            let nameByteCount = 7 + (hasAuthority ? 10 : 0) + (isConnect ? 0 : 12)
            guard byteCount + nameByteCount + 32 * (fields.count + pseudoCount) <= Int(limit) else { throw .headerListTooLarge }
        }

        let id = nextStreamID
        // No string is written longer than it is, and no integer in more than six bytes, three to a field.
        let bound = byteCount + 18 * (fields.count + 5)
        let limit = Int(peerSettings.maxFrameSize)
        if fields.hasNeverIndexed { hasSecretOutput = true }
        makeRoom(for: 9 + bound + 9 * (bound / limit))
        Self.appendHeaders(to: &output, encoder: &encoder, bound: bound, limit: limit, stream: id, endStream: endStream) { encoder, output throws(HPACKError) in
            try encoder.encode(.pseudoMethod, value: method, into: &output)
            if !isConnect { try encoder.encode(.pseudoScheme, value: scheme, into: &output) }
            if authority.byteCount > 0 { try encoder.encode(.pseudoAuthority, value: authority, into: &output) }
            if !isConnect { try encoder.encode(.pseudoPath, value: path, into: &output) }
            try encoder.encode(fields, into: &output)
        }
        streams.append(Stream(id: id, sendWindow: Int(peerSettings.initialWindowSize), receiveWindow: options.streamWindowSize,
                              isHead: method.bytesEqual(("HEAD" as StaticString).bytes), isConnect: isConnect, hasSentEnd: endStream))
        lastSlot = streams.count &- 1
        nextStreamID &+= 2
        return HTTP2StreamID(uncheckedRawValue: id)
    }

    /// Frames a request's next body bytes, as many as fit both windows and the queue, without taking them: they're sent
    /// from the caller's memory, where the queue's ``segment(at:)``s have room for them, and must stay there until
    /// ``didSend(_:)`` has counted them, whatever becomes of the stream (a frame begun must be finished).
    ///
    /// - Parameters:
    ///   - byteCount: How many bytes there are to send, past those framed already.
    ///   - endStream: Whether they're the last. With no bytes, ends the request with an empty frame.
    /// - Returns: How many were framed. All of them: the end, if asked for, too. Fewer: go on when what's queued has been
    ///   sent, or, with nothing queued, when more has been received (the server's window is full). `nil`: the stream takes no
    ///   more (it was reset, cancelled, or ended).
    ///
    /// One stream's body can wait at a time: 0 for another's until it's sent.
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
        guard spliceCount == 0 || splicedStream == stream.rawValue else { return 0 }
        let limit = Swift.min(Int(peerSettings.maxFrameSize), Self.maximumDataFrameSize)
        var framed = 0
        var window = Swift.min(streams[slot].sendWindow, connectionSendWindow)
        while framed < byteCount, window > 0, spliceCount < Self.maximumSplices {
            let count = Swift.min(byteCount &- framed, limit, window)
            framed &+= count
            window &-= count
            let isLast = endStream && framed == byteCount
            append(9) { writer throws(BytesError) in
                try HTTP2FrameWriter.writeHeader(length: count, type: .data, flags: isLast ? .endStream : [], stream: stream, to: &writer)
            }
            let own = output.unreadByteCount &- splicedOwnByteCount
            splices[(firstSplice &+ spliceCount) & 15] = Splice(ownByteCount: own, bodyByteCount: count)
            spliceCount &+= 1
            splicedOwnByteCount &+= own
        }
        guard framed > 0 else { return 0 }
        splicedStream = stream.rawValue
        streams[slot].sendWindow &-= framed
        connectionSendWindow &-= framed
        // No credit of 16 here: a server that opens its window a byte at a time makes work, not progress.
        idleFrameCount = Swift.max(0, idleFrameCount &- framed &>> 6)
        if endStream, framed == byteCount { sentEnd(at: slot) }
        return framed
    }

    /// Gives a stream up with RST_STREAM: nothing more comes for it. (Nothing to do for one that's over.) Body bytes framed
    /// already are still to be sent.
    public mutating func cancel(_ stream: HTTP2StreamID, _ code: HTTP2ErrorCode = .cancel) {
        guard failure == nil, let slot = slot(of: stream.rawValue) else { return }
        abandon(at: slot)
        appendResetStream(stream, code)
    }

    /// Queues GOAWAY, before closing: no new streams (those open go on, if the connection stays).
    public mutating func close() {
        guard failure == nil, !isClosing else { return }
        isClosing = true
        appendGoaway(.noError)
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
                                  stream: HTTP2StreamID(uncheckedRawValue: splicedStream))
    }

    /// Counts `byteCount` bytes, from the first segment on, as sent.
    ///
    /// - Returns: How many of them were the caller's.
    @discardableResult
    public mutating func didSend(_ byteCount: Int) -> Int {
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
            left &-= payload
            splices[firstSplice] = splice
            guard splice.ownByteCount == 0, splice.bodyByteCount == 0 else { break }
            firstSplice = (firstSplice &+ 1) & 15
            spliceCount &-= 1
        }
        precondition(left == 0 || spliceCount == 0, "sent more than there was")
        output.consume(left)
        replyByteCount = Swift.min(replyByteCount, output.unreadByteCount)
        if hasSecretOutput, output.isEmpty {
            output.clear()
            hasSecretOutput = false
        }
        return body
    }

    // MARK: - Input

    /// The next event in `bytes`, the unread bytes received. Call it until it gives ``HTTP2ClientEvent/needsMore``, each time
    /// with the bytes past those consumed.
    ///
    /// - Parameter consumed: Set to how many bytes are done with, once the event has been used (its views may be of them).
    ///   Also for ``HTTP2ClientEvent/needsMore``.
    /// - Throws: A connection error (``HTTP2Error/connection(_:)``, never a stream's), again at every later call. GOAWAY waits
    ///   to be sent.
    @_lifetime(copy bytes, &self)
    public mutating func next(in bytes: RawSpan, consumed: inout Int) throws(HTTP2Error) -> HTTP2ClientEvent {
        consumed = 0
        if let failure { throw failure }
        while true {
            if phase == .fields {
                let stream = HTTP2StreamID(uncheckedRawValue: current)
                switch try fieldStep() {
                case let .field(field): return .field(stream, field)
                case let .head(status): return .head(stream, status)
                case let .headEnd(head): return .headEnd(stream, head)
                case .trailers: return .trailers(stream)
                case let .reset(reset): return .reset(stream, reset)
                case .proceed: continue
                }
            }
            let step: Step
            do throws(HTTP2Error) { step = try advance(bytes, &consumed) } catch { throw fail(error.code) }
            switch step {
            case .proceed: continue
            case .needsMore: return .needsMore
            case let .data(stream, range): return .data(stream, bytes.extracting(range))
            case let .end(stream): return .end(stream)
            case let .reset(stream, reset): return .reset(stream, reset)
            case let .goingAway(last, code, debug): return .goingAway(lastStream: last, code, debugData: bytes.extracting(debug))
            }
        }
    }
}
