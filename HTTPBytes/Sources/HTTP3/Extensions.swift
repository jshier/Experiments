public import Bytes
import HTTPBytes

// What protocols over HTTP/3 need of a connection: settings of their own, datagrams' framing (RFC 9297), and WebTransport's streams.

/// A setting to send beside a client's own (``HTTP3ClientOptions/additionalSettings``).
@frozen
public struct HTTP3Setting: Sendable, Hashable {
    public var id: HTTP3SettingID
    public var value: UInt64

    @inlinable
    public init(_ id: HTTP3SettingID, _ value: UInt64) {
        self.id = id
        self.value = value
    }
}

public extension HTTP3SettingID {
    /// SETTINGS_WT_ENABLED (draft-ietf-webtrans-http3-17 §9.2).
    @inlinable static var webTransportEnabled: Self { Self(rawValue: 0x20B8_933B) }
    /// SETTINGS_WT_ENABLED as drafts 15 and 16 had it.
    @inlinable static var webTransportEnabledDraft15: Self { Self(rawValue: 0x2C7C_F000) }
    /// SETTINGS_WEBTRANSPORT_MAX_SESSIONS, drafts 7 to 12.
    @inlinable static var webTransportMaxSessions: Self { Self(rawValue: 0xC671_706A) }
    /// SETTINGS_ENABLE_WEBTRANSPORT, draft 2: what browsers and most servers began with.
    @inlinable static var webTransportEnabledDraft2: Self { Self(rawValue: 0x2B60_3742) }
    /// SETTINGS_WT_INITIAL_MAX_DATA.
    @inlinable static var webTransportInitialMaxData: Self { Self(rawValue: 0x2B61) }
    /// SETTINGS_WT_INITIAL_MAX_STREAMS_UNI.
    @inlinable static var webTransportInitialMaxStreamsUni: Self { Self(rawValue: 0x2B64) }
    /// SETTINGS_WT_INITIAL_MAX_STREAMS_BIDI.
    @inlinable static var webTransportInitialMaxStreamsBidi: Self { Self(rawValue: 0x2B65) }
}

/// What a server's settings say of WebTransport, by the drafts there have been. Nothing here is remembered for early data.
@frozen
public struct HTTP3WebTransportSettings: Sendable, Hashable {
    /// Draft 17's SETTINGS_WT_ENABLED.
    public var enabled: UInt64 = 0
    /// Drafts 15's and 16's.
    public var enabledDraft15: UInt64 = 0
    /// Drafts 7 to 12: the sessions allowed at once.
    public var maxSessions: UInt64 = 0
    /// Draft 2's.
    public var enabledDraft2: UInt64 = 0
    /// A session's first limits, 0 without: flow control within sessions is on only if both ends send some.
    public var initialMaxData: UInt64 = 0
    public var initialMaxStreamsUni: UInt64 = 0
    public var initialMaxStreamsBidi: UInt64 = 0

    @inlinable
    public init() {}

    /// Whether any draft's setting allows sessions.
    @inlinable public var isSupported: Bool { enabled | enabledDraft15 | maxSessions | enabledDraft2 != 0 }

    /// Takes a setting that's one of WebTransport's; the others aren't.
    ///
    /// - Returns: Which bit stands for it, to notice a second.
    @inlinable
    mutating func take(_ id: HTTP3SettingID, _ value: UInt64) -> UInt8? {
        switch id {
        case .webTransportEnabled: enabled = value; return 1
        case .webTransportEnabledDraft15: enabledDraft15 = value; return 2
        case .webTransportMaxSessions: maxSessions = value; return 4
        case .webTransportEnabledDraft2: enabledDraft2 = value; return 8
        case .webTransportInitialMaxData: initialMaxData = value; return 16
        case .webTransportInitialMaxStreamsUni: initialMaxStreamsUni = value; return 32
        case .webTransportInitialMaxStreamsBidi: initialMaxStreamsBidi = value; return 64
        default: return nil
        }
    }
}

/// A stream the server opened for a WebTransport session.
@frozen
public struct HTTP3WebTransportStream: Sendable, Hashable {
    public let id: HTTP3StreamID
    /// The session's CONNECT stream. Nobody has looked whether there's one.
    public let session: HTTP3StreamID
    /// How many of the stream's bytes said whose it is, as they came: the session's own are those after them.
    public let headerByteCount: Int
    /// What the server stopped this end's sending with, if it did already (``HTTP3ClientConnection/didStopSending(_:code:)``).
    public let stopCode: HTTP3ErrorCode?

