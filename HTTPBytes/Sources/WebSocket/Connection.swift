public import Bytes
public import HTTPBytes

/// One end of a WebSocket connection (RFC 6455), without I/O: bytes received go in and messages come out, messages go in and bytes to send come out. It keeps the
/// protocol's rules, answers pings and the peer's Close, and checks that text is UTF-8; whoever drives it has the socket and the clock.
///
/// ```swift
/// var connection = WebSocketConnection(role: .client)
/// try connection.send(greeting, as: .text)
/// while true {
///     while connection.hasOutput { … }          // send `segment(at:)`s, then `didSend(_:)`, which may add to them
///     if connection.isClosed { break }          // only now: the last to be sent is the Close that answers the peer's, or says what it did wrong
///     receive(into: &buffer)
///     var bytes = buffer.unread
///     do {
///         loop: while true {
///             switch try connection.next(in: &bytes) {
///             case .message(let part): …        // `part.bytes`, where they lie in the buffer
///             case .ping, .pong: break
///             case .close(let code): …
///             case .needsMore: break loop
///             }
///         }
///     } catch { … }                             // the connection is closed, once what it says of it is sent
///     buffer.removeAll()                        // it's all used
/// }
/// ```
///
/// **Receiving.** `next(in:)` takes bytes off the front of those it's given, as many as the event it returns needed, and by ``WebSocketEvent/needsMore`` has
/// used them all: a header cut in two, or a ping's bytes, it keeps itself. So any buffer will do, of any size, and nothing needs to be given twice. A client
/// gives a `RawSpan`. A server gives a `MutableRawSpan`, since what clients send is masked: it's unmasked where it is.
///
/// A message that's whole in the bytes is one event (``WebSocketMessagePart/isWhole``). Of others the parts come as they arrive, and it's the caller who puts them
/// together, if it must. Text is checked as it comes: a part's bytes are UTF-8 so far, with a character at its end that may be cut, and with the last part the
/// message is valid.
///
/// **Sending.** All there is to send waits in one queue of ``segment(at:)``s, for one `sendmsg`: frames whose payload was copied (and masked, by a client, in the
/// same pass), and between them, for a server, payloads that stay where the caller has them (``sendInPlace(byteCount:as:isLast:isCompressed:)``).
///
/// **Errors.** What the peer does wrong ends the connection: a Close frame that says why is queued, and the error thrown, again at each later call. Send what's
/// queued, and close.
///
/// **Closing.** ``close(_:reason:)`` queues a Close frame; messages still come until the peer's arrives. A peer's Close is answered. Once ``isClosed``, and with the
/// output sent, a server closes the connection below, and a client waits for that a moment (§7.1.1). If the connection below ends before, messages may be missing.
///
/// **Memory**: a client's keys (256 bytes, and up to 4 KiB for one that sends much), and the queue, which doubles until it's up to four times the most that waited in it
/// (so that what waits is seldom moved), and stays that large. The first ``sendInPlace(byteCount:as:isLast:isCompressed:)`` takes 256 bytes, and a peer that pings faster
/// than its answers are sent 128. ``releaseMemory()`` gives all of it back. Nothing is allocated for a message once that's there.
public struct WebSocketConnection: ~Copyable, Sendable {
    /// (Hundreds of bytes, asked at every step.)
    private let staysInPlace = StaysInPlace()

    /// What the next byte received is.
    @frozen @usableFromInline
    enum Phase: UInt8, Sendable {
        /// The first of a frame, with no message in progress, and no byte of it here yet, at a client or a server: where a whole message can be.
        case readyClient, readyServer
        /// Of a frame's header.
        case header
        /// Of a message's payload.
        case payload
        /// Of a ping's, a pong's, or a Close's.
        case control
        /// Of no interest: after the peer's Close.
        case closed
        /// The same, after an error.
        case failed
    }

    /// An event's parts, before they become views.
    enum Step {
        case needsMore
        /// Bytes of a message, and how many of the frame's payload came before them.
        case part(Range<Int>, flags: UInt8, offset: Int)
        case ping, pong
        case close(WebSocketCloseCode?)
    }

