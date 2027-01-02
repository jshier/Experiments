internal import Bytes
public import BytesCrypto
public import BytesTLS

// A QUIC version 1 client connection without I/O or a clock (RFC 9000, 9001, 9002): the driver gives it the datagrams it
// receives and the time, and takes the datagrams it has to send.
//
// Out of it, by design: migration and preferred addresses, ECN marks, and acting as a server. The connection's own ID is empty (the socket is what tells it apart), or the one it's
// given (`ConnectionIDs.swift`), for as long as it lasts.
//
// Where bytes live: what's received is decrypted in the driver's datagram and copied once, into its stream's ring, where
// it's read; what's written is copied once into the stream's ring, where it stays until it's acknowledged, and from there
// into each packet it's sent in. A packet costs no allocation either way.

/// What a connection allows and asks for.
public struct QUICConfiguration: Sendable {
    /// The connection ends when nothing arrives for this long, in nanoseconds (or the server's limit, if that's shorter).
    public var idleTimeout: UInt64 = 30_000_000_000
    /// How much of one stream the server may send ahead of its reader: the most memory a stream's received bytes take.
    ///
    /// Twice what a long, fast path holds: while a lost packet is sent again, a round trip's worth waits behind it, and the next round trip's on top. With
    /// 8 MB a server at 200 Mbit/s and 200 ms stood still for a round trip after its first loss.
    public var streamReceiveWindow = 24 << 20
    /// The same for all streams together.
    public var connectionReceiveWindow = 48 << 20
    /// How much of a stream is kept to be sent or sent again: the most ``QUICClientConnection/write(_:to:)`` accepts ahead
    /// of the server's acknowledgements, at first.
    public var streamSendBuffer = 1 << 20
    /// And at most: it doubles with a round trip that ends with all of it sent, which is when a long way holds more than the buffer.
    public var maximumStreamSendBuffer = 16 << 20
    /// The same for all streams together, at first and at most: each may keep as much as is still free. And it may have ``leastStreamSendBuffer`` whatever the others have, so that a small message is never in
    /// the way of large ones.
    public var connectionSendBuffer = 4 << 20
    public var maximumConnectionSendBuffer = 64 << 20
    /// What each stream may have at least: no more than its own limit.
    public static var leastStreamSendBuffer: Int { 16 << 10 }
    /// The streams the server may have open at a time.
    public var serverUnidirectionalStreams = 16
    /// The same for streams that go both ways: HTTP/3 has none, WebTransport may. One is over, and the server may open another, only when both sides have ended it: this
    /// side has to `finish` or `reset` its own, if it never wrote anything too.
    public var serverBidirectionalStreams = 0
    /// A token an earlier connection to the same server got (``QUICClientConnection/takeAddressToken()``), used once: it tells the server that this
    /// address is real, which may spare a round trip.
    public var addressToken: [UInt8] = []
    /// This side's connection ID, for a connection that has its socket in common with others: random, and no other's on that socket. The server then puts it in every packet, 8 bytes, and
    /// ``QUICClientConnection/connectionID(of:)`` says whose a datagram is. `nil`, the default, for none: a connection with a socket of its own needs none.
    public var connectionID: UInt64?
    /// The largest datagram ever sent, 1200 to 65,527 bytes, and so the room ``QUICClientConnection/nextDatagram(into:now:)``
    /// needs. Datagrams start at 1200 bytes; with much to send, larger ones up to this are tried, and used once the server
    /// has acknowledged one (or not, if the server says it takes no more than less). The default is what Ethernet carries; the
    /// loopback interface and jumbo frames take more, up to the system's limit for a datagram (macOS: 9216, `sysctl
    /// net.inet.udp.maxdgram`).
    public var maximumDatagramByteCount: Int {
        get { Int(byteCounts.sent) }
        set { byteCounts.sent = Int32(clamping: newValue) }
    }

    /// The largest datagram the driver's receive buffers take, at least 1200: the server is told.
    public var receiveDatagramByteCount: Int {
        get { Int(byteCounts.received) }
        set { byteCounts.received = Int32(clamping: newValue) }
    }

    /// The largest DATAGRAM frame (RFC 9221) the server may send, its type and length included: 65,535 for any that fits a packet. 0, the default, for none: a
    /// server that sends one then has broken the protocol. (Sending them is the server's to allow: ``QUICClientConnection/maximumDatagramPayload``.)
    public var maximumDatagramFrameByteCount: Int {
        get { Int(byteCounts.frame) }
        set { byteCounts.frame = Int32(clamping: newValue) }
    }

