import Bytes
public import HTTPBytes

/// A client's side of an HTTP/3 connection (RFC 9114), without I/O or QUIC: bytes received on streams go in and events come
/// out, requests go in and bytes to write on streams come out. It keeps the requests' states, QPACK's tables, and the
/// protocol's rules; whoever drives it has the transport, the clock, and the bodies.
///
/// ```swift
/// // The handshake is complete: three streams of the connection's own, whose first bytes wait to be written.
/// var connection = HTTP3ClientConnection(control: quic.open(.sending), encoder: quic.open(.sending), decoder: quic.open(.sending))
/// let request = quic.open(.bothWays)
/// try connection.openStream(request, method: get, scheme: https, authority: host, path: path, fields: fields, endStream: true)
///
/// while let segment = connection.nextSegment {           // whenever anything was queued
///     let count = quic.write(segment.bytes, then: body.first(segment.bodyByteCount), to: segment.stream)
///     if count == segment.byteCount, segment.endsStream { quic.finish(segment.stream) }
///     connection.didSend(count, on: segment.stream)
/// }
///
/// loop: while true {                                      // for each stream with something new, or unblocked
///     var consumed = 0
///     let bytes = quic.unread(stream)
///     switch try connection.next(in: bytes, isFinished: quic.hasEnd(stream, after: bytes), on: stream, consumed: &consumed) {
///     case .head(_, let status): …
///     case .field(_, let field): …
///     case .data(_, let bytes): …
///     case .end: …
///     case .reset(let stream, let reset): quic.cancel(stream, reset.code)
///     case .needsMore: quic.consume(consumed, stream); break loop
///     …
///     }
///     quic.consume(consumed, stream)
/// }
/// ```
///
/// **Receiving.** ``next(in:isFinished:on:consumed:)`` takes one stream's unread bytes, however few and wherever they're cut, and
/// says how many it's done with (``next(in:isFinished:on:)`` takes those from a span instead): all of them, once it gives ``HTTP3ClientEvent/needsMore``, unless the stream waits for QPACK's
/// table. A DATA frame's payload is handed out as it arrives; field sections are copied once and decoded from the copy. The
/// events don't depend on how the bytes were cut, only `data`'s slices do. A stream that's **blocked** (its fields refer to
/// entries the server's encoder stream hasn't brought yet) leaves its bytes where they are, so the transport's flow control
/// holds the server back, until ``HTTP3ClientEvent/unblocked(_:)`` names it.
///
/// **Sending.** Each stream's bytes wait on their own: ``nextSegment`` gives them, bytes of the connection's own and the caller's
/// body bytes, never copied here. A stream the transport had no room on is passed over until ``didBecomeWritable(_:)``. The first
/// requests needn't wait for the server's settings, and no request ever waits for the server to receive QPACK's table.
///
/// **Errors.** What's wrong with one response is a ``HTTP3ClientEvent/reset(_:_:)`` event with the code to reset its stream with,
/// and the connection goes on. What's wrong with the connection is thrown: close the transport with the code. Then every call
/// throws it again, and the open requests are lost.
///
/// **Memory** is allocated when the connection is made, and grows to the largest field sections and the most requests it has had
/// at once: nothing per frame, nor per request after the first few. A field flagged ``HTTPFieldStore/neverIndexed`` (credentials) stays out of
/// QPACK's table, and what it was encoded to is cleared once it's written.
public struct HTTP3ClientConnection: ~Copyable {
    /// (Kilobytes, asked at every step.)
    private let staysInPlace = StaysInPlace()

    /// What waits to be written on a stream.
    struct Output: ~Copyable {
        var id: UInt64
        /// The connection's own.
        var bytes: ByteBuffer
        /// The caller's, after them.
        var bodyByteCount = 0
        /// Whether the stream's end comes then.
        var hasEnd = false
        /// Whether the transport took less than there was.
        var isFull = false
        /// Whether a request with credentials was written into `bytes`, and not yet cleared.
        var isSecret = false

        init(id: UInt64, capacity: Int) {
            self.id = id
            bytes = ByteBuffer(capacity: capacity)
        }

        var isEmpty: Bool { bytes.isEmpty && bodyByteCount == 0 && !hasEnd }
        var isReady: Bool { !isEmpty && !isFull }

