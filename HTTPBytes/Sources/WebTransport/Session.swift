public import Bytes
public import HTTP3
public import HTTPBytes

/// A client's WebTransport session over HTTP/3 (draft-ietf-webtrans-http3-17, and older drafts), without I/O.
///
/// The session is a request's stream, on which it and the server exchange capsules; its own streams and datagrams are QUIC's, and their bytes never pass through here:
/// the driver writes and reads them where QUIC has them, and tells the session how many. What a driver does:
///
/// 1. Before connecting, ``WebTransportOptions/prepare(_:)`` the HTTP/3 connection's options, and have QUIC offer datagrams, reliable resets, and streams of the server's.
/// 2. With the server's settings there, ``init(opening:on:transport:authority:path:fields:options:)``. It's QUIC's most urgent stream.
/// 3. Give it what the HTTP/3 connection says of that stream: ``receive(_:)`` for a field, ``receive(_:)`` for the head's end, ``receive(_:consumed:)`` for data until
///    ``WebTransportEvent/needsMore``, ``receiveEnd()``, and ``receiveReset()``.
/// 4. After anything, ``frameOutput(on:)`` if ``needsOutput``. The segments the HTTP/3 connection then has for the stream take their body from ``output``, and what was
///    written of it is counted with ``didSend(_:)``.
/// 5. To open a stream: ``mayOpenStream(bidirectional:)``, then the QUIC stream, then ``openStream(_:to:)``, which writes its beginning; tell QUIC to have
///    ``WebTransportStream/headerByteCount`` bytes of it arrive whatever happens.
/// 6. For ``HTTP3ClientEvent/webTransportStream(_:)``, ``accept(_:)``.
/// 7. Before a write, ``writableByteCount(_:)``; after it, ``didWrite(_:on:)``. After a read, ``didRead(_:on:)``. Then ``didFinishSending(_:)`` or
///    ``didResetSending(_:finalSize:)``, ``didFinishReceiving(_:)`` or ``didReceiveReset(_:finalSize:)``, each once.
/// 8. Datagrams: ``writeDatagramHeader(to:)``, then the payload; ``receiveDatagram(_:)``.
/// 9. When ``state`` is `.closed`, whoever closed it, or a call threw: reset every stream of the session's that's left with
///    ``HTTP3/HTTP3ErrorCode/webTransportSessionGone``, delivering its header, and stop reading it with the same. After a ``WebTransportError`` the session's own stream
///    is cancelled, with its code.
///
/// One session on a connection: streams for another are refused.
public struct WebTransportSession: ~Copyable {
    @frozen
    public enum State: Sendable, Hashable {
        /// The server hasn't answered.
        case connecting
        case open
        /// No streams or datagrams, new or old. The session's own stream may still have something to send.
        case closed
    }

    /// How many of the server's streams are held before it's known that the server accepted.
    public static let maximumHeldStreamCount = 16
    /// How many datagrams, and of how many bytes together. The later ones are dropped.
    public static let maximumHeldDatagramCount = 32
    public static let maximumHeldDatagramByteCount = 64 << 10
    /// The longest message to close with.
    public static let maximumMessageByteCount = 1_024
    static let maximumInteger: UInt64 = 1 << 62 - 1
    static let maximumStreamCount: UInt64 = 1 << 60

    /// The streams of one kind that one end opened.
    private struct StreamCount {
        /// Opened, and allowed: both for the session's whole life.
        var opened: UInt64 = 0
        var limit: UInt64
        /// Those the server opened that are over, and how many it may have at once.
        var finished: UInt64 = 0
        var window: UInt64 = 0
    }

    /// Capsules there's reason to send: at most one of each, made with what holds then.
    private struct Pending: OptionSet {
        let rawValue: UInt8
        static let drain = Self(rawValue: 1)
        static let maxData = Self(rawValue: 2)
        static let maxStreamsBidirectional = Self(rawValue: 4)
        static let maxStreamsUnidirectional = Self(rawValue: 8)
        static let dataBlocked = Self(rawValue: 16)
        static let streamsBlockedBidirectional = Self(rawValue: 32)
        static let streamsBlockedUnidirectional = Self(rawValue: 64)
    }

    /// Its CONNECT stream.
    public let id: HTTP3StreamID
    public let version: WebTransportVersion
    /// Whether the session has limits of its own: both ends gave some.
    public let hasLimits: Bool
    public private(set) var state = State.connecting
    /// Whether the server ever accepted it.
    private var hasOpened = false
    /// Whether the server asked to finish.
    public private(set) var isDraining = false
    /// Which of ``WebTransportOptions/protocols`` the server chose.
    public private(set) var protocolIndex: Int?