    // Swift keeps this order, and what's aligned less fits behind what's aligned more: words first, then what ends within one, then four bytes, then single ones. (A
    // server has one of these for every client.)

    /// The bytes that count towards forgiving the next, fewer than 64.
    var forgivingByteCount = 0
    /// Pings sent whose pongs may still come, which are asked for and so not idle.
    var awaitedPongCount = 0
    @export(implementation) let maximumMessageByteCount: Int
    /// What's left of the payload at hand.
    var remaining = 0
    /// How much of its payload has come.
    var payloadOffset = 0
    /// The bytes of the message in progress in all frames so far, the one at hand whole.
    var messageByteCount = 0
    /// How many of ``carried`` there are.
    var carriedCount = 0
    /// How many of ``control`` there are.
    var controlCount = 0
    /// ``awaitedByteCount``.
    @export(implementation) var awaited = 0

    // MARK: Output

    /// What may be sent: anything, a message's next fragment, or nothing.
    enum Sending: UInt8 { case ready, text, binary, closed }
    var keys: MaskingKeys
    /// The connection's own bytes to send.
    var output = ByteBuffer(capacity: 0, compactingBelow: 0)
    /// A ring of ``maximumSpliceCount``, made for the first one.
    var splices = UniqueArray<Splice>()
    /// How many payloads of the caller's may wait at once: a power of two.
    static let maximumSpliceCount = 16
    var firstSplice = 0
    var spliceCount = 0
    /// The bytes of `output` that belong to splices; those after them follow the last payload.
    var splicedOwnByteCount = 0
    /// All splices' payloads.
    var splicedCallerByteCount = 0
    /// Pongs that may wait to be sent, in bytes: each ping is answered up to here, and then only the latest.
    static let largestUnsentPongs = 2048
    /// How many bytes are to be sent up to the end of the last pong in the queue; 0 without one.
    var pongEnd = 0
    /// The bytes of the pongs queued since there was none.
    var unsentPongByteCount = 0
    /// The latest ping's bytes, while there are too many pongs before it: room for any, made for the first.
    var waitingPong = UniqueArray<UInt8>()
    var waitingPongCount = -1

    // MARK: What's smaller than a word, or ends within one

    var text = StreamedUTF8()
    /// The pings and empty fragments to be forgiven: what `next(in:)` looks at before it calls anything.
    @export(implementation) var idleFrames = IdleFrames()
    public let options: WebSocketOptions
    /// The frame's mask; 0 without one.
    var key: UInt32 = 0
    @export(implementation) var phase: Phase
    public let role: WebSocketRole
    /// What the peer did wrong, if it did.
    public internal(set) var failure: WebSocketError?
    /// The message in progress: its first byte's bits as ``WebSocketMessagePart`` has them, `first` until a part of it has been given; 0 without one.
    var message: UInt8 = 0
    /// Whether the frame at hand is its last.
    var isLastFrame = false
    var controlOpcode: UInt8 = 0
    var sending = Sending.ready
    /// A header's bytes that came without the rest.
    var carried = InlineArray<16, UInt8>(repeating: 0)
    /// A control frame's payload.
    var control = InlineArray<128, UInt8>(repeating: 0)

    /// A frame whose payload is the caller's, not wholly sent: the connection's bytes before it, then the payload's.
    ///
    /// (Seen by clients: whoever keeps a connection in a type of their own destroys these.)
    @frozen @usableFromInline
    struct Splice {
        var ownByteCount = 0
        var callerByteCount = 0
    }

    /// A connection that's open: after the handshake (``WebSocketClientHandshake``, ``WebSocketServerHandshake``), or a stream of HTTP/2 or HTTP/3 (RFC 8441, RFC 9220).
    ///
    /// - Parameters:
    ///   - maskingKeys: Fills a span with the keys a client masks with, four bytes each, in place of the system's generator: for tests.
    public init(role: WebSocketRole, options: WebSocketOptions = WebSocketOptions(), maskingKeys: (@Sendable (inout MutableRawSpan) -> Void)? = nil) {
        precondition(options.maximumMessageByteCount >= 0 && options.maximumIdleFrameCount >= 0, "a negative limit")
        self.role = role
        self.options = options
        maximumMessageByteCount = options.maximumMessageByteCount
        phase = role == .client ? .readyClient : .readyServer
        keys = MaskingKeys(source: maskingKeys)
    }