        var segment: HTTP3OutputSegment {
            @_lifetime(borrow self) get {
                HTTP3OutputSegment(stream: HTTP3StreamID(id), bytes: bytes.unread, bodyByteCount: bodyByteCount, endsStream: hasEnd)
            }
        }

        /// Where `bytes` are: until the next change to them.
        var address: UnsafeRawBufferPointer {
            // Unsafe: an address that outlives its span. Safe as its only user, `nextSegment`, says.
            bytes.unread.withUnsafeBytes { unsafe $0 }
        }

        mutating func didSend(_ byteCount: Int) -> Int {
            let own = Swift.min(byteCount, bytes.unreadByteCount)
            let body = byteCount &- own
            precondition(byteCount >= 0 && body <= bodyByteCount, "sent more than there was")
            bytes.consume(own)
            if isSecret, bytes.isEmpty { clear() }
            bodyByteCount &-= body
            if bytes.isEmpty, bodyByteCount == 0 { hasEnd = false } else { isFull = true }
            return body
        }

        private mutating func clear() {
            bytes.clear()
            isSecret = false
        }

        mutating func removeAll() {
            if isSecret { clear() } else { bytes.removeAll() }
            bodyByteCount = 0
            hasEnd = false
            isFull = false
        }
    }

    /// Where in a request stream's received bytes ``next(in:isFinished:on:consumed:)`` is.
    enum Phase {
        /// Between frames, or in a frame's type and length.
        case header
        case data
        /// In a frame of a type this client doesn't know.
        case unknown
        /// In a HEADERS frame.
        case fields
        /// At the end of one that waits for QPACK's table.
        case blocked
    }

    /// A request, open until its response has ended and its own end was written. The memory stays for the next one.
    ///
    /// (`package` only for its metadata's symbol: a client that destroys a connection refers to it, through the generic array.)
    package struct Stream: ~Copyable {
        /// `Self.none` when there's no request here.
        var id: UInt64
        var parser = HTTP3FrameParser(streamKind: .request, role: .client)
        var phase = Phase.header
        var header = HTTP3PartialHeader()
        /// What's left of the frame.
        var remaining = 0
        /// What's left of the response's `content-length`, or -1 without one.
        var remainingContent = -1
        var interimCount = 0
        var isHead = false
        /// Whether the request is a CONNECT; from the final head on, whether the server accepted it: nothing but DATA comes on it then (RFC 9114 §4.4).
        var isConnect = false
        /// Whether the request's end was asked for.
        var hasSentEnd = false
        var hasFinalHead = false
        var hasReceivedEnd = false
        /// The field section that's arriving, or waits.
        var section: ByteBuffer
        var output: Output

        static let none = UInt64.max

        init(id: UInt64) {
            self.id = id
            section = ByteBuffer(capacity: 1_024)
            output = Output(id: id, capacity: 512)
        }

        /// For another request.
        mutating func reuse(id: UInt64) {
            self.id = id
            parser = HTTP3FrameParser(streamKind: .request, role: .client)
            phase = .header
            header = HTTP3PartialHeader()
            remaining = 0
            remainingContent = -1
            interimCount = 0
            hasFinalHead = false
            hasReceivedEnd = false
            output.id = id
        }
    }

    /// A unidirectional stream of the server's.
    struct PeerStream {
        enum Kind {
            /// Its type hasn't arrived.
            case unidentified
            case control
            case encoder
            case decoder
            /// The transport was asked to stop it.
            case unwanted
            /// A WebTransport session's, whose identifier hasn't arrived.
            case webTransport

            var isCritical: Bool { self == .control || self == .encoder || self == .decoder }
        }

        // (In this order 48 bytes, not 64: what's smaller than a word fits behind the optional.)
        let id: UInt64
        /// Its type, or the control stream's frame header.
        var header = HTTP3PartialHeader()
        /// What the server stopped it with, if it goes both ways and did before its session was known.
        var stopCode: HTTP3ErrorCode?
        var kind = Kind.unidentified
        /// How many of a WebTransport stream's bytes came: at most 16.
        var byteCount: UInt8 = 0
    }

    /// An event's parts, before they become views.
    enum Step {
        case proceed
        case needsMore
        case data(Range<Int>)
        case trailers
        case end
        case reset(HTTP3StreamID, HTTP3StreamReset)
        case unblocked(HTTP3StreamID)
        case stopReceiving(HTTP3ErrorCode)
        /// It's in `openedStream`: here it would make every step larger, which each exchange pays for.
        case webTransport
        case goingAway(HTTP3StreamID)
    }