    private let protocols: [String]
    private let requiresProtocol: Bool
    /// `WT-Protocol`s seen in this head, and whether what's chosen wasn't offered.
    private var protocolFieldCount = 0
    private var isProtocolUnknown = false

    private var reader = HTTP3CapsuleReader()
    /// Whether WT_CLOSE_SESSION came: nothing may follow.
    private var isClosedByCapsule = false
    /// Its message.
    private var closeMessage = ByteBuffer(capacity: 0)

    // What this end may do.
    private var writtenByteCount: UInt64 = 0
    private var writeLimit: UInt64 = 0
    private var ours: (bidirectional: StreamCount, unidirectional: StreamCount)
    /// What the server was last told is in the way, so that it's told once.
    private var blockedLimit = UInt64.max
    private var blockedStreamLimits = (bidirectional: UInt64.max, unidirectional: UInt64.max)

    // What the server may do.
    private var readByteCount: UInt64 = 0
    private var readLimit: UInt64
    private let readWindow: UInt64
    private var theirs: (bidirectional: StreamCount, unidirectional: StreamCount)

    private var pending: Pending = []
    private var bytes = ByteBuffer(capacity: 256)
    /// How many of `bytes` are in a frame.
    private var framedByteCount = 0
    /// Whether the stream ends after them, and whether that was said.
    private var isEnding = false
    private var isEndFramed = false

    private var heldStreams = InlineArray<16, WebTransportStream>(repeating: WebTransportStream(HTTP3StreamID(0), headerByteCount: 0))
    private var heldStreamCount = 0
    private var nextHeld = 0
    /// Each after its length, two bytes.
    private var heldDatagrams = ByteBuffer(capacity: 0)
    private var heldDatagramCount = 0

    // MARK: - Opening

    /// Asks the server for a session: an extended CONNECT on `stream`, which the driver has opened and nothing was sent on.
    ///
    /// - Parameters:
    ///   - transport: What the server's transport parameters allow.
    ///   - fields: The application's own, `origin` for a browser's.
    /// - Throws: ``WebTransportOpenError``: nothing was queued.
    public init(opening stream: HTTP3StreamID, on connection: inout HTTP3ClientConnection, transport: WebTransportTransport, authority: RawSpan, path: RawSpan,
                fields: HTTPFieldStore = HTTPFieldStore(), options: WebTransportOptions = WebTransportOptions()) throws(WebTransportOpenError) {
        guard connection.hasPeerSettings else { throw .noSettings }
        let settings = connection.peerSettings, limits = settings.webTransport
        guard limits.isSupported else { throw .unsupported }
        let version: WebTransportVersion = limits.enabled != 0 ? .draft17 : limits.enabledDraft15 != 0 ? .draft15 : .older
        // Reliable resets came late: a server of an older draft may do without, and gets plain ones.
        guard settings.enableConnectProtocol, settings.h3Datagram, transport.takesDatagrams, transport.hasReliableReset || version != .draft17 else {
            throw .requirementsNotMet
        }
        var fields = fields
        do throws(HTTPFieldError) {
            if !options.protocols.isEmpty {
                let value = try Self.listed(options.protocols)
                try fields.append(name: ("wt-available-protocols" as StaticString).bytes, value: value.span.bytes)
            }
            // What draft 2 asks of its clients.
            if version == .older { try fields.append(name: ("sec-webtransport-http3-draft02" as StaticString).bytes, value: ("1" as StaticString).bytes) }
        } catch { throw .invalidProtocol }
        let name = version == .older ? ("webtransport" as StaticString).bytes : ("webtransport-h3" as StaticString).bytes
        do throws(HTTP3OpenStreamError) {
            try connection.openTunnel(stream, protocol: name, scheme: ("https" as StaticString).bytes, authority: authority, path: path, fields: fields)
        } catch { throw .request(error) }
        self.init(id: stream, version: version, limits: limits, options: options)
    }

    private init(id: HTTP3StreamID, version: WebTransportVersion, limits: HTTP3WebTransportSettings, options: WebTransportOptions) {
        self.id = id
        self.version = version
        hasLimits = options.hasLimits && limits.initialMaxData | limits.initialMaxStreamsBidi | limits.initialMaxStreamsUni != 0
        protocols = options.protocols
        requiresProtocol = options.requiresProtocol
        writeLimit = limits.initialMaxData
        ours = (StreamCount(limit: limits.initialMaxStreamsBidi), StreamCount(limit: limits.initialMaxStreamsUni))
        readWindow = min(options.maximumUnreadByteCount, Self.maximumInteger)
        readLimit = readWindow
        let bidirectional = min(options.maximumBidirectionalStreamCount, Self.maximumStreamCount)
        let unidirectional = min(options.maximumUnidirectionalStreamCount, Self.maximumStreamCount)
        theirs = (StreamCount(limit: bidirectional, window: bidirectional), StreamCount(limit: unidirectional, window: unidirectional))
    }

