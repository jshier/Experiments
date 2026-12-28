import Bytes

/// Which end of a connection this is (RFC 6455 §5.1: a client masks what it sends, a server doesn't).
@frozen
public enum WebSocketRole: UInt8, Sendable, Hashable {
    case client, server
}

/// What a message is (RFC 6455 §5.6). The raw value is its opcode.
@frozen
public enum WebSocketMessageKind: UInt8, Sendable, Hashable {
    /// UTF-8 text.
    case text = 1
    /// Any bytes.
    case binary = 2
}

/// Why a connection closes (RFC 6455 §7.4).
@frozen
public struct WebSocketCloseCode: RawRepresentable, Sendable, Hashable {
    public let rawValue: UInt16

    @inlinable
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    /// 1000: done.
    @inlinable public static var normal: Self { Self(rawValue: 1000) }
    /// 1001: a server going down, a page left.
    @inlinable public static var goingAway: Self { Self(rawValue: 1001) }
    /// 1002: the peer broke the protocol.
    @inlinable public static var protocolError: Self { Self(rawValue: 1002) }
    /// 1003: a kind of message this end can't take.
    @inlinable public static var unsupportedData: Self { Self(rawValue: 1003) }
    /// 1007: a message that isn't what it says, such as text that isn't UTF-8.
    @inlinable public static var invalidPayload: Self { Self(rawValue: 1007) }
    /// 1008: something else this end won't have.
    @inlinable public static var policyViolation: Self { Self(rawValue: 1008) }
    /// 1009: a message too big.
    @inlinable public static var messageTooBig: Self { Self(rawValue: 1009) }
    /// 1010: a client that needs an extension the server didn't agree to.
    @inlinable public static var extensionRequired: Self { Self(rawValue: 1010) }
    /// 1011: a server that failed.
    @inlinable public static var internalError: Self { Self(rawValue: 1011) }
    /// 1013: a server that has too much to do, or no memory, for now.
    @inlinable public static var tryAgainLater: Self { Self(rawValue: 1013) }

    /// Whether a Close frame may have it: defined for one (1000–1003, 1007–1011, and IANA's 1012–1014), or a library's or an
    /// application's (3000–4999). 1005, 1006, and 1015 stand for frames that never came (§7.4.1).
    @inlinable
    public var isSendable: Bool {
        switch rawValue {
        case 1000...1003, 1007...1014, 3000...4999: true
        default: false
        }
    }
}

/// What a peer did wrong. The connection is over: a Close frame with ``closeCode`` waits to be sent.
public enum WebSocketError: Error, Sendable, Hashable {
    /// A reserved bit, without an extension that gives it a meaning, or on a frame that can't have it (§5.2).
    case reservedBits
    /// An opcode nobody defined (§5.2).
    case unknownOpcode
    /// A length not written in as few bytes as it could be, or one of 2^63 and up (§5.2).
    case invalidLength
    /// A client's frame without a mask (§5.1).
    case unmaskedFrame
    /// A server's frame with one (§5.1).
    case maskedFrame
    /// A ping, pong, or Close in fragments, or with more than 125 bytes (§5.5).
    case invalidControlFrame
    /// A continuation of no message (§5.4).
    case unexpectedContinuation
    /// A new message before the last one ended (§5.4).
    case unfinishedMessage
    /// A Close frame with half a code, or one no frame may have (§5.5.1, §7.4).
    case invalidClose
    /// Text, or a reason to close, that isn't UTF-8 (§8.1).
    case invalidText
    /// A message larger than ``WebSocketOptions/maximumMessageByteCount``.
    case messageTooBig
    /// More frames that carry nothing than ``WebSocketOptions/maximumIdleFrameCount``.
    case tooManyIdleFrames
    /// A compressed message that can't be opened (RFC 7692).
    case invalidCompression

    /// What the peer is told.
    public var closeCode: WebSocketCloseCode {
        switch self {
        case .invalidText, .invalidCompression: .invalidPayload
        case .messageTooBig: .messageTooBig
        case .tooManyIdleFrames: .policyViolation
        default: .protocolError
        }
    }
}

/// Why nothing was sent.
public enum WebSocketSendError: Error, Sendable, Hashable {
    /// A Close frame was sent, or the connection failed: nothing may follow (RFC 6455 §5.5.1).
    case closing
    /// A message in fragments isn't finished: no other may begin (§5.4).
    case unfinishedMessage
}

