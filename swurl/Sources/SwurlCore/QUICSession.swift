internal import Bytes
internal import BytesQUIC
internal import BytesSockets
internal import BytesTLS
internal import Darwin

/// A QUIC connection on a UDP socket: datagrams in and out, and the time.
///
/// The socket is connected, so that the kernel drops datagrams from anyone else and tells of a port nobody listens on.
@safe
final class QUICSession {
    let descriptor: Int32
    var quic: QUICClientConnection
    private var incoming: DatagramBatch
    private var outgoing: DatagramBatch
    /// Datagrams the socket had no room for are in `outgoing`.
    private var isUnsent = false
    /// How many datagrams the last look at the socket found.
    private var lastTaken = 0
    /// A kqueue to wait for many datagrams with, once there was a reason to; or -1.
    private var gathering = SocketGathering()
    /// Whether the last such wait ended with nothing there: the server has stopped, and the next datagram is waited for as usual.
    private var hasPaused = false
    private var isGathered = false
    /// The socket's error, which the system tells once: kept until everything that came before it is used.
    private var refusal: SocketFailure?
    /// When a datagram last came, or a ping was last sent for want of one.
    private var lastSign: UInt64
    /// When the server was first known to be there.
    private(set) var firstHeard: UInt64?
    /// Whether the socket had an error, or was shut down.
    private var hasFailed = false
    /// Whether it ended because this end was done with it, or the server, after a whole handshake.
    private var hasEndedWell = false
    /// Whether this end has said that it's done, by the protocol above: then the server may be the one to close the connection, with whatever code.
    var isLeaving = false
    /// Whether the socket is as good as a new one: it did nothing wrong, and the server was told of the end.
    var leavesSocket: Bool { hasEndedWell && !hasFailed && refusal == nil && !isUnsent }
    var roundTrip: UInt64 { quic.roundTrip }
    /// Where the server's tickets and tokens go.
    let sessionKeeper: SessionKeeper?
    /// Whether the last step found nothing to do. If it did, there may be an answer to send, or an error the socket tells only once: no `poll`
    /// would wake for either.
    private(set) var isQuiet = false

    /// Whether the socket was found empty within the last millisecond, right after a datagram.
    var isUpToDate: Bool { incoming.isDrained && refusal == nil && now() &- lastSign < 1_000_000 }

    /// Datagrams taken in one go before what they bring is looked at and answered, and written before they're sent.
    private static let batchCount = 64
    /// The bytes of a batch written before it's sent: what a socket's buffer on the other side surely holds.
    private static let outgoingByteCount = 128 << 10
    /// The most macOS sends in one unless told otherwise (`net.inet.udp.maxdgram`).
    private static let loopbackDatagramByteCount = 9216
    /// Bytes fewer than which are taken as they come.
    private static let smallestBurst = 16 << 10
    /// So few in one go that the next ones aren't there yet.
    private static let fewDatagrams = 4
    /// However soon the server says it gives up.
    private static let shortestPingInterval: UInt64 = 200_000_000
    /// What the kernel holds for a reader that's busy: a round trip's worth of a fast transfer.
    private static let socketBufferByteCount: Int32 = 4 << 20

    /// H3_NO_ERROR.
    private static let noError: UInt64 = 0x100

    /// - Parameter descriptor: A socket ``open(_:)`` made, which stays the caller's to close.
    /// - Parameter isLoopback: Whether it leads to this machine, whose datagrams needn't fit Ethernet's.
    init(descriptor: Int32, isLoopback: Bool, _ configuration: TLSClientConfiguration, _ quicConfiguration: QUICConfiguration = QUICConfiguration(),
         keeping sessionKeeper: SessionKeeper? = nil) {
        self.descriptor = descriptor
        self.sessionKeeper = sessionKeeper
        var settings = quicConfiguration
        if let sessionKeeper { settings.addressToken = sessionKeeper.takeAddressToken() }
        // (QUIC finds out what the path carries, up to this. The server is told what there's room for here.)
        if isLoopback {
            settings.maximumDatagramByteCount = Self.loopbackDatagramByteCount
            settings.receiveDatagramByteCount = Self.loopbackDatagramByteCount
        }
        lastSign = now()
        quic = QUICClientConnection(configuration, settings, now: lastSign)
        incoming = DatagramBatch(capacity: 8, maximumCapacity: Self.batchCount, slotByteCount: settings.receiveDatagramByteCount)
        outgoing = DatagramBatch(capacity: 2, maximumCapacity: min(Self.batchCount, Self.outgoingByteCount / settings.maximumDatagramByteCount), slotByteCount: settings.maximumDatagramByteCount)
    }