    // (Every connection has them: 4 bytes each, which hold all that's allowed and what isn't.)
    private var byteCounts: (sent: Int32, received: Int32, frame: Int32) = (1452, 2048, 0)
    /// Whether a long stream's server is told of less than ``streamReceiveWindow`` once more only fills the queue before the narrowest place on the path (`ReceiveWindow`), so that what
    /// else comes over the connection doesn't wait there. Each stream has all of its window at first. (Here, where there's room for it.)
    public var windowsFollowPath = false
    /// How many bytes of datagrams wait to be read, at most, and to be sent: when one more comes, the oldest go. Each takes its size rounded up to 8.
    public var datagramReceiveBuffer = 256 << 10
    public var datagramSendBuffer = 256 << 10
    /// How long a datagram may wait to be sent, in nanoseconds: one that's older when the next packet is made is dropped, and counted. 0, the default, for any time.
    public var maximumDatagramAge: UInt64 = 0
    /// Whether streams can be reset but for their first bytes, both ways, and by which drafts' number for it: ``QUICClientConnection/reset(_:code:delivering:)``.
    public var reliableResets: QUICReliableResets = []

    public init() {}
}

/// The transport parameters that say RESET_STREAM_AT is understood (draft-ietf-quic-reliable-stream-reset). The frame is the same with each; a server that offers
/// either is sent it.
public struct QUICReliableResets: OptionSet, Hashable, Sendable {
    public var rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// 0x1D, from the eighth draft on.
    public static var current: Self { Self(rawValue: 1) }
    /// 0x17F7586D2CB571, up to the seventh.
    public static var draft07: Self { Self(rawValue: 2) }
}

/// A QUIC version 1 client connection, without I/O.
///
/// ```swift
/// var connection = QUICClientConnection(TLSClientConfiguration(serverName: name, applicationProtocols: [Array("h3".utf8)]), now: now())
/// while true {
///     while let event = connection.nextEvent() { … }              // Certificate, streams, the end
///     // Open, write, read, consume
///     while case let count = connection.nextDatagram(into: &buffer, now: now()), count > 0 { send(buffer, count) }
///     guard let deadline = connection.nextTimeout else { break }  // Over
///     if poll(until: deadline) {
///         receive every datagram there is; connection.receive(&datagram, now: now())
///     } else {
///         connection.timeout(now: now())
///     }
/// }
/// ```
///
/// Times are nanoseconds on any clock that doesn't go back. No call fails: the first error ends the connection,
/// ``error`` has it, and `.closed` is its last event.
public struct QUICClientConnection: ~Copyable {
    /// (Kilobytes, asked at every step.)
    private let staysInPlace = StaysInPlace()

    enum State {
        case handshaking, established
        /// A CONNECTION_CLOSE is sent, and again for what still arrives.
        case closing
        /// Over: nothing is sent.
        case ended
    }

    // (Flags and other small ones are where a larger one ends within a word: spread out they took 8 bytes each.)
    /// Why the connection ended, once it has.
    public internal(set) var error: QUICConnectionError?
    var state = State.handshaking
    /// Whether the server is there: a packet of its has authenticated, at any level, or a Retry whose tag is right for this
    /// connection. Datagrams that are damaged, or anyone else's, don't count.
    public internal(set) var hasReceivedPacket = false
    /// Whether an ack-eliciting packet was sent since the last one arrived.
    var hasSentSinceReceiving = false
    var hasHandshakeAcknowledgement = false
    /// Whether the server confirmed the handshake.
    public internal(set) var isConfirmed = false
    var hasNewKeys = false
    var hasAskedForDecision = false
    let configuration: QUICConfiguration
    /// Whether the 1-RTT space's send keys are 0-RTT's (EarlyData.swift).
    var isEarly = false
    /// Whether the server took the early data: known once established. If it didn't, everything written is sent again, on the same streams, by the connection itself.
    public internal(set) var isEarlyDataAccepted = false
    /// Whether there are streams the server doesn't allow yet.
    var hasHeldStreams = false
    var wantsStreams = false
    /// Whether the next packet with datagrams and streams' data begins with the data.
    var isStreamsTurn = false
    /// Whether the first datagram waits for a packet with nothing in front of it, which is the next one.
    var isDatagramOwed = false
    /// Whether so much is left to send that larger datagrams are worth looking for.
    var hasMuchToSend = false
    var tls: TLSClientHandshake
    // What waits to be sent, besides ACK and CRYPTO frames and what the queues have. (And `pathResponse`.)
    var isDataLimitPending = false
    var isStreamsLimitPending: InlineArray<2, Bool> = [false, false]
    var isPingPending = false
    var isApplicationClose = false
    var isClosePending = false

    // The packet number spaces by level, as `TLSEncryptionLevel` numbers them: always three. (Not an `InlineArray`: reading
    // one field through a variable index copied all 13 KB of it.)
    var spaces: UniqueArray<PacketSpace>
    var recovery = Recovery(datagramByteCount: QUICPacket.minimumInitialDatagram)
    // The key phases (with the keys, below).
    var receivePhase = false
    var sendPhase = false
    /// Whether the send keys are still the handshake's.
    var hasFirstSendKeys = true
    /// Whether the server's reset tokens have changed since ``takeResetTokens()``. (It has nothing to do with keys: there's room here.)
    var hasNewResetTokens = false
    /// The size of the datagrams sent.
    var pathSize = PathSize()