    /// Whether both ends have closed, or the peer did something wrong: once the output is sent, the connection below can go.
    public var isClosed: Bool { phase == .closed || phase == .failed }

    /// Whether the peer closed as it should. A connection below that ends without it was cut.
    public var hasReceivedClose: Bool { phase == .closed }

    /// The bytes of the last ping or pong, or the peer's reason to close, which is UTF-8: at most 125. Look at them when the event comes: the next `next(in:)` may
    /// overwrite them, with part of another control frame even, and without an event yet.
    public var controlPayload: RawSpan {
        @_lifetime(borrow self) get { control.span.bytes.extracting(..<controlCount) }
    }

    /// Whether a message has begun that isn't whole, though nothing of it may have come yet but its first frame's header.
    public var isWithinMessage: Bool { message != 0 && !isClosed }

    /// How much of the frame at hand is still to come: with what's been given of the message, the least it will have.
    public var remainingFrameByteCount: Int { phase == .payload ? remaining : 0 }

    /// With ``WebSocketOptions/keepsFramesWhole``: how many bytes the frame that comes next has, after ``WebSocketEvent/needsMore`` left some; 0 after any other event. If not even its header
    /// is here, it's what the longest header has: the frame may be shorter, so have room for that many, but don't wait for all of them.
    @inlinable
    public var awaitedByteCount: Int { awaited }

    /// Whether the bytes are to be left until more have come: the next frame isn't all here, and there's nothing against it.
    private mutating func awaitsRest(of bytes: RawSpan) -> Bool {
        awaited = 0
        guard options.keepsFramesWhole, phase == .readyClient || phase == .readyServer || phase == .header, carriedCount == 0 else { return false }
        guard let header = Header(bytes) else {
            awaited = role == .server ? 14 : 10
            return true
        }
        // (What `begin(_:)` refuses, it's to refuse now.)
        guard fault(in: header) == nil else { return false }
        let byteCount = header.byteCount &+ Int(header.length)
        guard byteCount > bytes.byteCount else { return false }
        awaited = byteCount
        return true
    }

    // MARK: - Input

    /// The next event in bytes received from a server.
    ///
    /// - Parameter bytes: What's received and not used yet. What the event needed is taken off its front; after ``WebSocketEvent/needsMore``, nothing is left (but see
    ///   ``WebSocketOptions/keepsFramesWhole``).
    /// - Throws: ``WebSocketError``, again at every later call. The Close frame that tells the peer waits to be sent. What's left of the bytes is of no use.
    /// - Precondition: The connection is a client's.
    @inlinable @inline(always) @_lifetime(copy bytes)
    public mutating func next(in bytes: inout RawSpan) throws(WebSocketError) -> WebSocketEvent {
        if phase == .readyClient, let frame = WholeFrame(bytes, isMasked: false, limit: maximumMessageByteCount) {
            // Unsafe: slices that aren't checked. Safe: `WholeFrame` ends within the bytes.
            let payload = unsafe bytes.extracting(unchecked: Range(uncheckedBounds: (frame.start, frame.end)))
            if frame.flags & 1 == 0 || UTF8Span(validating: payload) != nil {
                bytes = unsafe bytes.extracting(unchecked: Range(uncheckedBounds: (frame.end, bytes.byteCount)))
                awaited = 0
                if idleFrames.count != 0 { forgiveIdleFrames(for: payload.byteCount) }
                return .message(WebSocketMessagePart(bytes: payload, flags: frame.flags))
            }
        }
        if bytes.byteCount == 0, phase == .readyClient {
            // As `nextOfAny` would, without the call: a read of one whole message ends here every time.
            awaited = options.keepsFramesWhole ? 10 : 0
            return .needsMore
        }
        return try nextOfAny(in: &bytes)
    }

