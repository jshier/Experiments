/// A stream's identifier (RFC 9000, 2.1): its low two bits say who opened it and whether it goes both ways.
public struct QUICStreamID: RawRepresentable, Hashable, Comparable, BitwiseCopyable, Sendable {
    public var rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    /// Whether the server opened it.
    public var isServerInitiated: Bool { rawValue & 1 != 0 }
    /// Whether both sides send on it.
    public var isBidirectional: Bool { rawValue & 2 == 0 }

    public static func <(a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// One stream's state, both directions.
package struct QUICStream: ~Copyable {
    package enum SendState: Sendable {
        case open
        /// Its end is known: nothing more is written.
        case finished
        case reset
        /// All of it, or its reset, arrived; or it never sent.
        case done
    }

    package enum ReceiveState: Sendable {
        case open
        /// All of it arrived.
        case finished
        /// The peer gave up on it.
        case reset
        /// This side doesn't want it; its final size, which the connection's flow control needs, isn't known yet.
        case stopped
        /// Read to its end, or its reset was reported; or it never receives.
        case done
    }

    let id: UInt64

    var sendState: SendState
    var send: SendBuffer
    /// The peer's limit.
    var sendLimit: UInt64
    /// Whether the end is to be sent, or sent again.
    var isEndPending = false
    var isEndAcknowledged = false
    var resetCode: UInt64 = 0
    var resetSize: UInt64 = 0
    var isResetPending = false
    /// The limit last reported as in the way.
    var blockedLimit = UInt64.max
    /// Whether a write was cut short, and an event is owed when there's room.
    var wantsRoom = false

    var receiveState: ReceiveState
    var receive = ReceiveBuffer()
    /// The limit the peer was told.
    var receiveLimit: UInt64
    var isLimitPending = false
    var finalSize: UInt64?
    var stopCode: UInt64 = 0
    var isStopPending = false
    var isReadableQueued = false
    /// Whether the event for the end or the reset was taken.
    var isEndReported = false

    init(id: UInt64, sends: Bool, receives: Bool, sendLimit: UInt64, receiveLimit: UInt64, bufferLimit: Int) {
        self.id = id
        sendState = sends ? .open : .done
        receiveState = receives ? .open : .done
        send = SendBuffer(limit: bufferLimit)
        self.sendLimit = sendLimit
        self.receiveLimit = receiveLimit
    }

    var isDone: Bool { sendState == .done && receiveState == .done }
}

/// What a connection has to say: taken one at a time with ``QUICClientConnection/nextEvent()``.
public enum QUICEvent: Equatable, BitwiseCopyable, Sendable {
    /// The server proved it holds its certificate's key: judge ``QUICClientConnection/certificateChain`` and answer with
    /// ``QUICClientConnection/acceptCertificate(now:)`` or ``QUICClientConnection/rejectCertificate(_:now:)``.
    case certificateDecision
    /// The handshake is complete: streams can be opened.
    case established
    /// The server confirmed the handshake.
    case confirmed
    /// There are bytes to read, or more than before; also the first sign of a stream the server opened.
    case streamReadable(QUICStreamID)
    /// Everything up to the stream's end has arrived (there may still be bytes to read).
    case streamFinished(QUICStreamID)
    /// The server gave up sending on the stream, with an application error code: what wasn't read is gone.
    case streamReset(QUICStreamID, UInt64)
    /// The server doesn't want what's sent on the stream, with an application error code: sending on it is over.
    case streamStopped(QUICStreamID, UInt64)
    /// There's room again on a stream whose last write was cut short.
    case streamWritable(QUICStreamID)
    /// The server allows more streams, after ``QUICClientConnection/openStream(bidirectional:)`` couldn't open one.
    case streamsAvailable
    /// The connection is over: ``QUICClientConnection/error`` says why. Nothing follows; what had arrived of streams can
    /// still be read.
    case closed
}