    // Connection IDs.
    /// The server's ID, as it goes in packets.
    var destination: QUICConnectionID
    /// The one the client made up for its first packet.
    let originalDestination: QUICConnectionID
    /// A Retry's source connection ID, if there was one.
    var retrySource: QUICConnectionID?
    /// The source connection ID of the server's first Initial packet.
    var peerSource: QUICConnectionID?
    /// The IDs the server gave that aren't retired, the one in use among them.
    var peerIDs: [PeerConnectionID] = []
    var destinationSequence: UInt64 = 0
    var retiredBelow: UInt64 = 0
    /// How much of the streams' windows the server is told of.
    var receiveWindow = ReceiveWindow()
    /// Sequence numbers to say are retired.
    var retirePending: [UInt64] = []
    /// A Retry's token, for Initial packets.
    var token: [UInt8] = []
    /// What the server gave for a later connection's Initial packets, the newest.
    var newToken: [UInt8] = []

    // Key updates (1-RTT packets only).
    var nextReceiveKeys = SecretCell<QUICPacketKeys?>(nil)
    var previousReceiveKeys = SecretCell<QUICPacketKeys?>(nil)
    var clientSecret = SecretCell<TLSSecret?>(nil)
    var serverSecret = SecretCell<TLSSecret?>(nil)
    /// When the previous keys go: no packet that's that late counts (RFC 9001, 6.5). `.max` for none.
    var previousKeysDeadline = UInt64.max
    /// The lowest number received, and the first sent, with the current keys.
    var receivePhaseStart: UInt64 = 0
    var sendPhaseStart: UInt64 = 0
    /// Numbers left out on purpose.
    var skips: NumberSkips
    /// Packets that didn't authenticate.
    var forgedCount: UInt64 = 0
    /// The packets a key encrypts before it's updated; the suite's limit less a margin, unless testing.
    package var keyUpdateInterval: UInt64 = 1 << 62

    // The server's parameters.
    package internal(set) var peerParameters = QUICTransportParameters()
    var peerAcknowledgementDelay: UInt64 = 25_000_000
    /// How long the connection lasts with nothing from the server, in nanoseconds: ``QUICConfiguration/idleTimeout``, or the
    /// server's limit, known once established, if that's shorter, but at least three probe timeouts (RFC 9000, 10.1): a lost
    /// packet isn't the end. `.max` for no limit. A ``ping()`` at half of it keeps an idle connection open.
    public var idleTimeout: UInt64 { max(agreedIdleTimeout, 3 &* (recovery.probeTimeout &+ peerAcknowledgementDelay)) }
    /// The shorter of the two sides'.
    var agreedIdleTimeout: UInt64
    var idleDeadline: UInt64
    /// When the last packet arrived or was sent: what a probe timeout with nothing in flight counts from.
    var lastActivity: UInt64

    /// Packets that came before their keys, one after another, and each one's size.
    var deferred: [UInt8] = []
    var deferredSizes: [Int] = []

    // Early data (EarlyData.swift).
    /// The limits the server had when it gave the ticket, if there may be early data, until the handshake is complete.
    var remembered = HeapBlock<QUICTransportParameters>()
    /// How many bytes of streams have gone out in 0-RTT packets, each counted once.
    public var earlyByteCount: Int { isEarly ? Int(sent) : Int(finalEarlyByteCount) }
    var finalEarlyByteCount: UInt32 = 0
    /// The size of the last buffer the driver gave for a packet.
    var bufferByteCount = UInt32.max
    /// The first number after 0-RTT packets': only its acknowledgement says that the server has this side's Finished.
    var firstFullNumber: UInt64 = 0