    /// A socket to `address`, or `nil` with `errno`.
    static func open(_ address: SocketAddress, from localEnd: LocalEnd?, _ options: ConnectionOptions) -> Int32? {
        guard let descriptor = Descriptors.openSocket(address.family, SOCK_DGRAM) else { return nil }
        // Less is what a refusal leaves.
        SocketOptions.set(descriptor, SOL_SOCKET, SO_RCVBUF, socketBufferByteCount)
        // Whoever cancels a connection shuts its socket down, and a batch sent on it then would end the program.
        SocketOptions.set(descriptor, SOL_SOCKET, SO_NOSIGPIPE, true)
        options.setTrafficClass(descriptor, address.family)
        SocketOptions.setNonblocking(descriptor, true)
        if let localEnd, !localEnd.bind(descriptor, to: address) {
            Darwin.close(descriptor)
            errno = Connection.bindingError
            return nil
        }
        guard address.connect(descriptor) else {
            let error = errno
            Darwin.close(descriptor)
            errno = error
            return nil
        }
        return descriptor
    }

    /// Sends every datagram there is to send, until the socket is full.
    func sendDatagrams() throws(SocketFailure) {
        var hadNone = !outgoing.hasMemory
        while true {
            var isLast = false
            if !isUnsent {
                let time = now()
                while !outgoing.isFull, !isLast { isLast = !outgoing.append { quic.nextDatagram(into: &$0, now: time) } }
            }
            isUnsent = false
            if !outgoing.isEmpty { hadNone = false }
            while case let error = outgoing.send(to: descriptor), error != 0 {
                switch error {
                case EAGAIN:
                    // Waited for along with the next receive.
                    isUnsent = true
                    return
                // Dropped on the way out, like any other a network drops: QUIC makes up for it, and slows down.
                case ENOBUFS, EMSGSIZE: outgoing.removeFirst()
                default:
                    outgoing.removeAll()
                    hasFailed = true
                    throw .system(error)
                }
            }
            if isLast {
                // (Only to look, a connection at rest takes no memory.)
                if hadNone { outgoing.releaseMemory() }
                return
            }
        }
    }

    /// Sends what waits, takes the datagrams that have come, and, if there were none, waits for some, a timer, or `source`.
    ///
    /// - Parameters:
    ///   - limit: When to stop waiting.
    ///   - source: Another descriptor to wait for, or -1.
    ///   - waits: `false` only looks.
    ///   - expected: How much is known to come, at least: while the server sends much, a few datagrams that aren't all aren't worth waking for.
    /// - Returns: Whether `source` has something.
    func step(until limit: Deadline, source: Int32 = -1, waits: Bool = true, expecting expected: Int = 0) throws(SocketFailure) -> Bool {
        // A server that's gone refuses what's sent, but what it sent before may be here.
        do { try sendDatagrams() } catch { refusal = error }
        let burst = min(quic.burstByteCount, expected)
        if burst >= Self.smallestBurst, waits, source < 0, !isUnsent, incoming.isDrained, !hasPaused, refusal == nil { gather(burst, until: limit) }
        // (Not looked at when nothing was left a moment ago and little had come: an answer takes a round trip, and `poll` tells of it.)
        let isExpected = !incoming.isDrained || isGathered || lastTaken > Self.fewDatagrams || !waits || source >= 0 || refusal != nil
        let hasTaken = isExpected ? try receiveDatagrams() > 0 : false
        hasPaused = isGathered && !hasTaken
        isGathered = false
        isQuiet = !hasTaken
        if let refusal, !hasTaken { throw refusal }
        var isSourceReady = false
        if source >= 0 || waits && !hasTaken {
            let wake = Deadline(time: wakeTime).earlier(limit)
            var entries = (
                pollfd(fd: descriptor, events: pollEvents, revents: 0),
                pollfd(fd: source, events: Int16(POLLIN), revents: 0)
            )
            // Unsafe: two entries of one type next to each other, seen as the array `poll` takes. Safe: the count is 2, and a
            // negative descriptor is skipped.
            let count = withUnsafeMutableBytes(of: &entries) {
                unsafe poll($0.baseAddress!.assumingMemoryBound(to: pollfd.self), 2, hasTaken || !waits ? 0 : wake.pollTimeout)
            }
            if count > 0 {
                isSourceReady = entries.1.revents != 0
                if entries.0.revents != 0, try receiveDatagrams() > 0 { isQuiet = false }
            }
        }
        let time = now()
        if let timeout = quic.nextTimeout, time >= timeout {
            quic.timeout(now: time)
            isQuiet = false
        }
        if time >= keepaliveTime {
            quic.ping()
            lastSign = time
            isQuiet = false
        }
        if time >= restTime { releaseMemory() }
        return isSourceReady
    }

    /// Waits until that many bytes are in the socket's buffer, or for as long as QUIC may wait with its answer.
    private func gather(_ byteCount: Int, until limit: Deadline) {
        let time = now(), wake = Swift.min(time &+ quic.burstDelay, wakeTime, limit.time)
        guard wake > time else { return }
        gathering.wait(descriptor, atLeast: byteCount, nanoseconds: wake &- time)
        isGathered = true
    }

    // For whoever has other sockets too: these never wait.

    /// Whether the last look at the socket took all there was.
    var isDrained: Bool { incoming.isDrained }