    /// The protocols as a List of Strings (RFC 9651 §3.1).
    private static func listed(_ protocols: [String]) throws(HTTPFieldError) -> [UInt8] {
        var list: [UInt8] = []
        for name in protocols {
            guard !name.isEmpty, name.utf8.allSatisfy({ 0x20..<0x7F ~= $0 }) else { throw .invalidValue }
            if !list.isEmpty { list += [0x2C, 0x20] }
            list.append(0x22)
            for byte in name.utf8 {
                if byte == 0x22 || byte == 0x5C { list.append(0x5C) }
                list.append(byte)
            }
            list.append(0x22)
        }
        return list
    }

    // MARK: - The session's stream

    /// Takes a field of the response's head: `WT-Protocol` is looked at.
    public mutating func receive(_ field: HTTPFieldView) {
        guard state == .connecting, field.name.bytesEqual(("wt-protocol" as StaticString).bytes) else { return }
        protocolFieldCount += 1
        protocolIndex = nil
        isProtocolUnknown = false
        // Several are one list, which isn't an Item; nor is anything but a String wanted: then there's none.
        guard protocolFieldCount == 1, let item = try? HTTPStructuredItem(parsing: field.value), case let .string(name) = item.bareItem else { return }
        protocolIndex = protocols.firstIndex { name.isEqual(to: $0.utf8Span.span.bytes) }
        isProtocolUnknown = protocolIndex == nil
    }

    /// Takes the end of the response's head, an interim one's too.
    ///
    /// - Throws: ``WebTransportError`` for a protocol that wasn't offered, or none if one's required.
    @_lifetime(immortal)
    public mutating func receive(_ head: HTTP3ResponseHead) throws(WebTransportError) -> WebTransportEvent {
        guard state == .connecting else { return .needsMore }
        if head.isInterim {
            protocolFieldCount = 0
            protocolIndex = nil
            isProtocolUnknown = false
            return .needsMore
        }
        guard head.status.code < 300 else {
            state = .closed
            return .refused(head.status)
        }
        // (A choice from a client that offered nothing says nothing.)
        if !protocols.isEmpty, isProtocolUnknown || requiresProtocol && protocolIndex == nil { throw fail(.webTransportALPNError) }
        state = .open
        hasOpened = true
        return .established
    }

    /// The next thing the server says in data of the session's stream. Call it until it gives ``WebTransportEvent/needsMore``, each time with the bytes past those
    /// consumed.
    ///
    /// - Parameter consumed: Set to how many bytes are done with, once the event has been used. Also for ``WebTransportEvent/needsMore``, which takes all of them.
    /// - Throws: ``WebTransportError``: a capsule that's malformed, prohibited, or too long; a limit that doesn't grow; data after the server closed the session.
    @_lifetime(copy bytes, &self)
    public mutating func receive(_ bytes: RawSpan, consumed: inout Int) throws(WebTransportError) -> WebTransportEvent {
        consumed = 0
        guard state == .open else {
            // What comes after this end closed is no matter; nor is a refusal's body.
            guard !isClosedByCapsule || bytes.isEmpty else { throw fail(.messageError) }
            consumed = bytes.byteCount
            return .needsMore
        }
        switch try nextCapsule(in: bytes, &consumed) {
        case .needsMore: return .needsMore
        case .draining: return .draining
        case .dataAllowed: return .dataAllowed
        case let .streamsAllowed(bidirectional): return .streamsAllowed(bidirectional: bidirectional)
        // (It was validated when it came.)
        case let .closed(code): return .closed(code: code, message: UTF8Span(validating: closeMessage.unread)!)
        }
    }

    /// ``WebTransportEvent``, but for what depends on memory.
    private enum Step {
        case needsMore, draining, dataAllowed
        case streamsAllowed(Bool)
        case closed(UInt32)
    }

    /// How long a capsule's value may be; `nil` for one to skip: those of flow control without limits, even malformed, and DATAGRAM, too: datagrams come as QUIC's.
    private static func maximumByteCount(of type: HTTP3CapsuleType, hasLimits: Bool) -> Int? {
        switch type {
        case .closeSession: 4 + maximumMessageByteCount
        case .drainSession, .maxStreamData, .streamDataBlocked: 0
        case .maxData, .maxStreamsBidirectional, .maxStreamsUnidirectional, .dataBlocked, .streamsBlockedBidirectional, .streamsBlockedUnidirectional: hasLimits ? 8 : nil
        default: nil
        }
    }