    /// The next event in bytes received from a client, whose payloads are unmasked where they are.
    ///
    /// - Parameter bytes: What's received and not used yet. What the event needed is taken off its front; after ``WebSocketEvent/needsMore``, nothing is left (but see
    ///   ``WebSocketOptions/keepsFramesWhole``).
    /// - Throws: ``WebSocketError``, again at every later call. The Close frame that tells the peer waits to be sent. What's left of the bytes is of no use.
    /// - Precondition: The connection is a server's.
    @inlinable @inline(always) @_lifetime(copy bytes) @_lifetime(bytes: copy bytes)
    public mutating func next(in bytes: inout MutableRawSpan) throws(WebSocketError) -> WebSocketEvent {
        if phase == .readyServer, let frame = WholeFrame(bytes.bytes, isMasked: true, limit: maximumMessageByteCount) {
            var isASCII = false
            let payload = Self.unmask(&bytes, frame.start, frame.end, key: frame.key, isText: frame.flags & 1 != 0, &isASCII)
            Self.drop(&bytes, frame.end)
            awaited = 0
            if frame.flags & 1 != 0, !isASCII, UTF8Span(validating: payload) == nil { throw fail(.invalidText) }
            if idleFrames.count != 0 { forgiveIdleFrames(for: payload.byteCount) }
            return .message(WebSocketMessagePart(bytes: payload, flags: frame.flags))
        }
        return try nextOfAny(in: &bytes)
    }

    /// Unmasks the bytes from `start` to `end`, and gives them for as long as `bytes` were lent, not only until `bytes` is used again.
    ///
    /// - Parameters:
    ///   - isText: Whether to see if it's ASCII, in the same pass, which is all there is to check of most text.
    ///   - isASCII: Set if `isText`.
    /// - Precondition: The range is in `bytes`; whoever calls this drops it from them before anything else.
    @inlinable @inline(__always) @_lifetime(copy bytes) @_lifetime(bytes: copy bytes)
    static func unmask(_ bytes: inout MutableRawSpan, _ start: Int, _ end: Int, key: UInt32, from offset: Int = 0, isText: Bool, _ isASCII: inout Bool) -> RawSpan {
        var part = bytes._mutatingExtracting(start..<end)
        if isText { isASCII = part.xorFindingASCII(repeating: key, from: offset) } else { part.xor(repeating: key, from: offset) }
        // Unsafe: a view that outlives its access to `bytes`. Safe: nothing else sees these bytes: they're dropped from `bytes`, which has been lent exclusively for the
        // lifetime copied here.
        let address = part.withUnsafeBytes { $0.baseAddress }
        guard let address = unsafe address else { return RawSpan() }
        return unsafe _overrideLifetime(RawSpan(_unsafeStart: address, byteCount: end &- start), copying: bytes)
    }

    @inlinable @inline(__always) @_lifetime(bytes: copy bytes)
    static func drop(_ bytes: inout MutableRawSpan, _ count: Int) {
        bytes = bytes._consumingExtracting(count...)
    }

    /// A message in one frame, all of it here, uncompressed, its length written as it should be, and allowed: what's not is `nextOfAny`'s, whatever it is.
    @frozen @usableFromInline
    struct WholeFrame {
        @usableFromInline let start, end: Int
        @usableFromInline let key: UInt32
        /// ``WebSocketMessagePart/flags``.
        @usableFromInline let flags: UInt8

        @inlinable @inline(__always)
        init?(_ bytes: RawSpan, isMasked: Bool, limit: Int) {
            let bytes = UncheckedRawSpan(bytes), count = bytes.byteCount
            var start = isMasked ? 6 : 2
            guard count >= start else { return nil }
            // Unsafe, all of it: loads that aren't checked. Safe: each is of bytes before `start`, or before `end`, and those have been found to be here.
            let first = unsafe bytes.byte(at: 0)
            guard first &- 0x81 < 2 else { return nil }
            var length = Int(unsafe bytes.byte(at: 1) ^ (isMasked ? 0x80 : 0))
            if length >= 126 {
                guard length == 126, count >= start &+ 2 else { return nil }
                length = Int(unsafe bytes.byte(at: 2)) &<< 8 | Int(unsafe bytes.byte(at: 3))
                guard length >= 126 else { return nil }
                start &+= 2
            }
            let end = start &+ length
            guard end <= count, length <= limit else { return nil }
            self.start = start
            self.end = end
            key = isMasked ? unsafe bytes.fourBytes(at: start &- 4) : 0
            flags = first | WebSocketMessagePart.first
        }
    }