    /// The largest frame on the control stream: SETTINGS of a thousand entries.
    static let maximumControlFrameSize = 16 << 10
    /// The most streams of the server's remembered as unwanted, or not yet identified. (Its three critical ones have a place whatever there is.)
    static let maximumPeerStreamCount = 32

    public let options: HTTP3ClientOptions
    /// The settings the server has sent.
    public internal(set) var peerSettings = HTTP3Settings()
    /// Whether the server's SETTINGS have arrived. Requests needn't wait for them.
    public internal(set) var hasPeerSettings = false
    /// Those of an earlier connection, which this one's may not fall short of.
    var rememberedSettings: HTTP3Settings?
    /// Why the connection failed, if it did: a connection error.
    public internal(set) var failure: HTTP3Error?
    /// The requests open: those with a response still to end, or a request still to be written.
    public internal(set) var streamCount = 0

    var decoder: QPACKDecoder
    var encoder: QPACKEncoder
    var streams = UniqueArray<Stream>()
    /// How many places there are for requests, used or not: memory that's kept.
    package var placeCount: Int { streams.count }
    /// Where the last stream asked for was: usually the next one too.
    var lastSlot = 0

    var peerStreams: [PeerStream] = []
    var controlParser = HTTP3FrameParser(streamKind: .control, role: .client)
    /// The control stream's frame at hand: its type while its payload arrives, what's left of that, and what has come.
    var controlType: HTTP3FrameType?
    var controlRemaining = 0
    var controlPayload = ByteBuffer(capacity: 256)
    /// Instructions of the server's cut short: its encoder's (which gets its room when the first is), and its decoder's.
    var encoderInstructions = ByteBuffer(capacity: 0)
    var decoderInstructions = ByteBuffer(capacity: 64)

    /// The field section being decoded, of the stream `sectionStream` in `sectionSlot`; whether there is one.
    var section = ByteBuffer(capacity: 1_024)
    var sectionSlot = 0
    var sectionStream: UInt64 = 0
    @usableFromInline var isDecoding = false
    var response = HTTPResponseSection(isTrailers: false)

    /// The first stream the server won't process, from GOAWAY.
    var firstRefusedStream: UInt64?
    /// Whether requests on it or later ones are still to be reported.
    var hasRefusedStreams = false
    /// Whether this end sent GOAWAY.
    var isClosing = false
    var idleFrames = IdleFrames()
    /// The last stream given to its WebTransport session.
    var openedStream = HTTP3WebTransportStream(id: HTTP3StreamID(0), session: HTTP3StreamID(0), headerByteCount: 0)

    var control: Output
    var encoderOutput: Output
    var decoderOutput: Output