    @inlinable
    public init(id: HTTP3StreamID, session: HTTP3StreamID, headerByteCount: Int, stopCode: HTTP3ErrorCode? = nil) {
        self.id = id
        self.session = session
        self.headerByteCount = headerByteCount
        self.stopCode = stopCode
    }
}

/// How an HTTP datagram lies in a QUIC DATAGRAM frame (RFC 9297 §2.1): the request stream's identifier over 4, then the payload.
public enum HTTP3Datagram {
    /// The most bytes before the payload.
    public static let maximumHeaderByteCount = 8

    /// The stream and the payload of a datagram received.
    ///
    /// - Throws: H3_DATAGRAM_ERROR, a connection error, for one without a whole identifier, or with one no stream can have.
    @inlinable @inline(__always)
    @_lifetime(copy bytes)
    public static func payload(of bytes: RawSpan, stream: inout HTTP3StreamID) throws(HTTP3Error) -> RawSpan {
        // An identifier of one byte is a connection's first 64 requests.
        if bytes.byteCount > 0, case let first = bytes.byte(at: 0), first < 0x40 {
            stream = HTTP3StreamID(UInt64(first) &<< 2)
            return bytes.extracting(droppingFirst: 1)
        }
        var reader = BigEndianBytesReader(bytes)
        guard let quarter = try? reader.read(.quic), quarter < 1 &<< 60 else { throw .connection(.datagramError) }
        stream = HTTP3StreamID(quarter &<< 2)
        return bytes.extracting(droppingFirst: reader.byteOffset)
    }

    /// How many bytes come before the payload of a datagram for `stream`.
    @inlinable @inline(__always)
    public static func headerByteCount(for stream: HTTP3StreamID) -> Int {
        let quarter = stream.rawValue &>> 2
        return quarter < 0x40 ? 1 : quarter < 0x4000 ? 2 : quarter < 0x4000_0000 ? 4 : 8
    }

    /// Writes them.
    @inlinable @inline(__always)
    public static func writeHeader(for stream: HTTP3StreamID, to output: inout OutputRawSpan) {
        let quarter = stream.rawValue &>> 2
        if quarter < 0x40 { return output.append(UInt8(truncatingIfNeeded: quarter)) }
        let byteCount = headerByteCount(for: stream)
        // The length's two bits, then the integer, from the last byte's place.
        let word = quarter | UInt64(byteCount == 2 ? 1 : byteCount == 4 ? 2 : 3) &<< UInt64(8 &* byteCount &- 2)
        for index in 0..<byteCount { output.append(UInt8(truncatingIfNeeded: word &>> UInt64(8 &* (byteCount &- 1 &- index)))) }
    }
}

// MARK: - Capsules

/// A capsule's type (RFC 9297 §3.2).
@frozen
public struct HTTP3CapsuleType: Sendable, Hashable, RawRepresentable {
    public let rawValue: UInt64
    @inlinable public init(rawValue: UInt64) { self.rawValue = rawValue }

    /// DATAGRAM (RFC 9297 §3.5).
    @inlinable public static var datagram: Self { Self(rawValue: 0) }
}

/// Why capsules can't be read.
@frozen
public enum HTTP3CapsuleError: Error, Sendable, Hashable {
    /// One of a type that's wanted, longer than the reader's client allows.
    case tooLong(HTTP3CapsuleType)

    /// What to reset the stream with. "When a receiver encounters an error processing the Capsule Protocol, the receiver MUST treat it as if it had received a
    /// malformed or incomplete HTTP message" (RFC 9297 §3.3), which is H3_MESSAGE_ERROR (RFC 9114 §4.1.2).
    @inlinable public var code: HTTP3ErrorCode { .messageError }
}

/// What ``HTTP3CapsuleReader/next(in:consumed:maximumByteCount:)`` found.
@frozen
public enum HTTP3CapsuleEvent: ~Escapable {
    /// A whole capsule, its value valid until the next call.
    case capsule(HTTP3CapsuleType, RawSpan)
    /// Nothing more in these bytes.
    case needsMore
}