    /// `next(in:)` for whatever isn't one whole message: out of line, so that the loop it's in stays small.
    @usableFromInline @inline(never) @_lifetime(copy bytes)
    mutating func nextOfAny(in bytes: inout RawSpan) throws(WebSocketError) -> WebSocketEvent {
        precondition(role == .client, "what clients send is unmasked in place: give a server a `MutableRawSpan`")
        if awaitsRest(of: bytes) { return .needsMore }
        var used = 0
        let step: Step
        do throws(WebSocketError) { step = try advance(bytes, &used) } catch {
            bytes = RawSpan()
            throw error
        }
        let all = bytes
        bytes = all.extracting(droppingFirst: used)
        guard case let .part(range, flags, _) = step else { return Self.event(step) }
        let part = WebSocketMessagePart(bytes: all.extracting(range), flags: flags)
        do throws(WebSocketError) { try check(part, isASCII: false) } catch {
            bytes = RawSpan()
            throw error
        }
        return .message(part)
    }

    @usableFromInline @inline(never) @_lifetime(copy bytes) @_lifetime(bytes: copy bytes)
    mutating func nextOfAny(in bytes: inout MutableRawSpan) throws(WebSocketError) -> WebSocketEvent {
        if bytes.byteCount == 0, phase == .readyServer {
            // Every read of one whole message ends here. (Not in `next(in:)`, as a client's does: a loop over many messages in one read then takes a third more
            // instructions.)
            awaited = options.keepsFramesWhole ? 14 : 0
            return .needsMore
        }
        precondition(role == .server, "a client changes nothing it receives: give it a `RawSpan`")
        if awaitsRest(of: bytes.bytes) { return .needsMore }
        var used = 0
        do throws(WebSocketError) {
            let step = try advance(bytes.bytes, &used)
            guard case let .part(range, flags, offset) = step else {
                Self.drop(&bytes, used)
                return Self.event(step)
            }
            var isASCII = false
            let part = WebSocketMessagePart(bytes: Self.unmask(&bytes, range.lowerBound, range.upperBound, key: key, from: offset, isText: flags & 1 != 0, &isASCII), flags: flags)
            Self.drop(&bytes, used)
            try check(part, isASCII: isASCII)
            return .message(part)
        } catch {
            Self.drop(&bytes, bytes.byteCount)
            throw error
        }
    }

    @_lifetime(immortal)
    private static func event(_ step: Step) -> WebSocketEvent {
        switch step {
        case .ping: .ping
        case .pong: .pong
        case let .close(code): .close(code)
        case .needsMore, .part: .needsMore
        }
    }

    /// Checks a part's text, unmasked.
    ///
    /// - Parameter isASCII: Whether it's known to be.
    private mutating func check(_ part: WebSocketMessagePart, isASCII: Bool) throws(WebSocketError) {
        forgiveIdleFrames(for: part.bytes.byteCount)
        guard part.kind == .text, !part.isCompressed else { return }
        guard isASCII && text.isComplete || text.isValid(part.bytes), !part.isLast || text.isComplete else { throw fail(.invalidText) }
    }

    /// Ends the connection for what the peer did.
    @usableFromInline @inline(never)
    package mutating func fail(_ error: WebSocketError) -> WebSocketError {
        failure = error
        phase = .failed
        queueClose(error.closeCode, reason: RawSpan())
        return error
    }