    /// A connection over a transport whose handshake is complete, with its settings waiting to be written (RFC 9114 §6.2.1): open a
    /// request before writing, and it goes along with them.
    ///
    /// - Parameters:
    ///   - control: A unidirectional stream opened in the transport, for the control stream.
    ///   - encoder: Another, for QPACK's encoder stream.
    ///   - decoder: Another, for its decoder stream.
    public init(control: HTTP3StreamID, encoder: HTTP3StreamID, decoder: HTTP3StreamID, options: HTTP3ClientOptions = HTTP3ClientOptions()) {
        precondition([control, encoder, decoder].allSatisfy { $0.rawValue & 3 == 2 } && control != encoder && encoder != decoder && control != decoder,
                     "the connection's own streams are three unidirectional ones the client opened")
        precondition(options.additionalSettings.count <= 8, "at most eight settings beside HTTP/3's own")
        precondition(Self.areDistinct(options.additionalSettings), "a setting that's HTTP/3's own, one of HTTP/2's, or there twice: H3_SETTINGS_ERROR")
        self.options = options
        self.decoder = QPACKDecoder(maximumTableCapacity: options.tableCapacity, maximumBlockedStreams: options.maximumBlockedStreams,
                                    maximumFieldSectionSize: options.maximumFieldSectionSize)
        self.encoder = QPACKEncoder(maximumTableCapacity: options.encoderTableCapacity)
        self.control = Output(id: control.rawValue, capacity: 64)
        encoderOutput = Output(id: encoder.rawValue, capacity: 64)
        decoderOutput = Output(id: decoder.rawValue, capacity: 256)
        streams.reserveCapacity(4)
        peerStreams.reserveCapacity(4)
        // HTTP/3's own settings, then a WebTransport session's: one frame, a setting at a time.
        let additional = (options.receivesDatagrams ? [HTTP3Setting(.h3Datagram, 1)] : []) + options.additionalSettings
        let additionalByteCount = additional.reduce(0) { byteCount, setting in
            guard let id = QUICVarint().byteCount(of: setting.id.rawValue), let value = QUICVarint().byteCount(of: setting.value) else {
                preconditionFailure("a setting's identifier and value have at most 62 bits")
            }
            return byteCount + id + value
        }
        Self.append(to: &self.control.bytes) { writer throws(BytesError) in
            try writer.write(HTTP3UnidirectionalStreamType.control.rawValue, as: .quic)
            try HTTP3FrameWriter.writeSettings([
                (.qpackMaxTableCapacity, UInt64(options.tableCapacity)),
                (.maxFieldSectionSize, UInt64(options.maximumFieldSectionSize)),
                (.qpackBlockedStreams, UInt64(options.maximumBlockedStreams)),
            ], followedBy: additionalByteCount, to: &writer)
        }
        for setting in additional {
            Self.append(to: &self.control.bytes) { writer throws(BytesError) in
                try writer.write(setting.id.rawValue, as: .quic)
                try writer.write(setting.value, as: .quic)
            }
        }
        Self.append(to: &encoderOutput.bytes) { writer throws(BytesError) in
            try writer.write(HTTP3UnidirectionalStreamType.qpackEncoder.rawValue, as: .quic)
        }
        Self.append(to: &decoderOutput.bytes) { writer throws(BytesError) in
            try writer.write(HTTP3UnidirectionalStreamType.qpackDecoder.rawValue, as: .quic)
        }
    }

    /// Whether settings can go beside those the connection sends itself (RFC 9114 §7.2.4: none twice, and none of HTTP/2's).
    private static func areDistinct(_ settings: [HTTP3Setting]) -> Bool {
        settings.indices.allSatisfy { index in
            let id = settings[index].id
            return id.rawValue > 8 && id != .h3Datagram && !settings[..<index].contains { $0.id == id }
        }
    }

    /// Whether the connection takes no more requests: GOAWAY came or went, or it failed.
    public var isClosingOrFailed: Bool { failure != nil || isClosing || firstRefusedStream != nil }

    // MARK: - Requests

    /// Queues a request's head on a stream: validated, encoded, and framed.
    ///
    /// - Parameters:
    ///   - stream: A bidirectional stream just opened in the transport (which knows how many the server allows).
    ///   - scheme: Empty for CONNECT, as is `path` (RFC 9114 §4.4).
    ///   - authority: The host, and the port unless it's the scheme's: no userinfo. Empty only for a scheme other than `http`
    ///     and `https`.
    ///   - path: The path and query, starting with `/`; or `*`, for OPTIONS.
    ///   - fields: The other fields. HTTP/1's names are lowercased, and connection-specific fields left out.
    ///   - endStream: Whether that's the whole request. If not, its body follows: ``sendData(byteCount:endStream:on:)``.
    /// - Throws: ``HTTP3OpenStreamError``: nothing was queued, so the request can go elsewhere, and the transport's stream is
    ///   unused: reset it with H3_REQUEST_CANCELLED.
    public mutating func openStream(_ stream: HTTP3StreamID, method: RawSpan, scheme: RawSpan, authority: RawSpan, path: RawSpan,
                                    fields: borrowing HTTPFieldStore, endStream: Bool) throws(HTTP3OpenStreamError) {
        precondition(stream.isRequest, "a request goes on a bidirectional stream the client opened")
        guard !isClosingOrFailed else { throw .connectionClosing }
        let isConnect = method.bytesEqual(("CONNECT" as StaticString).bytes)
        guard HTTPRequestRules.isValid(method: method, scheme: scheme, authority: authority, path: path, isConnect: isConnect),
              authority.byteCount > 0 || !scheme.equalsIgnoringASCIICase("https") && !scheme.equalsIgnoringASCIICase("http") else {
            throw .invalidRequest
        }
        try open(stream, method: method, protocolName: RawSpan(), scheme: scheme, authority: authority, path: path, fields: fields, isConnect: isConnect,
                 endStream: endStream)
    }

