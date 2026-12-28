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
        /// This side gave up on it, but for its first `reliableSize` bytes.
        case reset
        /// All of it, or its reset with what has to arrive, arrived; or it never sent.
        case done
    }

    package enum ReceiveState: Sendable {
        case open
        /// All of it arrived.
        case finished
        /// The peer gave up on it, but for its first `peerReliableSize` bytes, which weren't all read yet.
        case resetting
        /// The peer gave up on it.
        case reset
        /// This side doesn't want it; its final size, which the connection's flow control needs, isn't known yet.
        case stopped
        /// Read to its end, or its reset was reported; or it never receives.
        case done
    }

    // There are as many as the program and the server like, so they're packed: 8-byte ones first, small ones behind those that end within a word. (`LayoutTests`)

    let id: UInt64

    var send: SendBuffer
    /// The peer's limit.
    var sendLimit: UInt64
    var resetCode: UInt64 = 0
    /// The final size a reset says.
    var resetSize: UInt64 = 0
    /// How much of a stream that was reset still has to arrive. It only gets less.
    var reliableSize: UInt64 = 0
    /// How much any reset leaves to arrive, where the server can be told so.
    var keptSize: UInt64 = 0
    /// The limit last reported as in the way.
    var blockedLimit = UInt64.max

    /// The limit the peer was told.
    var receiveLimit: UInt64
    /// The peer's reset: its code, and how much is given to the reader before it's told.
    var peerResetCode: UInt64 = 0
    var peerReliableSize: UInt64 = 0
    var stopCode: UInt64 = 0
    var receive = ReceiveBuffer()

    var sendState: SendState
    /// Whether the end is to be sent, or sent again.
    var isEndPending = false
    var isEndAcknowledged = false
    /// Whether a reset is to be sent, or sent again.
    var isResetPending = false
    /// Whether the last one, with `reliableSize`, arrived.
    var isResetAcknowledged = false
    /// Whether a write was cut short, and an event is owed when there's room.
    var wantsRoom = false
    var receiveState: ReceiveState

    var finalSize: UInt64?
    var isLimitPending = false
    var isStopPending = false
    var isReadableQueued = false
    /// Whether the event for the end or the reset was taken.
    var isEndReported = false

    /// The queues its place is in: one that's over leaves its entries to the next stream there, which costs a look.
    var queues: Queues = []

    struct Queues: OptionSet, BitwiseCopyable, Sendable {
        let rawValue: UInt8

        /// `dataQueue`, `blockedQueue`, `controlQueue`.
        static var data: Self { Self(rawValue: 1) }
        static var blocked: Self { Self(rawValue: 2) }
        static var control: Self { Self(rawValue: 4) }
        /// `starvedQueue`.
        static var starved: Self { Self(rawValue: 16) }
        /// Not a queue: the stream goes to the front of the first two. The next stream at its place doesn't.
        static var front: Self { Self(rawValue: 8) }
    }

    init(id: UInt64, sends: Bool, receives: Bool, sendLimit: UInt64, receiveLimit: UInt64, bufferLimit: Int) {
        self.id = id
        sendState = sends ? .open : .done
        receiveState = receives ? .open : .done
        send = SendBuffer(limit: bufferLimit)
        self.sendLimit = sendLimit
        self.receiveLimit = receiveLimit
    }

    var isDone: Bool { sendState == .done && receiveState == .done }

    /// Whether bytes written to it are sent, and sent again.
    var sendsData: Bool { sendState == .open || sendState == .finished || sendState == .reset && reliableSize > 0 }

    /// Whether there's something for STREAM frames, whatever the limits say.
    var hasDataToSend: Bool { sendsData && (send.next < send.end || isEndPending || send.hasLost) }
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
    /// There are bytes to read, or more than before. For a stream the server opened it's often the first sign, but not always: one without bytes begins with
    /// ``streamFinished(_:)`` or ``streamReset(_:code:finalSize:)``, and one the server doesn't want anything on with ``streamStopped(_:code:finalSize:)``.
    case streamReadable(QUICStreamID)
    /// Everything up to the stream's end has arrived (there may still be bytes to read).
    case streamFinished(QUICStreamID)
    /// The server gave up sending on the stream, with an application error code: what wasn't read is gone. (Bytes the server wants to arrive nonetheless,
    /// with ``QUICConfiguration/reliableResets``, came before it: this waits until they were read.) The final size is how many bytes the server counts as sent on the
    /// stream, read here or not: a protocol with flow control of its own above QUIC's, as WebTransport's sessions have, counts them too.
    case streamReset(QUICStreamID, code: UInt64, finalSize: UInt64)
    /// The server doesn't want what's sent on the stream, with an application error code: sending on it is over, and it's reset, but for what
    /// ``QUICClientConnection/keepReliable(first:on:)`` keeps. The final size is what ``QUICClientConnection/reset(_:code:)`` would have returned. (It comes for a stream
    /// that was reset here too, if that makes its final size less.)
    case streamStopped(QUICStreamID, code: UInt64, finalSize: UInt64)
    /// A stream this end stopped is over: what still came wasn't kept, and this is how many bytes the server counts as sent on it, for a protocol with flow control of its
    /// own. (Known already, ``QUICClientConnection/stopReceiving(_:code:)`` returns it, and this doesn't come.)
    case streamDiscarded(QUICStreamID, finalSize: UInt64)
    /// There's room again on a stream whose last write was cut short.
    case streamWritable(QUICStreamID)
    /// The server allows more streams, after ``QUICClientConnection/openStream(bidirectional:)`` couldn't open one.
    case streamsAvailable
    /// The connection is over: ``QUICClientConnection/error`` says why. Nothing follows; what had arrived of streams can
    /// still be read.
    case closed

    /// The stream it's about, if it's about one.
    public var stream: QUICStreamID? {
        switch self {
        case let .streamReadable(id), let .streamFinished(id), let .streamReset(id, _, _), let .streamStopped(id, _, _), let .streamDiscarded(id, _),
             let .streamWritable(id): id
        case .certificateDecision, .established, .confirmed, .streamsAvailable, .closed: nil
        }
    }
}