    private mutating func nextCapsule(in bytes: RawSpan, _ consumed: inout Int) throws(WebTransportError) -> Step {
        let hasLimits = hasLimits
        while true {
            var count = 0
            // What's in the capsule is read before anything else changes: it's in the reader's memory, or in `bytes`.
            let type: HTTP3CapsuleType, number: UInt64?
            do throws(HTTP3CapsuleError) {
                switch try reader.next(in: bytes.extracting(droppingFirst: consumed), consumed: &count, maximumByteCount: { Self.maximumByteCount(of: $0, hasLimits: hasLimits) }) {
                case let .capsule(found, value):
                    type = found
                    if found == .closeSession {
                        number = Self.closeCode(value)
                        if number != nil {
                            closeMessage.makeRoom(for: value.byteCount)
                            closeMessage.append(copying: value.extracting(droppingFirst: 4))
                        }
                    } else { number = Self.integer(value) }
                case .needsMore:
                    consumed &+= count
                    return .needsMore
                }
            } catch { throw fail(error.code) }
            consumed &+= count
            switch type {
            case .closeSession:
                guard let number else { throw fail(.messageError) }
                state = .closed
                isClosedByCapsule = true
                end()
                return .closed(UInt32(truncatingIfNeeded: number))
            case .drainSession:
                guard !isDraining else { continue }
                isDraining = true
                return .draining
            case .maxData:
                let limit = try required(number)
                guard limit > writeLimit else { throw fail(.webTransportFlowControlError) }
                writeLimit = limit
                pending.remove(.dataBlocked)
                return .dataAllowed
            case .maxStreamsBidirectional:
                ours.bidirectional.limit = try raised(ours.bidirectional.limit, to: required(number))
                pending.remove(.streamsBlockedBidirectional)
                return .streamsAllowed(true)
            case .maxStreamsUnidirectional:
                ours.unidirectional.limit = try raised(ours.unidirectional.limit, to: required(number))
                pending.remove(.streamsBlockedUnidirectional)
                return .streamsAllowed(false)
            // What's in the server's way was told, or will be when something's read.
            case .dataBlocked: _ = try required(number)
            case .streamsBlockedBidirectional, .streamsBlockedUnidirectional:
                guard try required(number) <= Self.maximumStreamCount else { throw fail(.webTransportFlowControlError) }
            // Those of WebTransport over HTTP/2 (§5.4).
            default: throw fail(.messageError)
            }
        }
    }

    /// The server ended its stream: between two capsules, that closes the session as a WT_CLOSE_SESSION without a code or a message would.
    @_lifetime(immortal)
    public mutating func receiveEnd() throws(WebTransportError) -> WebTransportEvent {
        guard state == .open else { return .needsMore }
        guard reader.isBetweenCapsules else { throw fail(.messageError) }
        state = .closed
        end()
        return .closed(code: 0, message: Self.noMessage)
    }

    /// The session's stream was reset, or the connection is lost; or the server stopped the stream, which ends the session, too: only after what came before was given to
    /// ``receive(_:consumed:)``, for it may say why.
    public mutating func receiveReset() {
        state = .closed
        dropOutput()
    }

    /// The value of a capsule that's one integer.
    private static func integer(_ value: RawSpan) -> UInt64? {
        var reader = BigEndianBytesReader(value)
        guard let integer = try? reader.read(.quic), reader.byteOffset == value.byteCount else { return nil }
        return integer
    }

    /// The code of a WT_CLOSE_SESSION whose message is valid.
    private static func closeCode(_ value: RawSpan) -> UInt64? {
        guard value.byteCount >= 4, UTF8Span(validating: value.extracting(droppingFirst: 4)) != nil else { return nil }
        return UInt64(UInt32(bigEndian: value.load(fromByteOffset: 0, as: UInt32.self)))
    }

    private mutating func required(_ number: UInt64?) throws(WebTransportError) -> UInt64 {
        guard let number else { throw fail(.messageError) }
        return number
    }

    private mutating func raised(_ limit: UInt64, to new: UInt64) throws(WebTransportError) -> UInt64 {
        guard new > limit, new <= Self.maximumStreamCount else { throw fail(.webTransportFlowControlError) }
        return new
    }

    /// Ends the session for the server's fault.
    private mutating func fail(_ code: HTTP3ErrorCode) -> WebTransportError {
        state = .closed
        dropOutput()
        return WebTransportError(code)
    }

    // MARK: - Closing

    /// Tells the server that this end would like to finish: nothing else changes.
    public mutating func drain() {
        if state == .open { pending.insert(.drain) }
    }