    /// The same for strings: `openStream(stream, method: "GET", scheme: "https", authority: "example.com", path: "/", fields: fields, endStream: true)`.
    public mutating func openStream(_ stream: HTTP3StreamID, method: String, scheme: String, authority: String, path: String,
                                    fields: borrowing HTTPFieldStore, endStream: Bool) throws(HTTP3OpenStreamError) {
        try openStream(stream, method: method.utf8Span.span.bytes, scheme: scheme.utf8Span.span.bytes, authority: authority.utf8Span.span.bytes,
                       path: path.utf8Span.span.bytes, fields: fields, endStream: endStream)
    }

    /// Queues an extended CONNECT on a stream, for another protocol (RFC 9220): WebSocket's `websocket`, or WebTransport's. If the response is a 2xx, the
    /// stream's data both ways is the protocol's; any other is a response like any.
    ///
    /// - Parameters:
    ///   - stream: As ``openStream(_:method:scheme:authority:path:fields:endStream:)``'s.
    ///   - name: The protocol, for `:protocol`.
    ///   - scheme: `https` or `http`, whatever scheme the protocol has of its own (`wss`).
    ///   - authority: The host, and the port unless it's the scheme's.
    /// - Throws: ``HTTP3OpenStreamError/extendedConnectUnsupported`` unless this connection's settings have come and allow it (remembered ones don't count: never in early
    ///   data); otherwise as `openStream`.
    public mutating func openTunnel(_ stream: HTTP3StreamID, protocol name: RawSpan, scheme: RawSpan, authority: RawSpan, path: RawSpan,
                                    fields: borrowing HTTPFieldStore) throws(HTTP3OpenStreamError) {
        precondition(stream.isRequest, "a request goes on a bidirectional stream the client opened")
        guard !isClosingOrFailed else { throw .connectionClosing }
        guard hasPeerSettings, peerSettings.enableConnectProtocol else { throw .extendedConnectUnsupported }
        guard HTTPRequestRules.isValid(protocolName: name, scheme: scheme, authority: authority, path: path) else { throw .invalidRequest }
        try open(stream, method: ("CONNECT" as StaticString).bytes, protocolName: name, scheme: scheme, authority: authority, path: path, fields: fields,
                 isConnect: true, endStream: false)
    }

    /// Queues a request's head, judged but for its fields.
    @inline(__always)
    private mutating func open(_ stream: HTTP3StreamID, method: RawSpan, protocolName: RawSpan, scheme: RawSpan, authority: RawSpan, path: RawSpan,
                               fields: borrowing HTTPFieldStore, isConnect: Bool, endStream: Bool) throws(HTTP3OpenStreamError) {
        if let index = HTTPRequestRules.firstInvalidField(in: fields) { throw .invalidField(at: index) }
        let byteCount = method.byteCount + protocolName.byteCount + scheme.byteCount + authority.byteCount + path.byteCount + fields.byteCount
        // The four pseudo-header fields' names are 29 bytes; `:protocol` is another 9.
        let protocolByteCount = protocolName.byteCount > 0 ? 9 + 32 : 0
        if let limit = peerSettings.maxFieldSectionSize, UInt64(byteCount + 29 + protocolByteCount + 32 * (fields.count + 4)) > limit {
            throw .fieldSectionTooLarge
        }

        precondition(slot(of: stream.rawValue) == nil, "a stream carries one request")
        let slot = takeSlot(for: stream.rawValue)
        streams[slot].isHead = method.bytesEqual(("HEAD" as StaticString).bytes)
        streams[slot].isConnect = isConnect
        streams[slot].hasSentEnd = endStream
        // No string is written longer than it is, and no integer in more than six bytes, three to a field; and the prefix.
        let bound = byteCount + 18 * (fields.count + 5) + 20
        if fields.hasNeverIndexed { streams[slot].output.isSecret = true }
        if protocolName.byteCount == 0 {
            Self.appendHeaders(to: &streams[slot].output.bytes, instructions: &encoderOutput.bytes, encoder: &encoder, bound: bound) {
                encoder, section, instructions throws(QPACKError) in
                try encoder.encodeRequest(method: method, scheme: scheme, authority: authority, path: path, fields: fields, stream: stream.rawValue,
                                          into: &section, instructions: &instructions)
            }
        } else {
            Self.appendHeaders(to: &streams[slot].output.bytes, instructions: &encoderOutput.bytes, encoder: &encoder, bound: bound) {
                encoder, section, instructions throws(QPACKError) in
                try encoder.encodeTunnel(protocolName: protocolName, scheme: scheme, authority: authority, path: path, fields: fields, stream: stream.rawValue,
                                         into: &section, instructions: &instructions)
            }
        }
        streams[slot].output.hasEnd = endStream
    }