    // Streams. Each keeps its place while it's open, and leaves it to a later one; `streamIDs` has their IDs, `.max` for a free place.
    var streams = UniqueArray<QUICStream>()
    var streamIDs = UniqueArray<UInt64>()
    var places: StreamIndex
    var freePlaces = UniqueArray<Int>()
    var lastStreamIndex = 0
    var rings = RingPool()
    // The places of streams with something to send, so that nobody looks through them all: for STREAM frames, whose turn it is first; the same, but the
    // connection's limit is in the way; and for a reset, STOP_SENDING, or MAX_STREAM_DATA. A stream is in each once at most.
    var dataQueue = Ring<UInt32>(filler: 0)
    var blockedQueue = Ring<UInt32>(filler: 0)
    var controlQueue = Ring<UInt32>(filler: 0)
    /// The places of those that wait to be told that the connection's buffer has room.
    var starvedQueue = Ring<UInt32>(filler: 0)
    // What the streams keep to be sent or sent again: the bytes ever written and those let go of, how many may be kept, and when that last grew.
    var written = 0
    var released = 0
    var sendBufferLimit: Int
    var sendBufferGrowth = 0
    /// How many bytes must have been let go of until those that wait are looked at again.
    var nextWake = 0
    // Numbers of streams opened and allowed, by direction: bidirectional, unidirectional.
    var opened: InlineArray<2, UInt64> = [0, 0]
    var openLimit: InlineArray<2, UInt64> = [0, 0]
    var peerOpened: InlineArray<2, UInt64> = [0, 0]
    /// Of them, those that wait for the program to take them: ``holdPlace(of:)``.
    var heldPlaces: InlineArray<2, UInt64> = [0, 0]
    var peerClosed: InlineArray<2, UInt64> = [0, 0]
    var peerOpenLimit: InlineArray<2, UInt64>

    // The connection's flow control.
    var sent: UInt64 = 0
    var sendLimit: UInt64 = 0
    var blockedLimit = UInt64.max
    var received: UInt64 = 0
    var consumed: UInt64 = 0
    var receiveLimit: UInt64

    // Datagrams (Datagrams.swift).
    var outgoingDatagrams: DatagramQueue
    var incomingDatagrams: DatagramQueue
    /// The datagrams' bytes in packets they filled.
    var filledByteCount = 0

    var pathResponse: UInt64?
    /// Packets that came once this end had said that it's over. (Here, where there's room for it.)
    var receivedWhileClosing: UInt32 = 0

    // Closing.
    var closeCode: UInt64 = 0
    var closeReason: [UInt8] = []
    var closeDeadline: UInt64 = 0

    var events = Ring(filler: QUICEvent.closed)
    /// (The last: after everything that has keys.)
    private let eraser = DeadStackEraser()

    /// Starts a connection: its first datagram is ready to be taken.
    ///
    /// - Parameters:
    ///   - tls: The server's name and the application protocols to offer. The transport parameters are filled in here.
    ///   - configuration: Limits and sizes.
    ///   - now: The time, in nanoseconds.
    /// - Precondition: At least one application protocol, which QUIC requires; datagram sizes of 1200 to 65,527 bytes.
    public init(_ tls: TLSClientConfiguration, _ configuration: QUICConfiguration = QUICConfiguration(), now: UInt64) {
        var generator = SystemGenerator()
        self.init(tls, configuration, now: now, using: &generator)
    }

    /// Starts a connection whose random values come from `generator`: for tests.
    package init(
        _ tls: TLSClientConfiguration, _ configuration: QUICConfiguration, now: UInt64, using generator: inout some RandomNumberGenerator
    ) {
        precondition(!tls.applicationProtocols.isEmpty, "QUIC needs an application protocol")
        precondition((1200...65527).contains(configuration.maximumDatagramByteCount) && (1200...65527).contains(configuration.receiveDatagramByteCount),
                     "A datagram size QUIC can't use")
        precondition(configuration.streamReceiveWindow > 0 && configuration.connectionReceiveWindow > 0 && configuration.streamSendBuffer > 0,
                     "Windows and buffers hold something")
        precondition((0...65535).contains(configuration.maximumDatagramFrameByteCount), "A DATAGRAM frame is at most 65,535 bytes")
        self.configuration = configuration
        sendBufferLimit = max(0, configuration.connectionSendBuffer)
        outgoingDatagrams = DatagramQueue(byteLimit: configuration.datagramSendBuffer)
        incomingDatagrams = DatagramQueue(byteLimit: configuration.datagramReceiveBuffer)
        // (So that the first limit in the way, or raised, allocates nothing in the middle of a transfer.)
        blockedQueue.reserve()
        controlQueue.reserve()
        var parameters = QUICTransportParameters()
        parameters.initialSourceConnectionID = configuration.connectionID.map { QUICConnectionID($0) } ?? .empty
        parameters.maximumIdleTimeout = configuration.idleTimeout / 1_000_000
        parameters.maximumUDPPayloadSize = UInt64(configuration.receiveDatagramByteCount)
        parameters.initialMaximumData = UInt64(configuration.connectionReceiveWindow)
        parameters.initialMaximumStreamDataBidirectionalLocal = UInt64(configuration.streamReceiveWindow)
        parameters.initialMaximumStreamDataBidirectionalRemote = configuration.serverBidirectionalStreams > 0 ? UInt64(configuration.streamReceiveWindow) : 0
        parameters.initialMaximumStreamDataUnidirectional = UInt64(configuration.streamReceiveWindow)
        parameters.initialMaximumStreamsBidirectional = UInt64(configuration.serverBidirectionalStreams)
        parameters.initialMaximumStreamsUnidirectional = UInt64(configuration.serverUnidirectionalStreams)
        parameters.disablesActiveMigration = true
        parameters.maximumDatagramFrameSize = UInt64(configuration.maximumDatagramFrameByteCount)
        parameters.reliableResets = configuration.reliableResets
        var tls = tls
        tls.quicTransportParameters = parameters.encoded
        self.tls = TLSClientHandshake(tls, using: &generator)

        if configuration.addressToken.count <= Self.maximumTokenByteCount { token = configuration.addressToken }
        originalDestination = QUICConnectionID(random: 8, using: &generator)
        let seed = generator.next()
        skips = NumberSkips(seed: seed)
        // (None of it is ever sent; which numbers are left out says next to nothing of it.)
        places = StreamIndex(seed: seed)
        destination = originalDestination
        spaces = UniqueArray(capacity: 3)
        for _ in 0..<3 {
            spaces.append(PacketSpace())
        }
        peerOpenLimit = [UInt64(configuration.serverBidirectionalStreams), UInt64(configuration.serverUnidirectionalStreams)]
        receiveLimit = UInt64(configuration.connectionReceiveWindow)
        agreedIdleTimeout = configuration.idleTimeout == 0 ? .max : configuration.idleTimeout
        idleDeadline = now &+ min(agreedIdleTimeout, 1 << 62)
        lastActivity = now
        setInitialKeys()
        _ = spaces[0].cryptoOut.append(self.tls.takeOutput(at: .initial).span.bytes)
        startEarlyData()
    }