    /// Ends the session, telling the server why: WT_CLOSE_SESSION, and the stream's end. Then see to the session's streams (step 9). What the server still says isn't
    /// looked at.
    ///
    /// - Parameter message: Cut at a character's beginning if it's longer than ``maximumMessageByteCount``.
    public mutating func close(code: UInt32, message: UTF8Span) {
        guard state != .closed else { return }
        state = .closed
        let text = message.span.bytes
        var count = min(text.byteCount, Self.maximumMessageByteCount)
        if count < text.byteCount {
            while count > 0, text.byte(at: count) & 0xC0 == 0x80 { count &-= 1 }
        }
        append { writer throws(BytesError) in
            try HTTP3CapsuleReader.writeHeader(.closeSession, byteCount: 4 + count, to: &writer)
            try writer.write(code)
            try writer.write(text.extracting(..<count))
        }
        end()
    }

    /// Ends the session, telling the server only a code.
    public mutating func close(code: UInt32 = 0) { close(code: code, message: Self.noMessage) }

    /// (No bytes are valid UTF-8.)
    private static var noMessage: UTF8Span {
        @_lifetime(immortal) get { UTF8Span(validating: ("" as StaticString).bytes)! }
    }

    /// Nothing but what's written already goes before the stream's end.
    private mutating func end() {
        pending = []
        isEnding = true
        heldStreamCount = 0
        nextHeld = 0
    }

    /// Nothing more is framed. (What is already stays: the HTTP/3 connection may ask for it until the driver has cancelled the stream.)
    private mutating func dropOutput() {
        end()
        isEndFramed = true
    }

    // MARK: - Output

    /// Whether ``frameOutput(on:)`` has something to do.
    public var needsOutput: Bool { !pending.isEmpty || !isEndFramed && (isEnding || bytes.unreadByteCount > framedByteCount) }

    /// Has the capsules that wait framed as data of the session's stream. While some of the last ones aren't written, nothing happens: call it again then.
    public mutating func frameOutput(on connection: inout HTTP3ClientConnection) {
        guard needsOutput, framedByteCount == 0 else { return }
        if !pending.isEmpty { writePending() }
        let count = bytes.unreadByteCount
        guard connection.sendData(byteCount: count, endStream: isEnding, on: id) != nil else {
            // The stream takes no more: its reset says the rest.
            pending = []
            bytes.removeAll()
            isEndFramed = isEnding
            return
        }
        framedByteCount = count
        isEndFramed = isEnding
    }

    /// The body of the session's stream that's next: as much of it as ``HTTP3OutputSegment/bodyByteCount`` says goes after the segment's bytes.
    public var output: RawSpan {
        @_lifetime(borrow self) get { bytes.unread }
    }

    /// Counts what ``HTTP3ClientConnection/didSend(_:on:)`` said was the caller's.
    public mutating func didSend(_ byteCount: Int) {
        precondition(byteCount <= framedByteCount, "more than was framed")
        bytes.consume(byteCount)
        framedByteCount &-= byteCount
        if bytes.isEmpty { bytes.removeAll() }
    }

    /// One capsule for each reason, with the numbers of now. At most 7 of 17 bytes.
    private mutating func writePending() {
        let pending = pending
        self.pending = []
        if pending.contains(.drain) { append { writer throws(BytesError) in try HTTP3CapsuleReader.writeHeader(.drainSession, byteCount: 0, to: &writer) } }
        if pending.contains(.maxData) { append(.maxData, readLimit) }
        if pending.contains(.maxStreamsBidirectional) { append(.maxStreamsBidirectional, theirs.bidirectional.limit) }
        if pending.contains(.maxStreamsUnidirectional) { append(.maxStreamsUnidirectional, theirs.unidirectional.limit) }
        if pending.contains(.dataBlocked) { append(.dataBlocked, writeLimit) }
        if pending.contains(.streamsBlockedBidirectional) { append(.streamsBlockedBidirectional, ours.bidirectional.limit) }
        if pending.contains(.streamsBlockedUnidirectional) { append(.streamsBlockedUnidirectional, ours.unidirectional.limit) }
    }

    private mutating func append(_ type: HTTP3CapsuleType, _ value: UInt64) {
        append { writer throws(BytesError) in
            try HTTP3CapsuleReader.writeHeader(type, byteCount: QUICVarint().byteCount(of: value)!, to: &writer)
            try writer.write(value, as: .quic)
        }
    }

    private mutating func append(_ body: (inout BigEndianBytesWriter) throws(BytesError) -> Void) {
        bytes.makeRoom(for: Self.maximumMessageByteCount + 32)
        // There's room for the longest capsule there is.
        try! bytes.fill { output throws(BytesError) in try output.withBytesWriter(mode: BigEndianBytes.self, body) }
    }