    /// Frames a request's next body bytes, without taking them: they're written from the caller's memory, where the stream's
    /// ``nextSegment``s have room for them, and must stay there until ``didSend(_:on:)`` has counted them or the stream is over.
    ///
    /// - Parameters:
    ///   - byteCount: How many bytes there are to send, past those framed already.
    ///   - endStream: Whether they're the last. With no bytes, ends the request.
    /// - Returns: How many were framed: all of them, and the end, if asked for; or 0 while bytes framed before still wait. `nil`:
    ///   the stream takes no more (it was reset, stopped, cancelled, or ended).
    public mutating func sendData(byteCount: Int, endStream: Bool, on stream: HTTP3StreamID) -> Int? {
        precondition(byteCount >= 0, "sending a negative number of bytes")
        guard failure == nil, let slot = slot(of: stream.rawValue), !streams[slot].hasSentEnd else { return nil }
        guard byteCount > 0 else {
            // Nothing to frame: the end goes after whatever waits.
            if endStream { setSentEnd(at: slot) }
            return 0
        }
        guard streams[slot].output.bodyByteCount == 0 else { return 0 }
        Self.append(to: &streams[slot].output.bytes) { writer throws(BytesError) in
            try HTTP3FrameWriter.writeHeader(.data, length: byteCount, to: &writer)
        }
        streams[slot].output.bodyByteCount = byteCount
        // No credit for a frame here: unlike HTTP/2's windows, what QUIC sends for it isn't counted.
        idleFrames.count = Swift.max(0, idleFrames.count &- byteCount &>> 6)
        if endStream { setSentEnd(at: slot) }
        return byteCount
    }

    private mutating func setSentEnd(at slot: Int) {
        streams[slot].hasSentEnd = true
        streams[slot].output.hasEnd = true
    }

    /// Tells the connection what time it is, which it can't see itself: each tenth of a second since the last call forgives the server a frame or a stream that
    /// carries nothing (``HTTP3ClientOptions/maximumIdleFrameCount``). As often as it's convenient, once in some minutes at least: how often makes no difference to
    /// what's forgiven. The first call only sets the clock; a time before the last one's changes nothing.
    public mutating func passTime(to now: ContinuousClock.Instant) { idleFrames.passTime(to: now) }

    /// Gives a request up: nothing more comes for it, and nothing more is written. Reset its stream in the transport, both ways,
    /// with H3_REQUEST_CANCELLED (or H3_NO_ERROR, when the response has ended and the rest of the request isn't wanted). Nothing to
    /// do for one that's over.
    public mutating func cancel(_ stream: HTTP3StreamID) {
        guard failure == nil, let slot = slot(of: stream.rawValue) else { return }
        forget(at: slot)
    }

    /// Queues GOAWAY, before closing the transport with H3_NO_ERROR: no new requests (those open go on, if it stays).
    public mutating func close() {
        guard failure == nil, !isClosing else { return }
        isClosing = true
        // No push was accepted (RFC 9114 §5.2).
        Self.append(to: &control.bytes) { writer throws(BytesError) in try HTTP3FrameWriter.write(.goaway, integer: 0, to: &writer) }
    }

    // MARK: - Memory

    /// Gives back what a connection doesn't need while it's idle: what long heads and many requests at once took, and the buffer for compressed strings. For when it's
    /// kept with no request open; it may be called at any time between two events, and then keeps what's in use. QPACK's tables stay, and what's needed is made again.
    public mutating func releaseMemory() {
        for slot in streams.indices {
            streams[slot].section.releaseIfEmpty()
            streams[slot].output.bytes.releaseIfEmpty()
        }
        while streams.count > 8, streams[streams.count &- 1].id == Stream.none { streams.removeLast() }
        streams.releaseCapacity()
        if lastSlot >= streams.count { lastSlot = 0 }
        controlPayload.releaseIfEmpty()
        // (`encoderOutput` and `decoderOutput` stay: they have the room that the tables need, and no more.)
        guard !isDecoding else { return }
        section.releaseIfEmpty()
        decoder.releaseScratch()
    }

    // MARK: - Output

    /// Whether there is a ``nextSegment``.
    public var hasOutput: Bool { nextSegment != nil }