    mutating func setInitialKeys() {
        let (client, server) = QUICInitialProtection.secrets(connectionID: destination.bytes)
        spaces[0].setKeys(receive: server, send: client)
    }

    // MARK: - The handshake

    /// The server's certificates, DER, its own first: from `.certificateDecision` on.
    public var certificateChain: [[UInt8]] { tls.certificateChain }
    /// The OCSP response the server sent with its certificate, DER, or nil: as `TLSClientHandshake.certificateStatus`.
    public var certificateStatus: [UInt8]? { tls.certificateStatus }

    /// The application protocol the server chose, once established.
    public var applicationProtocol: [UInt8]? { tls.applicationProtocol }

    /// The cipher suite, once the server has chosen it.
    public var cipherSuite: TLSCipherSuite? { tls.cipherSuite }

    /// Whether the handshake is complete and the connection isn't over.
    public var isEstablished: Bool { state == .established }

    /// The next 1-RTT packet's number, the round trip and window, and whether everything written was acknowledged: for tests
    /// and benchmarks.
    package var nextPacketNumber: UInt64 { spaces[2].nextNumber }
    /// The 1-RTT number last left out, `.max` for none, and how many were.
    package var skippedPacketNumber: UInt64 { skips.skipped }
    package var skippedPacketCount: Int { skips.count }
    package var recoveryState: Recovery { recovery }
    /// The streams that aren't over.
    package var openStreamCount: Int { places.count }
    package var path: PathSize { pathSize }
    package var hasDeliveredEverything: Bool { spaces[2].ackElicitingInFlight == 0 && !isStreamDataPending && outgoingDatagrams.isEmpty }

    /// Has the next datagram acknowledge what was taken, however little it is, for a caller that may not come back for long: otherwise one packet's acknowledgement waits
    /// for a while for something to go along with. Over a short path it still does, unless `always`: what comes next there comes soon, and a datagram costs more than it. (Short by
    /// its least round trip: with much on its way the others are long everywhere.)
    ///
    /// - Returns: Whether there's something to acknowledge that way, and so a reason to ask for that datagram now.
    @discardableResult
    public mutating func acknowledgeSoon(always: Bool = false) -> Bool {
        guard spaces[2].unacknowledgedCount > 0, always || recovery.minimum >= Pacer.shortestRoundTrip else { return false }
        spaces[2].acknowledgementDeadline = 0
        return true
    }

    /// The path's round trip in nanoseconds, smoothed (RFC 9002 §5.3); a third of a second before it's known.
    public var roundTrip: UInt64 { recovery.smoothed }

    /// Whether something has been sent that the server should acknowledge, and hasn't.
    public var awaitsAcknowledgement: Bool { spaces[2].ackElicitingInFlight > 0 }
    /// How many times in a row the server had time to acknowledge something, and didn't: 0 again with its next acknowledgement. One is a lost packet; with more, it or the way to it
    /// may be gone, long before ``idleTimeout``.
    public var unansweredProbeCount: Int { recovery.timeoutCount }

    /// Whether the connection isn't over.
    var isLive: Bool { state == .handshaking || state == .established }