    /// Whatever the bytes begin with, wherever they were cut.
    private mutating func advance(_ bytes: RawSpan, _ used: inout Int) throws(WebSocketError) -> Step {
        let count = bytes.byteCount
        while true {
            switch phase {
            case .readyClient, .readyServer, .header:
                guard let header = header(in: bytes, &used) else { return .needsMore }
                do throws(WebSocketError) { try begin(header) } catch { throw fail(error) }
            case .payload:
                let available = Swift.min(remaining, count &- used)
                let endsMessage = isLastFrame && available == remaining
                guard available > 0 || endsMessage else {
                    // An empty fragment, or no byte of it here.
                    guard remaining == 0 else { return .needsMore }
                    phase = .header
                    continue
                }
                let start = used, offset = payloadOffset
                used &+= available
                remaining &-= available
                payloadOffset &+= available
                let flags = message | (endsMessage ? WebSocketMessagePart.last : 0)
                message &= ~WebSocketMessagePart.first
                if endsMessage {
                    message = 0
                    messageByteCount = 0
                    phase = role == .client ? .readyClient : .readyServer
                } else if remaining == 0 {
                    phase = .header
                }
                return .part(start..<used, flags: flags, offset: offset)
            case .control:
                let available = Swift.min(remaining, count &- used)
                if available > 0 {
                    let key = key, start = controlCount
                    var room = control.mutableSpan
                    var roomBytes = room.mutableBytes
                    var target = roomBytes._mutatingExtracting(start..<start &+ available)
                    target.update(copying: bytes.extracting(used..<used &+ available), xoringRepeating: key, from: start)
                    controlCount &+= available
                    used &+= available
                    remaining &-= available
                }
                guard remaining == 0 else { return .needsMore }
                phase = message != 0 ? .header : role == .client ? .readyClient : .readyServer
                do throws(WebSocketError) { return try finishControl() } catch { throw fail(error) }
            case .closed:
                used = count
                return .needsMore
            case .failed:
                throw failure ?? .invalidControlFrame
            }
        }
    }

    /// A frame's header (RFC 6455 §5.2).
    struct Header {
        var first: UInt8
        var isMasked: Bool
        /// As the second byte has it: 126 and 127 for one that follows.
        var shortLength: UInt8
        var length: UInt64
        var key: UInt32
        var byteCount: Int

        /// `nil` if it isn't all there.
        init?(_ bytes: RawSpan) {
            guard bytes.byteCount >= 2 else { return nil }
            first = bytes.byte(at: 0)
            let second = bytes.byte(at: 1)
            isMasked = second & 0x80 != 0
            shortLength = second & 0x7F
            let lengthEnd = shortLength < 126 ? 2 : shortLength == 126 ? 4 : 10
            byteCount = lengthEnd &+ (isMasked ? 4 : 0)
            guard bytes.byteCount >= byteCount else { return nil }
            length = switch shortLength {
            case 126: UInt64(UInt16(bigEndian: bytes.load(fromByteOffset: 2, as: UInt16.self)))
            case 127: UInt64(bigEndian: bytes.load(fromByteOffset: 2, as: UInt64.self))
            default: UInt64(shortLength)
            }
            key = isMasked ? UInt32(littleEndian: bytes.load(fromByteOffset: lengthEnd, as: UInt32.self)) : 0
        }
    }

    /// The next header, from the bytes, or from those kept and as many more as it needs. `nil` if there aren't enough: they're kept.
    private mutating func header(in bytes: RawSpan, _ used: inout Int) -> Header? {
        if carriedCount == 0, let header = Header(bytes.extracting(droppingFirst: used)) {
            used &+= header.byteCount
            return header
        }
        while used < bytes.byteCount {
            phase = .header
            carried[carriedCount] = bytes.byte(at: used)
            carriedCount &+= 1
            used &+= 1
            if let header = Header(carried.span.bytes.extracting(..<carriedCount)) {
                carriedCount = 0
                return header
            }
        }
        return nil
    }

