import Bytes
import BytesCrypto
package import BytesQUIC
package import BytesTestSupport
package import BytesTLS

/// A client and a server with a network between them that loses, delays, reorders, repeats, and damages datagrams by a
/// seed, on a clock of its own: nothing waits for real time.
package final class QUICTestLink {
    package struct Network: Sendable {
        /// One way, in nanoseconds.
        package var delay: UInt64 = 5_000_000
        /// Up to how much more: more than the time between datagrams reorders them.
        package var jitter: UInt64 = 0
        /// In thousandths.
        package var loss: UInt64 = 0
        package var duplication: UInt64 = 0
        package var corruption: UInt64 = 0
        /// The largest datagram that gets from the client to the server: larger ones vanish.
        package var maximumDatagram = Int.max
        /// What the client's datagrams pass through one after another, in bytes a second (0: any number at once), and how many bytes may wait there:
        /// what comes with more waiting is lost.
        package var bandwidth: UInt64 = 0
        package var queue: UInt64 = 0

        package init(delay: UInt64 = 5_000_000, jitter: UInt64 = 0, loss: UInt64 = 0, duplication: UInt64 = 0, corruption: UInt64 = 0) {
            (self.delay, self.jitter, self.loss, self.duplication, self.corruption) = (delay, jitter, loss, duplication, corruption)
        }
    }

    package struct Flying {
        package var time: UInt64
        package var order: Int
        package var bytes: [UInt8]
        package var isToClient: Bool
    }

    package var client: QUICClientConnection
    package let server: QUICTestServer
    package var network: Network
    package var now: UInt64 = 1_000_000_000
    package var random: SplitMix64
    package var flying: [Flying] = []
    var order = 0
    /// Until when the link to the server is busy.
    var linkTime: UInt64 = 0
    /// Datagrams the link's queue had no room for.
    package var overflowCount = 0
    var buffer = [UInt8](repeating: 0, count: 1 << 16)
    /// The client's events, in order (certificate decisions are answered, and not here).
    package var events: [QUICEvent] = []
    /// What the client read from each stream.
    package var read: [UInt64: [UInt8]] = [:]
    /// Every datagram delivered to the client, if they're wanted.
    package var recorded: [[UInt8]]?
    /// The client's largest datagram.
    package var largestSent = 0
    /// Decides about a datagram: how much later than the others it arrives, or nil to lose it. It's given the datagram, which way it goes, and
    /// how many went that way before it.
    package var delay: ((_ datagram: [UInt8], _ isToClient: Bool, _ index: Int) -> UInt64?)?
    private var sentCounts = (toClient: 0, toServer: 0)
    /// Whether what arrives is read.
    package var reads = true
    package var acceptsCertificate = true
    /// Has the client send only after something arrived for it, or its own timer: as a program does, which sleeps until then. Without it, the
    /// server's events give the client turns too.
    package var sendsOnlyWhenWoken = false
    package var isWoken = true
    /// Called for each event, after it's recorded.
    package var onEvent: ((QUICTestLink, QUICEvent) -> Void)?

    package static func tlsConfiguration(offersPostQuantumKeyExchange: Bool = true) -> TLSClientConfiguration {
        TLSClientConfiguration(serverName: "example.com", applicationProtocols: [Array("h3".utf8)], offersPostQuantumKeyExchange: offersPostQuantumKeyExchange)
    }

    package init(
        _ options: QUICTestServer.Options = QUICTestServer.Options(), _ configuration: QUICConfiguration = QUICConfiguration(),
        tls: TLSClientConfiguration = tlsConfiguration(), network: Network = Network(), seed: UInt64 = 1
    ) {
        random = SplitMix64(seed: seed)
        client = QUICClientConnection(tls, configuration, now: now, using: &random)
        server = QUICTestServer(options)
        self.network = network
    }

    private func chance(_ thousandths: UInt64) -> Bool { thousandths > 0 && random.next() % 1000 < thousandths }

    private func send(_ bytes: [UInt8], toClient: Bool) {
        if !toClient {
            largestSent = max(largestSent, bytes.count)
            guard bytes.count <= network.maximumDatagram else { return }
        }
        let index = toClient ? sentCounts.toClient : sentCounts.toServer
        if toClient { sentCounts.toClient += 1 } else { sentCounts.toServer += 1 }
        guard let later = delay.map({ $0(bytes, toClient, index) }) ?? 0, !chance(network.loss) else { return }
        var wait = network.delay + later
        if !toClient, network.bandwidth > 0 {
            let start = max(linkTime, now)
            guard (start - now) * network.bandwidth / 1_000_000_000 <= network.queue else {
                overflowCount += 1
                return
            }
            linkTime = start + UInt64(bytes.count) * 1_000_000_000 / network.bandwidth
            wait += linkTime - now
        }
        var bytes = bytes
        if chance(network.corruption) { bytes[Int(random.next() % UInt64(bytes.count))] ^= UInt8(random.next() % 255) + 1 }
        for _ in 0..<(chance(network.duplication) ? 2 : 1) {
            let jitter = network.jitter > 0 ? random.next() % network.jitter : 0
            flying.append(Flying(time: now + wait + jitter, order: order, bytes: bytes, isToClient: toClient))
            order += 1
        }
    }

    /// Everything either side has to send now goes out, and the client's events are handled.
    package func pump() {
        var hasMore = true
        while hasMore {
            hasMore = false
            handleEvents()
            while isWoken || !sendsOnlyWhenWoken {
                let count = buffer.withUnsafeMutableBytes { bytes in
                    var span = MutableRawSpan(_unsafeBytes: bytes)
                    return client.nextDatagram(into: &span, now: now)
                }
                guard count > 0 else { break }
                hasMore = true
                send(Array(buffer[..<count]), toClient: false)
            }
            while let datagram = server.nextDatagram(now: now) {
                hasMore = true
                send(datagram, toClient: true)
            }
        }
        isWoken = false
    }

    /// Gives the client a datagram.
    package func deliver(_ datagram: [UInt8]) {
        recorded?.append(datagram)
        var datagram = datagram
        datagram.withUnsafeMutableBytes { bytes in
            var span = MutableRawSpan(_unsafeBytes: bytes)
            client.receive(&span, now: now)
        }
    }

    private func handleEvents() {
        while let event = client.nextEvent() {
            if event == .certificateDecision {
                if acceptsCertificate { client.acceptCertificate(now: now) } else { client.rejectCertificate(.unknownCA, now: now) }
                continue
            }
            events.append(event)
            if case let .streamReadable(id) = event, reads { readAll(id) }
            onEvent?(self, event)
        }
    }

    package func readAll(_ id: QUICStreamID) {
        Self.readAll(&client, id, into: &read[id.rawValue, default: []])
    }

    package static func readAll(_ client: inout QUICClientConnection, _ id: QUICStreamID, into output: inout [UInt8]) {
        while client.read(from: id, { bytes in
            output.append(copying: bytes)
            return bytes.byteCount
        }) > 0 {}
    }

    /// Runs until `isDone`, the connection's end, or nothing more can happen; false if it took more than `limit` steps or an
    /// hour of the network's time.
    @discardableResult
    package func run(limit: Int = 1_000_000, until isDone: (QUICTestLink) -> Bool = { _ in false }) -> Bool {
        let deadline = now + 3_600_000_000_000
        isWoken = true
        for _ in 0..<limit {
            pump()
            if isDone(self) { return true }
            pump() // What it wrote.
            let next = flying.indices.min { (flying[$0].time, flying[$0].order) < (flying[$1].time, flying[$1].order) }
            let times = [next.map { flying[$0].time }, client.nextTimeout, server.nextTimeout].compactMap(\.self)
            guard let time = times.min() else { return isDone(self) }
            now = max(now, time)
            guard now < deadline else { return false }
            if let next, flying[next].time <= now {
                let datagram = flying.swapRemove(at: next)
                if datagram.isToClient {
                    deliver(datagram.bytes)
                    isWoken = true
                } else { server.receive(datagram.bytes, now: now) }
            }
            if let timeout = client.nextTimeout, timeout <= now {
                client.timeout(now: now)
                isWoken = true
            }
            if let timeout = server.nextTimeout, timeout <= now { server.timeout(now: now) }
        }
        return false
    }

    /// Whether nothing is on its way.
    package var isQuiet: Bool { flying.isEmpty }

    /// Runs the handshake to its confirmation.
    @discardableResult
    package func connect() -> Bool { run { $0.client.isConfirmed || $0.client.error != nil } && client.error == nil }

    /// Delivers frames in a packet of their own, right now, and returns the connection's error afterwards.
    package func deliver(frames: [UInt8], level: Int = 2) -> QUICConnectionError? {
        deliver(server.packet(frames, level: level))
        return client.error
    }
}