    /// Trusts ``certificateChain``, and goes on.
    ///
    /// - Parameter now: The time.
    /// - Precondition: `.certificateDecision` was the last thing the handshake said.
    public mutating func acceptCertificate(now: UInt64) {
        guard state == .handshaking else { return } // It ended meanwhile.
        erasingDeadStack(depth: handshakeStackDepth) { goOn(now: now) }
    }

    private mutating func goOn(now: UInt64) {
        do throws(TLSClientError) {
            try tls.acceptCertificate()
        } catch {
            fail(.tls(error), now: now)
            return
        }
        do throws(QUICConnectionError) { try advanceHandshake(now: now) } catch { fail(error, now: now) }
        receiveDeferred(now: now)
    }

    /// Refuses ``certificateChain``: the connection closes with `alert`.
    ///
    /// - Parameters:
    ///   - alert: Why: `.unknownCA`, `.certificateExpired`, `.badCertificate`, ….
    ///   - now: The time.
    /// - Precondition: `.certificateDecision` was the last thing the handshake said.
    public mutating func rejectCertificate(_ alert: TLSAlert, now: UInt64) {
        guard state == .handshaking else { return }
        tls.rejectCertificate(alert)
        fail(.tls(.failed(TLSFailure(alert, .certificateRefused))), now: now)
    }

    /// Sends what TLS has to say, and takes the keys it has made.
    mutating func advanceHandshake(now: UInt64) throws(QUICConnectionError) {
        let hello = tls.takeOutput(at: .initial)
        if !hello.isEmpty { _ = spaces[0].cryptoOut.append(hello.span.bytes) }
        if isEarly, tls.isEarlyDataRefused { refuseEarlyData() }
        if !spaces[1].hasSendKeys, !spaces[1].isDiscarded,
           let client = tls.secret(.handshake, .client), let server = tls.secret(.handshake, .server) {
            spaces[1].setKeys(receive: server, send: client)
            hasNewKeys = true
        }
        let flight = tls.takeOutput(at: .handshake)
        if !flight.isEmpty { _ = spaces[1].cryptoOut.append(flight.span.bytes) }
        if tls.status == .complete, state == .handshaking { try establish(now: now) }
    }

    /// The handshake is complete: believes the server's parameters, if they hold up, and takes the 1-RTT keys.
    private mutating func establish(now: UInt64) throws(QUICConnectionError) {
        guard let client = tls.secret(.application, .client), let server = tls.secret(.application, .server),
              let encoded = tls.peerTransportParameters else { throw .protocolError(.internalError) }
        let parameters: QUICTransportParameters
        do throws(QUICTransportErrorCode) {
            parameters = try QUICTransportParameters(encoded.span.bytes)
        } catch {
            throw .protocolError(error)
        }
        // RFC 9000, 7.3: the connection IDs the handshake used, authenticated. (They come through as a transport
        // parameter error either way.)
        guard parameters.originalDestinationConnectionID == originalDestination, parameters.initialSourceConnectionID == peerSource,
              parameters.initialSourceConnectionID != nil, parameters.retrySourceConnectionID == retrySource,
              parameters.preferredConnectionID == nil || destination.count > 0 else { throw .protocolError(.transportParameterError) }
        peerParameters = parameters
        peerAcknowledgementDelay = parameters.maximumAcknowledgementDelay &* 1_000_000
        if parameters.maximumIdleTimeout > 0 {
            agreedIdleTimeout = min(agreedIdleTimeout, min(parameters.maximumIdleTimeout, 1 << 40) &* 1_000_000)
        }
        extendIdleDeadline(now: now)
        pathSize.start(maximum: min(configuration.maximumDatagramByteCount, Int(clamping: parameters.maximumUDPPayloadSize)))
        openLimit = [parameters.initialMaximumStreamsBidirectional, parameters.initialMaximumStreamsUnidirectional]
        sendLimit = parameters.initialMaximumData
        try settleEarlyData()
        peerIDs = [PeerConnectionID(sequence: 0, id: destination, resetToken: parameters.statelessResetToken)]
        if let id = parameters.preferredConnectionID {
            peerIDs.append(PeerConnectionID(sequence: 1, id: id, resetToken: parameters.preferredResetToken))
        }
        hasNewResetTokens = true
        clientSecret.value = client
        serverSecret.value = server
        spaces[2].setKeys(receive: server, send: client)
        nextReceiveKeys.value = QUICPacketKeys(secret: server.quicUpdated)
        tls.forgetSecrets()
        keyUpdateInterval = min(keyUpdateInterval, client.suite.quicConfidentialityLimit &- (1 << 16))
        hasNewKeys = true
        state = .established
        events.append(.established)
    }

    // MARK: - Events and the end