/// What a ``WebSocketConnection`` accepts of its peer.
public struct WebSocketOptions: Sendable, Hashable {
    /// The most bytes in one message, whole or in fragments: what's sent, before any extension makes more of it. Checked when a frame's header has come, before
    /// its payload.
    public var maximumMessageByteCount = 16 << 20
    /// How many frames that carry nothing (pings, pongs, empty fragments) may come: each byte's work for the peer costs this end more. (Pongs that answer pings of this end aren't counted.) What's sent and
    /// received earns them back, one for 64 bytes, and so does time (``WebSocketConnection/passTime(to:)``).
    ///
    /// An empty message isn't one of them, though it may be (RFC 6455 §5.6 allows it, and applications use it to say they're there): it's a message the application
    /// gets, like one of a single byte, which a peer would send instead if only the empty ones were counted. How many messages are too many is the application's to say.
    public var maximumIdleFrameCount = 1_000
    /// Whether pings are answered. (If not, answer them with ``WebSocketConnection/answerPing()``.)
    public var answersPings = true
    /// Whether an extension was agreed that compresses messages (RFC 7692), so that a message may come with RSV1 set:
    /// ``WebSocketMessagePart/isCompressed``. Its text isn't checked here, since it isn't text yet.
    public var allowsCompressedMessages = false
    /// Whether a frame that isn't all here is left in the bytes given: ``WebSocketEvent/needsMore`` then comes with bytes left, to be given again with more after them,
    /// ``WebSocketConnection/awaitedByteCount`` in all. So a message in one frame is always whole, whatever its size, where it was received, and nobody has to put it
    /// together. It needs a buffer as large as the largest message.
    public var keepsFramesWhole = false

    public init() {}
}

/// Bytes of a message, where they lie in the bytes received.
@frozen
public struct WebSocketMessagePart: ~Escapable {
    /// The bytes. None, for the end of a message whose last frame is empty, or for an empty message.
    public let bytes: RawSpan
    /// The kind, and the three below, as they come from the frame's first byte: the opcode's two bits, ``first``, ``last``, ``compressed``.
    @export(implementation) let flags: UInt8

    @export(implementation) static var first: UInt8 { 0x20 }
    @export(implementation) static var compressed: UInt8 { 0x40 }
    @export(implementation) static var last: UInt8 { 0x80 }

    @inlinable @inline(__always) @_lifetime(copy bytes)
    init(bytes: RawSpan, flags: UInt8) {
        self.bytes = bytes
        self.flags = flags
    }

    /// What the message is.
    @inlinable public var kind: WebSocketMessageKind { flags & 1 != 0 ? .text : .binary }
    /// Whether the message begins here.
    @inlinable public var isFirst: Bool { flags & Self.first != 0 }
    /// Whether it ends here.
    @inlinable public var isLast: Bool { flags & Self.last != 0 }
    /// Whether that's all of it: the usual case, for messages smaller than the buffer they're received in.
    @inlinable public var isWhole: Bool { flags & (Self.first | Self.last) == Self.first | Self.last }
    /// Whether the message is compressed (RSV1; RFC 7692 §6): these bytes are of what it was compressed to, and unchecked.
    @inlinable public var isCompressed: Bool { flags & Self.compressed != 0 }
}

/// What ``WebSocketConnection/next(in:)`` found.
@frozen
public enum WebSocketEvent: ~Escapable {
    /// A message, or some of one.
    case message(WebSocketMessagePart)
    /// A ping, whose bytes are ``WebSocketConnection/controlPayload``. It's answered already, unless ``WebSocketOptions/answersPings`` is off.
    case ping
    /// A pong, whose bytes are ``WebSocketConnection/controlPayload``.
    case pong
    /// The peer closes, for this reason, if it gave one (its words are ``WebSocketConnection/controlPayload``). It's answered already. Nothing comes after it.
    case close(WebSocketCloseCode?)
    /// All bytes are used up: receive more.
    case needsMore
}

/// Bytes to send: the connection's own, then some of the caller's.
public struct WebSocketOutputSegment: ~Escapable {
    /// The connection's bytes: headers, copied payloads.
    public let bytes: RawSpan
    /// How many of the caller's bytes follow: the next of those framed with ``WebSocketConnection/sendInPlace(byteCount:as:isLast:isCompressed:)``.
    public let callerByteCount: Int

    @_lifetime(copy bytes)
    init(bytes: RawSpan, callerByteCount: Int) {
        self.bytes = bytes
        self.callerByteCount = callerByteCount
    }
}