/// Reads capsules (RFC 9297 §3) from a stream's data, however it's cut. One that's whole in the bytes given is shown where it lies; one that's cut is gathered; one
/// that nobody wants is skipped, whatever its length, and never kept.
public struct HTTP3CapsuleReader: ~Copyable {
    private var header = HTTP3PartialHeader()
    /// The capsule at hand: `nil` between two.
    private var type: HTTP3CapsuleType?
    private var isWanted = false
    private var remaining: UInt64 = 0
    /// What came of one that's cut.
    private var gathered = ByteBuffer(capacity: 0)
    /// Whether `gathered` was given out.
    private var isGiven = false
    /// Where the next capsule begins isn't known after an error.
    private var failure: HTTP3CapsuleError?

    public init() {}

    /// Whether the bytes so far end where a capsule does. A stream that ends elsewhere is malformed.
    public var isBetweenCapsules: Bool { type == nil && header.count == 0 && failure == nil }

    /// The next capsule in `bytes`. What's done with is taken from them: call it until it gives ``HTTP3CapsuleEvent/needsMore``, which takes all there are.
    ///
    /// - Parameter maximumByteCount: The longest value of a type that's wanted; `nil` for a type to skip.
    /// - Throws: ``HTTP3CapsuleError``, by a capsule's length alone, before any of it is kept; and again at every later call.
    @_lifetime(copy bytes, &self)
    public mutating func next(in bytes: inout RawSpan, maximumByteCount: (HTTP3CapsuleType) -> Int?) throws(HTTP3CapsuleError) -> HTTP3CapsuleEvent {
        let given = bytes
        var consumed = 0
        let event = try next(in: given, consumed: &consumed, maximumByteCount: maximumByteCount)
        bytes = given.extracting(droppingFirst: consumed)
        return event
    }

    /// The next capsule in `bytes`, for whoever keeps count of them. Call it until it gives ``HTTP3CapsuleEvent/needsMore``, each time with the bytes past those consumed.
    ///
    /// - Parameters:
    ///   - consumed: Set to how many bytes are done with, once the event has been used. Also for ``HTTP3CapsuleEvent/needsMore``, which takes all of them.
    ///   - maximumByteCount: The longest value of a type that's wanted; `nil` for a type to skip.
    /// - Throws: ``HTTP3CapsuleError``, by a capsule's length alone, before any of it is kept; and again at every later call.
    @_lifetime(copy bytes, &self)
    public mutating func next(in bytes: RawSpan, consumed: inout Int, maximumByteCount: (HTTP3CapsuleType) -> Int?) throws(HTTP3CapsuleError) -> HTTP3CapsuleEvent {
        consumed = 0
        if let failure { throw failure }
        if isGiven {
            isGiven = false
            gathered.removeAll()
        }
        while true {
            guard let type else {
                guard let (type, length) = header.take(2, from: bytes, &consumed) else { return .needsMore }
                let capsule = HTTP3CapsuleType(rawValue: type)
                let maximum = maximumByteCount(capsule)
                if let maximum, length > UInt64(maximum) {
                    failure = .tooLong(capsule)
                    throw .tooLong(capsule)
                }
                self.type = capsule
                isWanted = maximum != nil
                remaining = length
                continue
            }
            let available = bytes.byteCount &- consumed
            let count = Int(truncatingIfNeeded: Swift.min(remaining, UInt64(available))), start = consumed
            consumed &+= count
            remaining &-= UInt64(count)
            guard isWanted else {
                guard remaining == 0 else { return .needsMore }
                self.type = nil
                continue
            }
            if remaining == 0, gathered.isEmpty {
                self.type = nil
                return .capsule(type, bytes.extracting(start..<consumed))
            }
            gathered.makeRoom(for: count)
            gathered.append(copying: bytes.extracting(start..<consumed))
            guard remaining == 0 else { return .needsMore }
            self.type = nil
            isGiven = true
            return .capsule(type, gathered.unread)
        }
    }

    /// Writes a capsule's type and its value's length.
    ///
    /// - Throws: ``BytesError`` if there's no room, or for an integer past 2⁶² − 1.
    @inlinable
    public static func writeHeader(_ type: HTTP3CapsuleType, byteCount: Int, to writer: inout BigEndianBytesWriter) throws(BytesError) {
        try writer.write(type.rawValue, as: .quic)
        try writer.write(UInt64(byteCount), as: .quic)
    }
}
