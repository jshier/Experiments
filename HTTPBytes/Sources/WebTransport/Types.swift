public import HTTP3
public import HTTPBytes

/// How a client's sessions are made.
public struct WebTransportOptions: Sendable, Hashable {
    /// What the application speaks, the most wanted first (`WT-Available-Protocols`): printable ASCII.
    public var protocols: [String] = []
    /// Whether a server that chooses none of them ends the session. (One that chooses another always does.)
    public var requiresProtocol = false
    /// The limits a server keeps to within a session, beside QUIC's own for the whole connection: how much may come that wasn't read, and how many streams of each kind
    /// may be open at once. With all three 0, there are none, in either direction, whatever the server sends; otherwise they hold if the server gives limits, too, and a
    /// 0 allows nothing. For one session on a connection QUIC's are enough.
    public var maximumUnreadByteCount: UInt64 = 0
    public var maximumBidirectionalStreamCount: UInt64 = 0
    public var maximumUnidirectionalStreamCount: UInt64 = 0

    public init() {}

    var hasLimits: Bool { maximumUnreadByteCount | maximumBidirectionalStreamCount | maximumUnidirectionalStreamCount != 0 }

    /// Has a connection's settings offer what sessions need, in every draft there's a server for. The QUIC connection needs its own: datagrams, reliable resets, and
    /// streams the server may open, both ways and one.
    ///
    /// - Precondition: At most four, or one with limits, are in ``HTTP3ClientOptions/additionalSettings`` already.
    public func prepare(_ options: inout HTTP3ClientOptions) {
        options.receivesDatagrams = true
        options.acceptsWebTransportStreams = true
        options.additionalSettings += [
            HTTP3Setting(.webTransportEnabled, 1), HTTP3Setting(.webTransportEnabledDraft15, 1),
            HTTP3Setting(.webTransportMaxSessions, 1), HTTP3Setting(.webTransportEnabledDraft2, 1),
        ]
        guard hasLimits else { return }
        options.additionalSettings += [
            HTTP3Setting(.webTransportInitialMaxData, min(maximumUnreadByteCount, WebTransportSession.maximumInteger)),
            HTTP3Setting(.webTransportInitialMaxStreamsBidi, min(maximumBidirectionalStreamCount, WebTransportSession.maximumStreamCount)),
            HTTP3Setting(.webTransportInitialMaxStreamsUni, min(maximumUnidirectionalStreamCount, WebTransportSession.maximumStreamCount)),
        ]
    }
}

/// What the server's QUIC transport parameters say, which only the driver sees.
@frozen
public struct WebTransportTransport: Sendable, Hashable {
    /// `max_datagram_frame_size` isn't 0.
    public var takesDatagrams: Bool
    /// `reset_stream_at` is there, and this end offered it.
    public var hasReliableReset: Bool

    @inlinable
    public init(takesDatagrams: Bool, hasReliableReset: Bool) {
        self.takesDatagrams = takesDatagrams
        self.hasReliableReset = hasReliableReset
    }
}

/// Which draft a session speaks: the newest the server has.
@frozen
public enum WebTransportVersion: Sendable, Hashable {
    /// draft-ietf-webtrans-http3-17.
    case draft17
    /// Drafts 15 and 16, which are the same but for their setting.
    case draft15
    /// Those before: `:protocol` is `webtransport`.
    case older
}

/// Why there's no session.
@frozen
public enum WebTransportOpenError: Error, Sendable, Hashable {
    /// The server's settings haven't come: wait for them. (Remembered ones don't count: sessions aren't opened in early data.)
    case noSettings
    /// The server has no WebTransport, or a draft that isn't known here.
    case unsupported
    /// It says it does, but not what a session needs (WT_REQUIREMENTS_NOT_MET): extended CONNECT, datagrams, or, in draft 17, reliable resets.
    case requirementsNotMet
    /// A protocol of ``WebTransportOptions/protocols`` that's empty, or not of printable ASCII.
    case invalidProtocol
    /// The request can't be made.
    case request(HTTP3OpenStreamError)
}