    // MARK: - Streams

    /// Whether the session is open and has room for another stream of this end's. If the server's limit is in the way, it's told, once;
    /// ``WebTransportEvent/streamsAllowed(bidirectional:)`` says when there's more. (QUIC has a limit of its own.)
    public mutating func mayOpenStream(bidirectional: Bool) -> Bool {
        guard state == .open else { return false }
        guard hasLimits else { return true }
        let count = bidirectional ? ours.bidirectional : ours.unidirectional
        if count.opened < count.limit { return true }
        if bidirectional, blockedStreamLimits.bidirectional != count.limit {
            blockedStreamLimits.bidirectional = count.limit
            pending.insert(.streamsBlockedBidirectional)
        } else if !bidirectional, blockedStreamLimits.unidirectional != count.limit {
            blockedStreamLimits.unidirectional = count.limit
            pending.insert(.streamsBlockedUnidirectional)
        }
        return false
    }

    /// How many bytes ``openStream(_:to:)`` writes at most.
    public static let maximumStreamHeaderByteCount = 10

    /// Makes a stream this end opened one of the session's, and writes its first bytes, which say so.
    ///
    /// - Parameters:
    ///   - stream: A new QUIC stream, of either kind.
    ///   - output: Has room for ``maximumStreamHeaderByteCount`` bytes. They count as nobody's: not in ``didWrite(_:on:)``.
    /// - Precondition: ``mayOpenStream(bidirectional:)``.
    public mutating func openStream(_ stream: HTTP3StreamID, to output: inout OutputRawSpan) -> WebTransportStream {
        precondition(!stream.isServerInitiated, "a stream the server opened")
        precondition(state == .open, "the session isn't open")
        if stream.isBidirectional { ours.bidirectional.opened &+= 1 } else { ours.unidirectional.opened &+= 1 }
        precondition(!hasLimits || (stream.isBidirectional ? ours.bidirectional.opened <= ours.bidirectional.limit : ours.unidirectional.opened <= ours.unidirectional.limit),
                     "more streams than the server allows")
        // 0x41 or 0x54, in two bytes; then the session.
        output.append(0x40)
        output.append(stream.isBidirectional ? 0x41 : 0x54)
        let value = id.rawValue, byteCount = QUICVarint().byteCount(of: value)!
        let word = value | UInt64(byteCount.trailingZeroBitCount) &<< UInt64(8 &* byteCount &- 2)
        for index in 0..<byteCount { output.append(UInt8(truncatingIfNeeded: word &>> UInt64(8 &* (byteCount &- 1 &- index)))) }
        return WebTransportStream(stream, headerByteCount: 2 &+ byteCount)
    }

    /// Takes a stream the server opened. If the server had stopped it already, ``HTTP3WebTransportStream/stopCode`` says so, which nobody else does.
    ///
    /// - Throws: ``WebTransportError`` for one more than ``WebTransportOptions`` allow.
    public mutating func accept(_ opened: HTTP3WebTransportStream) throws(WebTransportError) -> WebTransportAcceptance {
        guard opened.session == id else { return .refused(.webTransportBufferedStreamRejected) }
        guard state != .closed else { return .refused(.webTransportSessionGone) }
        // This end's half of a stream that goes both ways has no header: `finalSize` is told apart by it.
        let stream = WebTransportStream(opened.id, headerByteCount: opened.headerByteCount)
        if hasLimits {
            let isWithin = opened.id.isBidirectional ? theirs.bidirectional.opened < theirs.bidirectional.limit : theirs.unidirectional.opened < theirs.unidirectional.limit
            guard isWithin else { throw fail(.webTransportFlowControlError) }
        }
        if state == .connecting {
            guard heldStreamCount < Self.maximumHeldStreamCount else { return .refused(.webTransportBufferedStreamRejected) }
            heldStreams[heldStreamCount] = stream
            heldStreamCount &+= 1
        }
        if opened.id.isBidirectional { theirs.bidirectional.opened &+= 1 } else { theirs.unidirectional.opened &+= 1 }
        return state == .connecting ? .held : .accepted(stream)
    }

    /// The next stream that was ``WebTransportAcceptance/held``, once the session is open: in the order they came.
    public mutating func nextHeldStream() -> WebTransportStream? {
        guard state == .open, nextHeld < heldStreamCount else { return nil }
        nextHeld &+= 1
        return heldStreams[nextHeld &- 1]
    }