package extension QUICTestServer {
    /// The 1-RTT numbers below the largest received that never came.
    var missingNumbers: [UInt64] {
        var missing: [UInt64] = [], next: UInt64 = 0
        for range in spaces[2].received.ranges {
            missing += next..<range.lowerBound
            next = range.upperBound
        }
        return missing
    }

    /// Writes a 1-RTT packet that acknowledges the numbers `from` through `to`, except one the client left out, without allocating: for
    /// benchmarks.
    func writeAcknowledgement(from first: UInt64, to last: UInt64, omitting skipped: UInt64, into output: inout MutableRawSpan) -> Int {
        let number = nextNumber
        nextNumber += 1
        var position = 5
        output.storeBytes(of: 0x43 | (sendPhase ? 4 : 0), toByteOffset: 0, as: UInt8.self)
        output.storeBytes(of: UInt32(truncatingIfNeeded: number).bigEndian, toByteOffset: 1, as: UInt32.self)
        let isSplit = first < skipped && skipped < last
        for value in [0x02, last, 0, isSplit ? 1 : 0, last - (isSplit ? skipped + 1 : first)] as InlineArray<5, UInt64> {
            output.put(value, &position)
        }
        if isSplit {
            output.put(0, &position)
            output.put(skipped - 1 - first, &position)
        }
        let end = position
        output.withUnsafeMutableBytes { bytes in
            let header = RawSpan(_unsafeStart: bytes.baseAddress!, byteCount: 5)
            var body = MutableRawSpan(_unsafeStart: bytes.baseAddress! + 5, byteCount: end - 5)
            let tag = spaces[2].sendKeys!.seal(&body, number: number, header: header)
            bytes.storeBytes(of: tag, toByteOffset: end, as: InlineArray<16, UInt8>.self)
            let sample = RawSpan(_unsafeStart: bytes.baseAddress! + 5, byteCount: 16)
            let mask = spaces[2].sendHeader!.mask(sample: sample)
            bytes[0] ^= UInt8(truncatingIfNeeded: mask) & 0x1F
            for index in 0..<4 {
                bytes[1 + index] ^= UInt8(truncatingIfNeeded: mask >> UInt64(8 * (index + 1)))
            }
        }
        return end + 16
    }
}

extension Array {
    /// Removes an element by putting the last in its place.
    mutating func swapRemove(at index: Int) -> Element {
        swapAt(index, count - 1)
        return removeLast()
    }
}