    /// What to write next, if anything waits on a stream that isn't full: the connection's own streams' first. Write as much of it
    /// as the transport takes, then ``didSend(_:on:)``.
    public var nextSegment: HTTP3OutputSegment? {
        @_lifetime(borrow self) get {
            if failure != nil { return nil }
            if control.isReady { return control.segment }
            if encoderOutput.isReady { return encoderOutput.segment }
            if decoderOutput.isReady { return decoderOutput.segment }
            for slot in streams.indices where streams[slot].output.isReady {
                let output = (id: streams[slot].output.id, bodyByteCount: streams[slot].output.bodyByteCount, hasEnd: streams[slot].output.hasEnd)
                // Unsafe: a span made again from its address, with a lifetime set by hand, since a borrow of an array's element
                // can't be returned. Safe: the bytes are in the stream's own buffer, which only a mutation of the connection
                // changes or frees, and the borrow excludes one.
                let bytes = unsafe _overrideLifetime(RawSpan(_unsafeBytes: streams[slot].output.address), borrowing: self)
                return HTTP3OutputSegment(stream: HTTP3StreamID(output.id), bytes: bytes, bodyByteCount: output.bodyByteCount, endsStream: output.hasEnd)
            }
            return nil
        }
    }

    /// Counts `byteCount` bytes of the stream's segment as written: its own first, then the caller's. If that's all of them,
    /// the stream's end is taken as given, too, if it was due; if not, the stream is full: it's passed over until
    /// ``didBecomeWritable(_:)``.
    ///
    /// - Returns: How many of them were the caller's.
    @discardableResult
    public mutating func didSend(_ byteCount: Int, on stream: HTTP3StreamID) -> Int {
        let id = stream.rawValue
        if let slot = slot(of: id) {
            let body = streams[slot].output.didSend(byteCount)
            removeIfDone(at: slot)
            return body
        }
        if id == control.id { return control.didSend(byteCount) }
        if id == encoderOutput.id { return encoderOutput.didSend(byteCount) }
        guard id == decoderOutput.id else { return 0 }
        _ = decoderOutput.didSend(byteCount)
        // What has gathered since.
        if decoderOutput.bytes.isEmpty { writeDecoderInstructions() }
        return 0
    }

    /// Says that the transport has room again on a stream that was full.
    public mutating func didBecomeWritable(_ stream: HTTP3StreamID) {
        let id = stream.rawValue
        if let slot = slot(of: id) {
            streams[slot].output.isFull = false
        } else if id == control.id {
            control.isFull = false
        } else if id == encoderOutput.id {
            encoderOutput.isFull = false
        } else if id == decoderOutput.id {
            decoderOutput.isFull = false
        }
    }

    // MARK: - Input

    /// The next event of `stream`, any the server sends on, from `bytes`, its unread bytes. What's done with is taken from them, also for ``HTTP3ClientEvent/needsMore``: call it
    /// until it gives that, before turning to another stream. On a stream that was cancelled or reset, all of them are.
    ///
    /// - Parameter isFinished: Whether the stream ends after `bytes`. (There may be none: an end that comes alone is told by itself.)
    /// - Throws: A connection error (``HTTP3Error/connection(_:)``, never a stream's), again at every later call: close the
    ///   transport with its code.
    @_lifetime(copy bytes, &self)
    @inlinable
    public mutating func next(in bytes: inout RawSpan, isFinished: Bool, on stream: HTTP3StreamID) throws(HTTP3Error) -> HTTP3ClientEvent {
        let given = bytes
        var consumed = 0
        let event = try next(in: given, isFinished: isFinished, on: stream, consumed: &consumed)
        bytes = given.extracting(droppingFirst: consumed)
        return event
    }

    /// The same, for whoever has to let go of the bytes by their number. Call it until it gives
    /// ``HTTP3ClientEvent/needsMore``, each time with the bytes past those consumed, before turning to another stream.
    ///
    /// - Parameters:
    ///   - isFinished: Whether the stream ends after `bytes`. (There may be none: an end that comes alone is told by itself.)
    ///   - consumed: Set to how many bytes are done with, once the event has been used (its views may be of them). Also for
    ///     ``HTTP3ClientEvent/needsMore``. On a stream that was cancelled or reset, all of them.
    /// - Throws: A connection error (``HTTP3Error/connection(_:)``, never a stream's), again at every later call: close the
    ///   transport with its code.
    @_lifetime(copy bytes, &self)
    @inlinable
    public mutating func next(in bytes: RawSpan, isFinished: Bool, on stream: HTTP3StreamID, consumed: inout Int) throws(HTTP3Error) -> HTTP3ClientEvent {
        consumed = 0
        if !isDecoding {
            let start = takeData(bytes, stream.rawValue, &consumed)
            if start >= 0 { return .data(stream, bytes.extracting(start..<consumed)) }
        }
        return try nextEvent(in: bytes, isFinished: isFinished, on: stream, consumed: &consumed)
    }