    /// How many of `byteCount` bytes the server lets the session send now, on any stream. If that's not all, it's told, once;
    /// ``WebTransportEvent/dataAllowed`` says when there's more.
    public mutating func writableByteCount(_ byteCount: Int) -> Int {
        guard state == .open else { return 0 }
        guard hasLimits, UInt64(byteCount) > writeLimit &- writtenByteCount else { return byteCount }
        if blockedLimit != writeLimit {
            blockedLimit = writeLimit
            pending.insert(.dataBlocked)
        }
        return Int(writeLimit &- writtenByteCount)
    }

    /// Counts bytes QUIC took for a stream, without its header.
    ///
    /// - Precondition: ``writableByteCount(_:)`` allowed them.
    public mutating func didWrite(_ byteCount: Int, on stream: inout WebTransportStream) {
        precondition(byteCount >= 0 && stream.isSending, "a stream that isn't written")
        stream.writtenByteCount &+= UInt64(byteCount)
        writtenByteCount &+= UInt64(byteCount)
        precondition(!hasLimits || writtenByteCount <= writeLimit, "more than the server allows")
    }

    /// Counts bytes read of a stream, without its header: the server may send as many again.
    ///
    /// - Throws: ``WebTransportError`` if it had sent more than ``WebTransportOptions/maximumUnreadByteCount``.
    public mutating func didRead(_ byteCount: Int, on stream: inout WebTransportStream) throws(WebTransportError) {
        precondition(byteCount >= 0, "a negative number of bytes")
        stream.readByteCount &+= UInt64(byteCount)
        if hasLimits { try count(UInt64(byteCount)) }
    }

    private mutating func count(_ byteCount: UInt64) throws(WebTransportError) {
        guard byteCount <= readLimit &- readByteCount else { throw fail(.webTransportFlowControlError) }
        readByteCount &+= byteCount
        // Said when half of it is used up.
        guard state == .open, readLimit &- readByteCount <= readWindow / 2 else { return }
        // (Only a higher one: the same again, as where nothing is allowed, is a violation for the server.)
        let limit = min(readByteCount &+ readWindow, Self.maximumInteger)
        guard limit > readLimit else { return }
        readLimit = limit
        pending.insert(.maxData)
    }

    /// The end of this end's half of a stream was written.
    public mutating func didFinishSending(_ stream: inout WebTransportStream) {
        guard stream.isSending else { return }
        stream.isSending = false
        finishIfOver(stream)
    }

    /// This end's half was reset, by the application or because the server stopped it.
    ///
    /// If the server stops a stream whose end was written, or that was reset with more, it's said again, with the final size there is then.
    ///
    /// - Parameter finalSize: The stream's size as QUIC told the server: what was written and never sent counts for nothing. `nil` if there was nothing to reset any
    ///   more.
    public mutating func didResetSending(_ stream: inout WebTransportStream, finalSize: UInt64?) {
        if let finalSize {
            let header = stream.id.isServerInitiated ? 0 : UInt64(stream.headerByteCount)
            let counted = min(stream.writtenByteCount, finalSize &- min(finalSize, header))
            writtenByteCount &-= stream.writtenByteCount &- counted
            stream.writtenByteCount = counted
        }
        didFinishSending(&stream)
    }

    /// All of a stream was read, to its end.
    public mutating func didFinishReceiving(_ stream: inout WebTransportStream) {
        guard stream.isReceiving else { return }
        stream.isReceiving = false
        finishIfOver(stream)
    }

    /// The server reset its half; or this end stopped it, and the server's final size is known. What wasn't read counts nonetheless.
    ///
    /// - Throws: As ``didRead(_:on:)``.
    public mutating func didReceiveReset(_ stream: inout WebTransportStream, finalSize: UInt64) throws(WebTransportError) {
        guard stream.isReceiving else { return }
        stream.isReceiving = false
        let header = stream.id.isServerInitiated ? UInt64(stream.headerByteCount) : 0
        let size = finalSize &- min(finalSize, header)
        if hasLimits, size > stream.readByteCount { try count(size &- stream.readByteCount) }
        stream.readByteCount = max(size, stream.readByteCount)
        finishIfOver(stream)
    }

    /// A stream of the server's that's over both ways makes room for another.
    private mutating func finishIfOver(_ stream: WebTransportStream) {
        guard hasLimits, state == .open, stream.id.isServerInitiated, !stream.isSending, !stream.isReceiving else { return }
        if stream.id.isBidirectional {
            if Self.finish(&theirs.bidirectional) { pending.insert(.maxStreamsBidirectional) }
        } else if Self.finish(&theirs.unidirectional) { pending.insert(.maxStreamsUnidirectional) }
    }

    /// - Returns: Whether the server should be told a new limit: half of what it may have at once is over.
    private static func finish(_ streams: inout StreamCount) -> Bool {
        streams.finished &+= 1
        guard streams.limit &- streams.finished <= streams.window / 2, streams.limit < maximumStreamCount else { return false }
        streams.limit = min(streams.finished &+ streams.window, maximumStreamCount)
        return true
    }

