internal import Bytes
internal import BytesQUIC
internal import BytesSockets
internal import BytesTLS
internal import Darwin

/// A QUIC connection on a UDP socket: datagrams in and out, and the time.
///
/// The socket is connected, so that the kernel drops datagrams from anyone else and tells of a port nobody listens on. Or it's one that others have, too: then what comes is in ``line``.
@safe
final class QUICSession {
    let descriptor: Int32
    /// Its part of a socket that it has in common with others.
    let line: SocketLine?
    /// What it took from there, and whether that was all.
    private var taken = ByteBuffer(capacity: 0), isLineDrained = true, hasInbox = false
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
    /// Whether the server has never answered, or not for so long that the connection is over.
    var hasGoneSilent: Bool { if firstHeard == nil { true } else if case .idleTimeout? = quic.error { true } else { false } }
    var roundTrip: UInt64 { quic.roundTrip }
    /// Where the server's tickets and tokens go.
    let sessionKeeper: SessionKeeper?
    /// Whether the last step found nothing to do. If it did, there may be an answer to send, or an error the socket tells only once: no `poll`
    /// would wake for either.
    private(set) var isQuiet = false

    /// Whether the socket was found empty within the last millisecond, right after a datagram.
    var isUpToDate: Bool { isDrained && refusal == nil && now() &- lastSign < 1_000_000 }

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

    /// - Parameter descriptor: A socket ``open(_:from:_:)`` made, which stays the caller's to close, or `line`'s.
    /// - Parameter isLoopback: Whether it leads to this machine, whose datagrams needn't fit Ethernet's.
    init(descriptor: Int32, isLoopback: Bool, _ configuration: TLSClientConfiguration, _ quicConfiguration: QUICConfiguration = QUICConfiguration(),
         keeping sessionKeeper: SessionKeeper? = nil, on line: SocketLine? = nil) {
        self.descriptor = descriptor
        self.line = line
        self.sessionKeeper = sessionKeeper
        var settings = quicConfiguration
        if let sessionKeeper { settings.addressToken = sessionKeeper.takeAddressToken() }
        // (QUIC finds out what the path carries, up to this. The server is told what there's room for here.)
        if isLoopback {
            settings.maximumDatagramByteCount = Self.loopbackDatagramByteCount
            settings.receiveDatagramByteCount = Self.loopbackDatagramByteCount
        }
        if let line {
            settings.connectionID = line.id
            settings.receiveDatagramByteCount = min(settings.receiveDatagramByteCount, line.socket.slotByteCount)
        }
        lastSign = now()
        quic = QUICClientConnection(configuration, settings, now: lastSign)
        incoming = DatagramBatch(capacity: 8, maximumCapacity: Self.batchCount, slotByteCount: settings.receiveDatagramByteCount)
        outgoing = DatagramBatch(capacity: 2, maximumCapacity: min(Self.batchCount, Self.outgoingByteCount / settings.maximumDatagramByteCount), slotByteCount: settings.maximumDatagramByteCount)
    }