    /// Checks a frame's header against the rules and what came before it, and goes on to its payload.
    private mutating func begin(_ header: Header) throws(WebSocketError) {
        let opcode = header.first & 0x0F, isFinal = header.first & 0x80 != 0, isCompressed = header.first & 0x40 != 0
        if let fault = fault(in: header) { throw fault }
        key = header.key
        payloadOffset = 0
        switch opcode {
        case 0...2:
            if opcode != 0 {
                message = opcode | WebSocketMessagePart.first | (isCompressed ? WebSocketMessagePart.compressed : 0)
                text.reset()
            }
            remaining = Int(header.length)
            messageByteCount &+= remaining
            isLastFrame = isFinal
            if remaining == 0, !isFinal { try countIdleFrame() }
            phase = .payload
        case 8...10:
            if opcode == 10, awaitedPongCount > 0 {
                awaitedPongCount &-= 1
            } else if opcode != 8 {
                try countIdleFrame()
            }
            controlOpcode = opcode
            controlCount = 0
            remaining = Int(header.length)
            phase = .control
        // (Not one `fault(in:)` lets through.)
        default: throw .unknownOpcode
        }
    }

    /// What's wrong with a frame that begins like this where the connection is, if anything.
    private func fault(in header: Header) -> WebSocketError? {
        let opcode = header.first & 0x0F, isCompressed = header.first & 0x40 != 0
        guard header.first & 0x30 == 0 else { return .reservedBits }
        // RFC 7692 §6: on a message's first frame only.
        guard !isCompressed || (options.allowsCompressedMessages && (opcode == 1 || opcode == 2)) else { return .reservedBits }
        guard header.isMasked == (role == .server) else { return header.isMasked ? .maskedFrame : .unmaskedFrame }
        switch header.shortLength {
        case 126: guard header.length >= 126 else { return .invalidLength }
        case 127: guard header.length > 0xFFFF, header.length <= UInt64(Int64.max) else { return .invalidLength }
        default: break
        }
        switch opcode {
        case 0...2:
            guard (opcode == 0) == (message != 0) else { return opcode == 0 ? .unexpectedContinuation : .unfinishedMessage }
            return header.length <= UInt64(maximumMessageByteCount &- messageByteCount) ? nil : .messageTooBig
        case 8...10: return header.first & 0x80 != 0 && header.length <= 125 ? nil : .invalidControlFrame
        default: return .unknownOpcode
        }
    }

    /// Acts on a control frame that's all here.
    private mutating func finishControl() throws(WebSocketError) -> Step {
        switch controlOpcode {
        case 9:
            if options.answersPings { queuePong() }
            return .ping
        case 10:
            return .pong
        default:
            guard controlCount > 0 else {
                phase = .closed
                queueClose(nil, reason: RawSpan())
                return .close(nil)
            }
            guard controlCount >= 2 else { throw .invalidClose }
            let code = WebSocketCloseCode(rawValue: UInt16(control[0]) &<< 8 | UInt16(control[1]))
            guard code.isSendable else { throw .invalidClose }
            // Its words alone.
            controlCount &-= 2
            for index in 0..<controlCount { control[index] = control[index &+ 2] }
            guard UTF8Span(validating: control.span.bytes.extracting(..<controlCount)) != nil else { throw .invalidText }
            phase = .closed
            queueClose(code, reason: RawSpan())
            return .close(code)
        }
    }

    // MARK: - Frames that carry nothing

    private mutating func countIdleFrame() throws(WebSocketError) {
        guard idleFrames.count(upTo: options.maximumIdleFrameCount) else { throw .tooManyIdleFrames }
    }

    /// What `byteCount` bytes sent or received earn back.
    @usableFromInline
    mutating func forgiveIdleFrames(for byteCount: Int) {
        guard idleFrames.count > 0 else { return }
        // (What's left of 64 counts the next time: a conversation in short messages earns as much as one in long ones.)
        let total = forgivingByteCount &+ byteCount
        idleFrames.count &-= total &>> 6
        forgivingByteCount = total & 63
        if idleFrames.count <= 0 {
            idleFrames.count = 0
            forgivingByteCount = 0
        }
    }

    /// Tells the connection what time it is, which it can't see itself: each tenth of a second since the last call earns the peer a frame that carries nothing. Without
    /// it, a connection that only pings would be closed in the end (at ``WebSocketOptions/maximumIdleFrameCount`` pings). As often as it's convenient, once in some minutes
    /// at least: how often makes no difference to what's earned. The first call only sets the clock; a time before the last one's changes nothing.
    public mutating func passTime(to now: ContinuousClock.Instant) { idleFrames.passTime(to: now) }
}