    // MARK: - Datagrams

    /// How many bytes come before a datagram's payload: what QUIC's largest leaves is the application's.
    public var datagramHeaderByteCount: Int { HTTP3Datagram.headerByteCount(for: id) }

    /// Writes them: the payload follows. Nothing is sent unless the session is open.
    @inline(__always)
    public func writeDatagramHeader(to output: inout OutputRawSpan) { HTTP3Datagram.writeHeader(for: id, to: &output) }

    /// The same at the start of eight bytes.
    ///
    /// - Returns: How many it took.
    public func writeDatagramHeader(into bytes: inout InlineArray<8, UInt8>) -> Int {
        var span = bytes.mutableSpan
        return span.withUnsafeMutableBytes { buffer in
            var output = unsafe OutputRawSpan(buffer: buffer, initializedCount: 0)
            writeDatagramHeader(to: &output)
            return unsafe output.finalize(for: buffer)
        }
    }

    /// Takes a QUIC datagram.
    ///
    /// - Returns: Its payload, where it lies, also after the session's end, which it may have come before; `nil` if there's nothing to do for it: it's not this session's,
    ///   or it was kept, or dropped, because the server hasn't accepted the session yet.
    /// - Throws: H3_DATAGRAM_ERROR, which ends the connection.
    @_lifetime(copy bytes)
    public mutating func receiveDatagram(_ bytes: RawSpan) throws(HTTP3Error) -> RawSpan? {
        var stream = id
        let payload = try HTTP3Datagram.payload(of: bytes, stream: &stream)
        guard stream == id else { return nil }
        if hasOpened { return payload }
        if state == .connecting { hold(payload) }
        return nil
    }

    @inline(never)
    private mutating func hold(_ payload: RawSpan) {
        guard heldDatagramCount < Self.maximumHeldDatagramCount, payload.byteCount <= UInt16.max,
              heldDatagrams.unreadByteCount + payload.byteCount <= Self.maximumHeldDatagramByteCount else { return }
        heldDatagramCount &+= 1
        heldDatagrams.makeRoom(for: payload.byteCount + 2)
        heldDatagrams.fill { output in
            output.append(UInt8(truncatingIfNeeded: payload.byteCount &>> 8))
            output.append(UInt8(truncatingIfNeeded: payload.byteCount))
        }
        heldDatagrams.append(copying: payload)
    }

    /// Whether datagrams that came before the server accepted are still to be read.
    public var hasHeldDatagrams: Bool { hasOpened && heldDatagramCount > 0 }

    /// Reads the oldest datagram that came before the server accepted, once the session is open, or over. Call it until it returns `nil`.
    public mutating func readHeldDatagram<Result>(_ body: (RawSpan) -> Result) -> Result? {
        guard hasHeldDatagrams else { return nil }
        heldDatagramCount &-= 1
        let (result, byteCount) = Self.readFirst(heldDatagrams, body)
        heldDatagrams.consume(byteCount)
        // None comes any more.
        if heldDatagramCount == 0 { heldDatagrams = ByteBuffer(capacity: 0) }
        return result
    }

    /// The memory for datagrams that came before the server accepted, for tests.
    package var heldDatagramCapacity: Int { heldDatagrams.capacity }

    private static func readFirst<Result>(_ held: borrowing ByteBuffer, _ body: (RawSpan) -> Result) -> (Result, byteCount: Int) {
        let bytes = held.unread, end = 2 + (Int(bytes.byte(at: 0)) << 8 | Int(bytes.byte(at: 1)))
        return (body(bytes.extracting(2..<end)), end)
    }
}

extension HTTP3CapsuleType {
    static var closeSession: Self { Self(rawValue: 0x2843) }
    static var drainSession: Self { Self(rawValue: 0x78AE) }
    static var maxData: Self { Self(rawValue: 0x190B_4D3D) }
    static var maxStreamsBidirectional: Self { Self(rawValue: 0x190B_4D3F) }
    static var maxStreamsUnidirectional: Self { Self(rawValue: 0x190B_4D40) }
    static var dataBlocked: Self { Self(rawValue: 0x190B_4D41) }
    static var streamsBlockedBidirectional: Self { Self(rawValue: 0x190B_4D43) }
    static var streamsBlockedUnidirectional: Self { Self(rawValue: 0x190B_4D44) }
    /// Those of WebTransport over HTTP/2, which QUIC's own do without: prohibited here.
    static var maxStreamData: Self { Self(rawValue: 0x190B_4D3E) }
    static var streamDataBlocked: Self { Self(rawValue: 0x190B_4D42) }
}