    /// A socket to `address`, or `nil` with `errno`.
    static func open(_ address: SocketAddress, from localEnd: LocalEnd?, _ options: ConnectionOptions) -> Int32? {
        guard let descriptor = Descriptors.openSocket(address.family, SOCK_DGRAM) else { return nil }
        prepare(descriptor, address.family, options)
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

    /// Sets what every socket for QUIC has set.
    static func prepare(_ descriptor: Int32, _ family: Int32, _ options: ConnectionOptions) {
        // Less is what a refusal leaves.
        SocketOptions.set(descriptor, SOL_SOCKET, SO_RCVBUF, socketBufferByteCount)
        // Whoever cancels a connection shuts its socket down, and a batch sent on it then would end the program.
        SocketOptions.set(descriptor, SOL_SOCKET, SO_NOSIGPIPE, true)
        options.setTrafficClass(descriptor, family)
        SocketOptions.setNonblocking(descriptor, true)
    }

    /// The largest datagram that a server is told it may send, unless it's asked for otherwise.
    static func receiveByteCount(isLoopback: Bool) -> Int { isLoopback ? loopbackDatagramByteCount : QUICConfiguration().receiveDatagramByteCount }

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
            while case let error = line?.send(&outgoing) ?? outgoing.send(to: descriptor), error != 0 {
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
        if burst >= Self.smallestBurst, waits, source < 0, !isUnsent, isDrained, !hasPaused, refusal == nil, line?.isAlone ?? true { gather(burst, until: limit) }
        // (Not looked at when nothing was left a moment ago and little had come: an answer takes a round trip, and `poll` tells of it.)
        let isExpected = !isDrained || isGathered || lastTaken > Self.fewDatagrams || !waits || source >= 0 || refusal != nil
        let hasTaken = isExpected ? try receiveDatagrams() > 0 : false
        hasPaused = isGathered && !hasTaken
        isGathered = false
        isQuiet = !hasTaken
        if let refusal, !hasTaken { throw refusal }
        var isSourceReady = false
        if source >= 0 || waits && !hasTaken {
            let wake = Deadline(time: hasTaken || !waits ? 0 : wakeTime).earlier(limit), isReadable: Bool
            (isReadable, isSourceReady) = wait(until: wake, source)
            if isReadable, try receiveDatagrams() > 0 { isQuiet = false }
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

    /// Waits until something comes, there's room for what's unsent, or `source` has something.
    private func wait(until wake: Deadline, _ source: Int32) -> (isReadable: Bool, isSourceReady: Bool) {
        guard let own = beginWaiting() else {
            // (Something is here already.)
            return (true, source >= 0 && waitUntilReady(source, for: Int16(POLLIN), Deadline(time: 0)) != 0)
        }
        defer { endWaiting() }
        var entries = (own.0, own.1, pollfd(fd: source, events: Int16(POLLIN), revents: 0))
        let wake = wake.earlier(Deadline(time: waitLimit))
        // Unsafe: three entries of one type next to each other, seen as the array `poll` takes. Safe: the count is 3, and a
        // negative descriptor is skipped.
        let count = withUnsafeMutableBytes(of: &entries) {
            unsafe poll($0.baseAddress!.assumingMemoryBound(to: pollfd.self), 3, wake.pollTimeout)
        }
        guard count > 0 else { return (false, false) }
        return (entries.0.revents | entries.1.revents != 0, entries.2.revents != 0)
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
    var isDrained: Bool { line == nil ? incoming.isDrained : isLineDrained }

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
        hasTaken = false
        if isReadable || refusal != nil {
            let count = try receiveDatagrams()
            hasTaken = count > 0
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
    private var restTime: UInt64 { incoming.hasMemory || hasInbox || outgoing.hasMemory && !isUnsent ? lastSign &+ restingTime : .max }
    var restingTime: UInt64 = 5_000_000_000
    /// Whether it has no memory for datagrams, and so no reason to be called for that.
    var isAtRest: Bool { restTime == .max }

    func releaseMemory() {
        incoming.releaseMemory()
        outgoing.releaseMemory()
        guard hasInbox, let line else { return }
        line.releaseMemory(&taken)
        hasInbox = false
    }

    /// When to call it next, if nothing comes before.
    func nextTime(keepsAlive: Bool) -> UInt64 {
        guard refusal == nil else { return 0 }
        let time = Swift.min(keepsAlive ? wakeTime : quic.nextTimeout ?? .max, restTime)
        // (Nobody tells one of many that the socket has room: it tries again.)
        if isUnsent, line != nil { return Swift.min(time, now() &+ Self.retryInterval) }
        // (What waits for the socket isn't to be asked for over and over.)
        return isUnsent ? Swift.max(time, now() &+ 1_000_000) : time
    }

    /// How many bytes are worth waiting for, for ``burstDelay`` at most, when `expected` more are known to come: 0 where any datagram is worth waking for.
    func burst(expecting expected: Int) -> Int {
        let burst = min(quic.burstByteCount, expected)
        return burst >= Self.smallestBurst && line == nil && incoming.isDrained && refusal == nil && !isUnsent ? burst : 0
    }

    var isBurst: Bool { quic.burstByteCount >= Self.smallestBurst }
    var burstDelay: UInt64 { quic.burstDelay }
    /// Whether the last ``receiveReady(isReadable:keepsAlive:)`` took any.
    private(set) var hasTaken = false
    /// How many datagrams the last receive took.
    var takenCount: Int { lastTaken }

    // For whoever waits for this along with something else: `step(until:waits:)` with `false` until it's quiet, seeing to events after each,
    // then `poll` for these until then.

    private var pollEvents: Int16 { Int16(POLLIN) | (isUnsent ? Int16(POLLOUT) : 0) }
    var wakeTime: UInt64 { Swift.min(quic.nextTimeout ?? .max, keepaliveTime) }

    /// How long after a socket was full, or while nothing can tell of what comes, it's looked at again.
    private static let retryInterval: UInt64 = 1_000_000
    /// Until when a wait for a socket in common may last: nobody tells one of many that there's room, nor, if there's no pipe to be had, that something came. (After ``beginWaiting()``.)
    var waitLimit: UInt64 {
        guard let line, isUnsent || !line.hasBell else { return .max }
        return now() &+ Self.retryInterval
    }

    /// What to `poll` for; `nil` if there's something to take already. ``endWaiting()`` has to be called afterwards.
    func beginWaiting() -> (pollfd, pollfd)? {
        guard let line else { return (pollfd(fd: descriptor, events: pollEvents, revents: 0), pollfd(fd: -1, events: 0, revents: 0)) }
        return line.beginWaiting()
    }

    func endWaiting() { line?.endWaiting() }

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
        if let line { return try receiveDatagrams(from: line) }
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
        keepTickets()
        return taken
    }

    private func receiveDatagrams(from line: SocketLine) throws(SocketFailure) -> Int {
        let count: Int, error: Int32
        (count, error, isLineDrained) = line.take(&taken)
        lastTaken = count
        guard count > 0 else {
            guard error != 0 else { return 0 }
            hasFailed = true
            throw .system(error)
        }
        hasInbox = true
        let time = now(), prefix = MemoryLayout<UInt32>.size
        lastSign = time
        while !taken.isEmpty {
            let byteCount = Int(taken.unread.load(fromByteOffset: 0, as: UInt32.self))
            taken.withMutableUnread { bytes in
                var datagram = bytes._mutatingExtracting(prefix..<prefix + byteCount)
                quic.receive(&datagram, now: time)
            }
            taken.consume(prefix + byteCount)
        }
        if firstHeard == nil, quic.hasReceivedPacket { firstHeard = time }
        if let tokens = quic.takeResetTokens() { line.publish(tokens) }
        keepTickets()
        return count
    }

    private func keepTickets() {
        if let sessionKeeper {
            if quic.hasTickets { sessionKeeper.keepTickets(&quic) }
            if quic.hasAddressToken { sessionKeeper.keepAddressToken(&quic) }
        }
    }
}