    /// The next event, when it isn't a frame's bytes. (A call of its own from the client, so that neither path pays for the other's registers.)
    @usableFromInline
    @_lifetime(copy bytes, &self)
    mutating func nextEvent(in bytes: RawSpan, isFinished: Bool, on stream: HTTP3StreamID, consumed: inout Int) throws(HTTP3Error) -> HTTP3ClientEvent {
        while true {
            if isDecoding {
                let stream = HTTP3StreamID(sectionStream)
                let raw = decoder.step(in: section.unread)
                if raw.isValidField, response.takesPlainly(raw.knownName) {
                    return .field(stream, HTTPDecodedField(raw, block: section.unread, decoder: &decoder).view)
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
            do throws(HTTP3Error) { step = try advance(bytes, isFinished: isFinished, stream.rawValue, &consumed) } catch { throw fail(error) }
            switch step {
            case .proceed: continue
            case .needsMore: return .needsMore
            case let .data(range): return .data(stream, bytes.extracting(range))
            case .trailers: return .trailers(stream)
            case .end: return .end(stream)
            case let .reset(stream, reset): return .reset(stream, reset)
            case let .unblocked(stream): return .unblocked(stream)
            case let .stopReceiving(code): return .stopReceiving(stream, code)
            case .webTransport: return .webTransportStream(openedStream)
            case let .goingAway(first): return .goingAway(firstRefused: first)
            }
        }
    }

    /// Says that the server reset a stream: whatever arrived on it and wasn't read is gone.
    ///
    /// - Returns: The end of the request on it, as a ``HTTP3ClientEvent/reset(_:_:)`` would tell it; `nil` if none is open there, or
    ///   its response was complete. Also for a stream the server opened that goes both ways, with
    ///   ``HTTP3ClientOptions/acceptsWebTransportStreams``, whose session wasn't told: nobody will ever send on it, so reset it in the transport, with the code.
    /// - Throws: As ``next(in:isFinished:on:consumed:)``, H3_CLOSED_CRITICAL_STREAM for a stream the connection can't do without.
    public mutating func didReset(_ stream: HTTP3StreamID, code: HTTP3ErrorCode) throws(HTTP3Error) -> HTTP3StreamReset? {
        if let failure { throw failure }
        guard let slot = slot(of: stream.rawValue) else {
            do throws(HTTP3Error) { try peerStreamEnded(stream.rawValue) } catch { throw fail(error) }
            let isOurs = stream.rawValue & 3 == 1 && options.acceptsWebTransportStreams
            return isOurs ? HTTP3StreamReset(cause: .peer, code: .webTransportBufferedStreamRejected) : nil
        }
        guard !streams[slot].hasReceivedEnd else { return nil }
        forget(at: slot)
        return HTTP3StreamReset(cause: .peer, code: code)
    }

    /// Says that the server asked to stop sending on a stream, whose sending side the transport has reset. A response may still come
    /// (RFC 9114 §4.1), but no more of the request is wanted. For a stream the server opened for a WebTransport session that wasn't told yet, `code` comes with
    /// ``HTTP3ClientEvent/webTransportStream(_:)``.
    ///
    /// - Throws: H3_CLOSED_CRITICAL_STREAM if it's one of the connection's own.
    public mutating func didStopSending(_ stream: HTTP3StreamID, code: HTTP3ErrorCode = .noError) throws(HTTP3Error) {
        if let failure { throw failure }
        let id = stream.rawValue
        if id == control.id || id == encoderOutput.id || id == decoderOutput.id { throw fail(.connection(.closedCriticalStream)) }
        guard let slot = slot(of: id) else { return peerStreamStopped(id, code) }
        streams[slot].hasSentEnd = true
        streams[slot].output.removeAll()
        removeIfDone(at: slot)
    }
}