    /// What happened, one thing at a time, or nil. Take them all after each call that gives the connection something: a
    /// stream's place is kept until its end was reported.
    public mutating func nextEvent() -> QUICEvent? {
        while let event = events.popFirst() {
            switch event {
            case let .streamReadable(id):
                guard let index = streamIndex(id.rawValue) else { continue }
                lastStreamIndex = index // Whoever takes the event reads the stream next.
                streams[index].isReadableQueued = false
                guard streams[index].receive.readableByteCount > 0 else { continue }
            case let .streamFinished(id), let .streamReset(id, _, _):
                guard let index = streamIndex(id.rawValue) else { continue }
                lastStreamIndex = index
                // Stopped meanwhile: nobody wants to know.
                guard streams[index].receiveState == .finished || streams[index].receiveState == .reset else { continue }
                streams[index].isEndReported = true
                finishReceivingIfDone(index)
            case .certificateDecision, .established, .confirmed, .streamsAvailable, .streamWritable:
                guard isLive else { continue }
            case .streamStopped, .streamDiscarded, .closed: break
            }
            return event
        }
        return nil
    }

    /// Closes the connection with an application error code: the next datagrams say so. Close once what matters has been
    /// acknowledged: what wasn't is lost.
    ///
    /// - Parameters:
    ///   - code: The application protocol's code: HTTP/3's H3_NO_ERROR is 0x100.
    ///   - reason: A few words for the server's log.
    ///   - now: The time.
    public mutating func close(code: UInt64, reason: [UInt8] = [], now: UInt64) {
        guard isLive else { return }
        startClosing(code: min(code, 1 << 62 &- 1), isApplication: true, reason: Array(reason.prefix(256)), error: .closed, now: now)
    }

    /// Ends the connection for an error of its own.
    mutating func fail(_ error: QUICConnectionError, now: UInt64) {
        guard isLive else { return }
        let code: QUICTransportErrorCode = switch error {
        case let .protocolError(code): code
        case let .tls(error): error.alertToSend.map { .crypto($0) } ?? .internalError
        default: .internalError
        }
        startClosing(code: code.rawValue, isApplication: false, reason: [], error: error, now: now)
    }

    private mutating func startClosing(code: UInt64, isApplication: Bool, reason: [UInt8], error: QUICConnectionError, now: UInt64) {
        (closeCode, isApplicationClose, closeReason) = (code, isApplication, reason)
        closeDeadline = now &+ 3 &* (recovery.probeTimeout &+ peerAcknowledgementDelay)
        isClosePending = true
        state = .closing
        self.error = error
        (deferred, deferredSizes) = ([], [])
        forgetReceivingSecrets()
        events.append(.closed)
    }

    /// The connection is over, with nothing to send.
    mutating func end(_ error: QUICConnectionError) {
        if isLive {
            self.error = error
            events.append(.closed)
        }
        forgetReceivingSecrets()
        finish()
    }

    /// There's nothing more to send, either.
    private mutating func finish() {
        for level in 0..<spaces.count {
            spaces[level].releaseContents()
        }
        state = .ended
        // What the last packets sealed with them left: the connection may be kept for a while yet.
        eraseDeadStack()
    }

    mutating func dropPreviousKeys() {
        previousReceiveKeys.clear()
        previousKeysDeadline = .max
    }

    /// Whether anything is there still that only the handshake, or a packet's protection, needs: for tests.
    package var hasKeyMemory: Bool {
        for level in 0..<spaces.count where !spaces[level].isDiscarded { return true }
        return tls.hasMemory
    }

    /// Whether the keys from before the last update are still there, for packets that come late: for tests.
    package var hasPreviousKeys: Bool { previousReceiveKeys.value != nil }

    /// Nothing more is received: what's left to send is that it's over, with the keys there are.
    private mutating func forgetReceivingSecrets() {
        tls.abandon()
        clientSecret.clear()
        serverSecret.clear()
        nextReceiveKeys.clear()
        dropPreviousKeys()
        for level in 0..<spaces.count {
            spaces[level].dropReceiveKeys()
        }
    }

    /// Asks the server for an acknowledgement: something to keep the connection from timing out while it's idle.
    public mutating func ping() {
        isPingPending = true
    }

    // MARK: - Time

    /// While the server sends much, how many bytes of datagrams a driver may let gather in its socket before it takes them: an eighth of what a round trip
    /// brings, for which one acknowledgement goes out. 0 when datagrams are best taken as they come. It's a hint, for a wait of ``burstDelay`` at most:
    /// the server may stop at any byte.
    public var burstByteCount: Int { state == .established ? spaces[2].frequency.burstByteCount : 0 }

    /// The longest a driver should wait for ``burstByteCount`` bytes, in nanoseconds.
    public var burstDelay: UInt64 { min(max(recovery.smoothed / 4, 100_000), Recovery.granularity) }

    mutating func extendIdleDeadline(now: UInt64) {
        idleDeadline = now &+ min(idleTimeout, 1 << 62)
        hasSentSinceReceiving = false
        lastActivity = now
    }