/// A session that can't go on: nothing more is sent or read on its stream.
@frozen
public struct WebTransportError: Error, Sendable, Hashable {
    /// What to reset the session's stream with, and stop it with.
    public let code: HTTP3ErrorCode

    init(_ code: HTTP3ErrorCode) { self.code = code }
}

/// What came on a session's stream.
@frozen
public enum WebTransportEvent: ~Escapable {
    /// The server accepted. Its streams and datagrams that came before are to be asked for: ``WebTransportSession/nextHeldStream()``,
    /// ``WebTransportSession/readHeldDatagram(_:)``.
    case established
    /// It didn't. The response goes on as any does, or can be cancelled; a redirect isn't followed.
    case refused(HTTPStatus)
    /// The server allows more streams than before: of those that go both ways, or of the others.
    case streamsAllowed(bidirectional: Bool)
    /// It allows more bytes.
    case dataAllowed
    /// The server asks to finish: it's still a session as before, but a new one should be opened elsewhere.
    case draining
    /// The server ended it, with its application's code and message, 0 and none by default. The message is valid until the next call.
    case closed(code: UInt32, message: UTF8Span)
    /// Nothing more in these bytes.
    case needsMore
}

/// What becomes of a stream the server opened.
@frozen
public enum WebTransportAcceptance: Sendable, Hashable {
    case accepted(WebTransportStream)
    /// The server hasn't accepted the session yet, as far as is known here: don't read the stream until ``WebTransportSession/nextHeldStream()`` gives it. (QUIC's own
    /// limits bound what gathers in it.)
    case held
    /// Stop it with this code; reset it, too, if it goes both ways.
    case refused(HTTP3ErrorCode)
}

/// One of a session's streams, as the session counts it. The driver keeps it beside the QUIC stream; the session keeps none.
@frozen
public struct WebTransportStream: Sendable, Hashable, BitwiseCopyable {
    public let id: HTTP3StreamID
    /// The stream's first bytes, in the direction it was opened, that say whose it is: a reset must leave them to arrive. 0 for this end's half of the server's streams.
    public let headerByteCount: Int
    /// The application's bytes, each way.
    public internal(set) var writtenByteCount: UInt64 = 0
    public internal(set) var readByteCount: UInt64 = 0
    /// Whether a direction isn't over.
    public internal(set) var isSending: Bool
    public internal(set) var isReceiving: Bool

    init(_ id: HTTP3StreamID, headerByteCount: Int) {
        self.id = id
        self.headerByteCount = headerByteCount
        isSending = id.isBidirectional || !id.isServerInitiated
        isReceiving = id.isBidirectional || id.isServerInitiated
    }
}

public extension HTTP3ErrorCode {
    /// WT_SESSION_GONE: what a session's streams are reset and stopped with when it's over, whoever ended it (draft-ietf-webtrans-http3-17 §6).
    @inlinable static var webTransportSessionGone: Self { Self(rawValue: 0x170D_7B68) }
    /// WT_FLOW_CONTROL_ERROR.
    @inlinable static var webTransportFlowControlError: Self { Self(rawValue: 0x045D_4487) }
    /// WT_ALPN_ERROR.
    @inlinable static var webTransportALPNError: Self { Self(rawValue: 0x0817_B3DD) }
    /// WT_REQUIREMENTS_NOT_MET.
    @inlinable static var webTransportRequirementsNotMet: Self { Self(rawValue: 0x212C_0D48) }

    /// What a stream is reset or stopped with for an application's code (§4.4): codes of HTTP/3's own, but for those of the form 0x1f·n + 0x21, which are reserved.
    init(webTransport code: UInt32) {
        let code = UInt64(code)
        self.init(rawValue: 0x52E4_A40F_A8DB + code + code / 0x1E)
    }

    /// The application's code; `nil` for one of another protocol's, or HTTP/3's, or a reserved one: the stream was reset without any.
    var webTransportCode: UInt32? {
        guard rawValue >= 0x52E4_A40F_A8DB, rawValue <= 0x52E5_AC98_3162, (rawValue - 0x21) % 0x1F != 0 else { return nil }
        let shifted = rawValue - 0x52E4_A40F_A8DB
        return UInt32(shifted - shifted / 0x1F)
    }
}