    /// Whether datagrams wait for room in the socket.
    var isBlocked: Bool { isUnsent }

    /// As ``sendDatagrams()``; a failure is told by the next ``receiveReady(isReadable:keepsAlive:)``, once everything that came before it is used.
    func sendReady() { do { try sendDatagrams() } catch { refusal = error } }

    /// Takes the datagrams there are, up to a batch, and does what the time asks for.
    ///
    /// - Parameters:
    ///   - isReadable: Whether the socket may have any.
    ///   - keepsAlive: Whether a silent server is asked for a sign of life.
    func receiveReady(isReadable: Bool, keepsAlive: Bool) throws(SocketFailure) {
        if isReadable || refusal != nil {
            let count = try receiveDatagrams()
            if let refusal, count == 0 { throw refusal }
        }
        let time = now()
        if let timeout = quic.nextTimeout, time >= timeout { quic.timeout(now: time) }
        if keepsAlive, time >= keepaliveTime {
            quic.ping()
            lastSign = time
        }
        if time >= restTime { releaseMemory() }
    }

    /// When the batches' memory goes, if nothing comes before: a silent connection may stay for long, and most of what it has would be that.
    private var restTime: UInt64 { incoming.hasMemory || outgoing.hasMemory && !isUnsent ? lastSign &+ restingTime : .max }
    var restingTime: UInt64 = 5_000_000_000
    /// Whether it has no memory for datagrams, and so no reason to be called for that.
    var isAtRest: Bool { restTime == .max }

    func releaseMemory() {
        incoming.releaseMemory()
        outgoing.releaseMemory()
    }

    /// When to call it next, if nothing comes before.
    func nextTime(keepsAlive: Bool) -> UInt64 {
        guard refusal == nil else { return 0 }
        let time = Swift.min(keepsAlive ? wakeTime : quic.nextTimeout ?? .max, restTime)
        // (What waits for the socket isn't to be asked for over and over.)
        return isUnsent ? Swift.max(time, now() &+ 1_000_000) : time
    }

    /// How many bytes are worth waiting for, for ``burstDelay`` at most, when `expected` more are known to come: 0 where any datagram is worth waking for.
    func burst(expecting expected: Int) -> Int {
        let burst = min(quic.burstByteCount, expected)
        return burst >= Self.smallestBurst && incoming.isDrained && refusal == nil && !isUnsent ? burst : 0
    }

    var isBurst: Bool { quic.burstByteCount >= Self.smallestBurst }
    var burstDelay: UInt64 { quic.burstDelay }
    /// How many datagrams the last receive took.
    var takenCount: Int { lastTaken }

    // For whoever waits for this along with something else: `step(until:waits:)` with `false` until it's quiet, seeing to events after each,
    // then `poll` for these until then.

    var pollEvents: Int16 { Int16(POLLIN) | (isUnsent ? Int16(POLLOUT) : 0) }
    var wakeTime: UInt64 { Swift.min(quic.nextTimeout ?? .max, keepaliveTime) }

    /// When to ask a silent server for a sign of life: at half the time after which either end gives a silent connection up. A server
    /// may take longer than that to answer.
    private var keepaliveTime: UInt64 {
        guard quic.isEstablished, quic.idleTimeout < .max / 2 else { return .max }
        return lastSign &+ Swift.max(quic.idleTimeout / 2, Self.shortestPingInterval)
    }

    /// Says goodbye, as far as one call can: nobody waits for an answer.
    func finish() {
        // (One that's over by this side's doing still has to say so.)
        switch quic.error {
        case nil:
            hasEndedWell = quic.isEstablished
            quic.close(code: Self.noError, now: now())
        // (Only said after the handshake.)
        case let .peerApplicationClosed(code, _) where isLeaving || code == Self.noError: hasEndedWell = true
        default: break
        }
        try? sendDatagrams()
    }

    /// - Returns: How many datagrams were taken.
    private func receiveDatagrams() throws(SocketFailure) -> Int {
        var taken = 0
        repeat {
            let count = incoming.receive(from: descriptor)
            guard count > 0 else {
                // (None at all, and no error: the socket was shut down, by whoever cancelled this. It says so at once each time it's asked.)
                let error = count == 0 ? ECONNABORTED : errno
                if error == EAGAIN { break }
                hasFailed = true
                // A server that ends right after its last word refuses what's sent to it from then on: the word comes first.
                guard taken > 0 else { throw .system(error) }
                refusal = .system(error)
                break
            }
            let time = now()
            lastSign = time
            while !incoming.isEmpty {
                incoming.takeFirst { quic.receive(&$0, now: time) }
            }
            if firstHeard == nil, quic.hasReceivedPacket { firstHeard = time }
            taken &+= count
        } while !incoming.isDrained && taken < Self.batchCount
        lastTaken = taken
        if let sessionKeeper {
            if quic.hasTickets { sessionKeeper.keepTickets(&quic) }
            if quic.hasAddressToken { sessionKeeper.keepAddressToken(&quic) }
        }
        return taken
    }
}