    /// When to call ``timeout(now:)`` if nothing arrives before then; nil once the connection is over. In the past or now
    /// where there's something to do already: ``nextDatagram(into:now:)`` first.
    public var nextTimeout: UInt64? {
        switch state {
        case .ended: return nil
        case .closing: return closeDeadline
        case .handshaking, .established: break
        }
        var time = min(idleDeadline, previousKeysDeadline), lossTime = UInt64.max
        for level in 0..<3 {
            time = min(time, spaces[level].acknowledgementDeadline)
            lossTime = min(lossTime, spaces[level].lossTime)
        }
        // Something waits for its pace.
        if !recovery.pacer.allows, recovery.hasRoom, hasFrames { time = min(time, recovery.pacer.nextTime) }
        if lossTime != .max { return min(time, lossTime) }
        return min(time, probeDeadline().time)
    }

    /// When the next probe timeout is, and in which space (RFC 9002, A.8); `.max` for none.
    private func probeDeadline() -> (time: UInt64, level: Int) {
        let backoff = UInt64(1) &<< UInt64(min(recovery.timeoutCount, 16))
        let duration = recovery.probeTimeout &* backoff
        if spaces[0].ackElicitingInFlight == 0, spaces[1].ackElicitingInFlight == 0, spaces[2].ackElicitingInFlight == 0 || !isConfirmed {
            // Nothing in flight (but data that has no timer until the handshake is confirmed), but until the server knows this address is real it may be waiting for a datagram to be
            // allowed to answer.
            guard !hasHandshakeAcknowledgement, !isConfirmed else { return (.max, 0) }
            return (lastActivity &+ duration, spaces[1].hasSendKeys ? 1 : 0)
        }
        var earliest = (time: UInt64.max, level: 0)
        for level in 0..<3 where spaces[level].ackElicitingInFlight > 0 {
            var delay = duration
            if level == 2 {
                guard isConfirmed else { continue }
                delay &+= peerAcknowledgementDelay &* backoff
            }
            let time = spaces[level].lastAckElicitingTime &+ delay
            if time < earliest.time { earliest = (time, level) }
        }
        return earliest
    }

    /// Does what the time asks for: finds packets lost, probes for lost acknowledgements, ends an idle connection. What it
    /// makes to send, ``nextDatagram(into:now:)`` gives. Calling early does nothing.
    ///
    /// - Parameter now: The time.
    public mutating func timeout(now: UInt64) {
        switch state {
        case .ended: return
        case .closing:
            if now >= closeDeadline { finish() }
            return
        case .handshaking, .established: break
        }
        guard now < idleDeadline else {
            end(.idleTimeout)
            return
        }
        if now >= previousKeysDeadline { dropPreviousKeys() }
        var hasLossTime = false
        for level in 0..<3 where spaces[level].lossTime != .max {
            hasLossTime = true
            if spaces[level].lossTime <= now { detectLoss(level, now: now) }
        }
        guard !hasLossTime else { return }
        let (time, level) = probeDeadline()
        guard time <= now else { return }
        recovery.timeoutCount &+= 1
        // Two packets that want an answer, with what was sent longest ago in them if there's any (RFC 9002, 6.2.4).
        spaces[level].probeCount = spaces[level].ackElicitingInFlight > 0 ? 2 : 1
        repeatOldest(level)
        if level < 2, spaces[1 &- level].hasSendKeys, spaces[1 &- level].ackElicitingInFlight > 0 {
            spaces[1 &- level].probeCount = 1
            repeatOldest(1 &- level)
        }
        // What went along with a lost ClientHello is lost too, or came to a server that couldn't read it yet.
        if isEarly, spaces[2].ackElicitingInFlight > 0 {
            spaces[2].probeCount = 1
            repeatOldest(2)
        }
        lastActivity = now
    }

    /// Sends the contents of the two oldest packets again, without taking them for lost.
    private mutating func repeatOldest(_ level: Int) {
        var count = 0, position = 0
        while position < spaces[level].packets.count, count < 2 {
            let packet = spaces[level].packets[position]
            if packet.isOutstanding, packet.isAckEliciting, !packet.isRepeated {
                spaces[level].packets[position].isRepeated = true
                for index in 0..<Int(packet.frameCount) {
                    frameWasLost(spaces[level].frame(index, of: packet), level)
                }
                count &+= 1
            }
            position &+= 1
        }
    }
}

/// A connection ID the server gave.
package struct PeerConnectionID {
    // (Aligned to 16 bytes, so first: 64 bytes together, not 80.)
    var resetToken: SIMD16<UInt8>?
    var sequence: UInt64
    var id: QUICConnectionID

    init(sequence: UInt64, id: QUICConnectionID, resetToken: SIMD16<UInt8>?) {
        self.resetToken = resetToken
        self.sequence = sequence
        self.id = id
    }
}
