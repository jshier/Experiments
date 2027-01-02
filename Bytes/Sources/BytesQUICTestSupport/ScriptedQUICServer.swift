// (With swurl's tests, which need macOS too.)
#if canImport(Darwin)
import Bytes
import BytesQUIC
import BytesTLSTestSupport
import Darwin

/// A QUIC server on a UDP socket of the loopback interface that follows a script, one list of steps for each connection in the order
/// they come: for tests of whole clients, against servers that misbehave.
///
/// One thread of its own, no delays: a step that waits, waits for the client. Everything about HTTP/3 is in the bytes the script sends.
/// After its last step a connection goes on acknowledging what comes.
public final class ScriptedQUICServer: @unchecked Sendable {
    public enum Step: Sendable {
        /// Waits for the first bytes of the client's first request (stream 0).
        case waitForRequest
        /// Waits for all of it.
        case waitForRequestEnd
        /// Waits for the first bytes the client sends on a stream.
        case waitForStream(UInt64)
        /// Waits for all that the client sends on a stream.
        case waitForStreamEnd(UInt64)
        /// Waits until the client has everything sent so far.
        case waitForDelivery
        /// Waits until the client allows a stream of the server's to be opened.
        case waitForRoom(UInt64)
        case send([UInt8], on: UInt64, isFinal: Bool)
        /// Refuses what's sent on a stream from here on (STOP_SENDING).
        case stopSending(UInt64, code: UInt8)
        /// Ends the connection, as the application (CONNECTION_CLOSE).
        case close(code: UInt8)
        /// Frames as they are, in a packet of their own.
        case frames([UInt8])
        /// Sends a datagram.
        case datagram([UInt8])
        /// Waits until so many datagrams have come.
        case waitForDatagrams(Int)
        /// Resets a stream, with any code; its first `reliableSize` bytes, all sent already, arrive nonetheless.
        case reset(on: UInt64, code: UInt64, reliableSize: Int?)
        /// Refuses what's sent on a stream from here on, with any code.
        case stop(on: UInt64, code: UInt64)
        /// Waits until the client has reset a stream.
        case waitForReset(on: UInt64)
        /// From here on, sends back what comes: datagrams as they are, and on each stream the client opened after its first request that goes both ways, what comes on it,
        /// less its first `skipping` bytes.
        case echo(skipping: Int)
        /// Neither hears nor says anything from here on.
        case vanish
        /// Calls this on the server's thread, for a test that waits until the script has come so far.
        case call(@Sendable () -> Void)
        /// A ticket for later connections, which allows early data.
        case giveTicket
    }

    public struct Options: Sendable {
        public var applicationProtocol: String? = "h3"
        /// The requests the client may make.
        public var streamCount: UInt64?
        /// What the client may send on a stream, which never grows.
        public var streamWindow: UInt64?
        /// The same on connections after the first.
        public var laterStreamWindow: UInt64?
        /// What becomes of a ticket it gave, and the early data that comes with it.
        public var earlyData = EarlyData.taken
        /// Takes datagrams of any size, and resets that leave bytes to arrive: what WebTransport needs.
        public var takesDatagrams = false
        /// Which connection's handshake never ends, though what the client sends is acknowledged: its ServerHello lacks all but the start.
        public var endlessHandshake: Int?
        /// How many streams that go one way the client may open.
        public var unidirectionalStreamCount: UInt64?

        /// Whether it sends again what hasn't been acknowledged for 200 ms. Not for a test of a client that nobody calls any more, which a busy machine may keep for longer: it can't
        /// acknowledge the second.
        public var sendsAgain = true
        /// The bytes of a certificate after its own; `nil` for a small one.
        public var otherCertificateByteCount: Int?

        public enum EarlyData: Sendable { case taken, refused, forgotten }

        public init() {}
    }

    /// What a client did on one connection.
    public struct Connection: Sendable {
        /// The bytes of its first request, and whether that was all.
        public var request: [UInt8] = []
        public var isRequestComplete = false
        /// The code of its CONNECTION_CLOSE.
        public var closeCode: UInt64?
        /// The token of each Initial packet.
        public var initialTokens: [[UInt8]] = []
        /// How many 0-RTT packets came.
        public var earlyPacketCount = 0
        /// All it sent, by stream, and its datagrams.
        public var streams: [UInt64: Stream] = [:]
        public var datagrams: [[UInt8]] = []
        /// What it did that QUIC forbids.
        public var violations: [String] = []

        public struct Stream: Sendable {
            public var received: [UInt8]
            public var isComplete: Bool
            public var resetCode: UInt64?, reliableSize: Int?, stopCode: UInt64?
        }
    }

    public struct Failure: Error { public var call: String, code: Int32 }

    public var port: UInt16 { loop.port }
    private let loop: Loop
    private var isStopped = false

    /// Starts answering. The codes in ``Step`` are HTTP/3's, less the 0x100 they all start from.
    public init(_ scripts: [[Step]], options: Options = Options()) throws { loop = try Loop(scripts, options: options) }

    /// (One that nobody stops ends with its test, too: it would go on sending to clients that are gone, whose ports may be others' by then.)
    deinit { if !isStopped { _ = loop.stop() } }

    /// Ends the server, and gives what each connection was asked. The clients must be gone.
    public func stop() -> [Connection] {
        isStopped = true
        return loop.stop()
    }
}

/// What a server's thread has.
private final class Loop: @unchecked Sendable {
    typealias Connection = ScriptedQUICServer.Connection
    typealias Failure = ScriptedQUICServer.Failure
    typealias Options = ScriptedQUICServer.Options
    typealias Step = ScriptedQUICServer.Step

    let port: UInt16
    private let descriptor: Int32
    private let wake: (read: Int32, write: Int32)
    private let options: Options
    private let scripts: [[Step]]
    private var thread: pthread_t?
    /// The thread's, and after it has ended ``stop()``'s.
    private var peers: [Peer] = [], isDead = false

    private final class Peer {
        let server: QUICTestServer
        let address: sockaddr_in
        var steps: ArraySlice<Step>
        var hasVanished = false
        /// What's sent back: how many bytes of each stream aren't, and how far it has come.
        var skippedByteCount: Int?
        var echoed: [UInt64: Int] = [:]
        var echoedDatagramCount = 0
        var session: TestSession?

        /// - Parameter number: Which of the server's it is. Its connection ID ends with that: whoever stands between has only the IDs to go by, if several have a port in common.
        init(_ address: sockaddr_in, _ number: Int, _ options: QUICTestServer.Options, _ steps: [Step]) {
            self.address = address
            var options = options
            options.connectionID[options.connectionID.count - 1] &+= UInt8(truncatingIfNeeded: number)
            self.steps = steps[...]
            server = QUICTestServer(options)
        }

        /// Takes the steps that needn't wait any more.
        func advance() {
            guard server.isHandshakeComplete else { return }
            defer { if let skippedByteCount { echo(skipping: skippedByteCount) } }
            while let step = steps.first {
                switch step {
                case .waitForRequest: guard server.streams[0]?.received.isEmpty == false else { return }
                case .waitForRequestEnd: guard server.streams[0]?.isComplete == true else { return }
                case let .waitForStream(id): guard server.streams[id]?.received.isEmpty == false else { return }
                case let .waitForStreamEnd(id): guard server.streams[id]?.isComplete == true else { return }
                case .waitForDelivery: guard server.hasDelivered else { return }
                case let .waitForRoom(id): guard server.streamLimits[Int(id >> 1 & 1)] > id >> 2 else { return }
                case let .send(bytes, id, isFinal): server.send(bytes, on: id, isFinal: isFinal)
                case let .stopSending(id, code): server.inject([0x05, UInt8(id), 0x41, code]) // Integers of two bytes: 0x100 + code.
                case let .close(code): server.inject([0x1D, 0x41, code, 0])
                case let .frames(bytes): server.inject(bytes)
                case let .datagram(bytes): server.sendDatagram(bytes)
                case let .waitForDatagrams(count): guard server.receivedDatagrams.count >= count else { return }
                case let .reset(id, code, reliableSize): server.reset(id, code: code, reliableSize: reliableSize)
                case let .stop(id, code):
                    var frame: [UInt8] = [0x05]
                    frame.append(id, as: .quic)
                    frame.append(code, as: .quic)
                    server.inject(frame)
                case let .waitForReset(id): guard server.streams[id]?.resetCode != nil else { return }
                case let .echo(count): skippedByteCount = count
                case .vanish: hasVanished = true
                case let .call(body): body()
                case .giveTicket:
                    var ticket = TestServer.Ticket()
                    ticket.earlyData = .max
                    // (Each client's has a name of its own: it's known again by that.)
                    ticket.ticket += [UInt8(truncatingIfNeeded: address.sin_port >> 8), UInt8(truncatingIfNeeded: address.sin_port)]
                    session = server.give(ticket)
                }
                steps.removeFirst()
            }
        }

        private func echo(skipping count: Int) {
            for datagram in server.receivedDatagrams[echoedDatagramCount...] { server.sendDatagram(datagram) }
            echoedDatagramCount = server.receivedDatagrams.count
            for (id, stream) in server.streams where id & 3 == 0 && id > 0 {
                let done = echoed[id] ?? count
                // (`.max` for one whose end was sent.)
                // (What came before what precedes it waits for that.)
                let arrivedCount = stream.arrivedByteCount
                guard done < .max, arrivedCount > done || stream.isComplete else { continue }
                server.send(Array(stream.received[..<arrivedCount].dropFirst(done)), on: id, isFinal: stream.isComplete)
                echoed[id] = stream.isComplete ? .max : arrivedCount
            }
        }
    }

    init(_ scripts: [[Step]], options: Options) throws {
        self.scripts = scripts
        self.options = options
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        self.descriptor = descriptor
        guard descriptor >= 0 else { throw Failure(call: "socket", code: errno) }
        var size: Int32 = 4 << 20
        setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var name = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        name.sin_len = UInt8(length)
        name.sin_family = sa_family_t(AF_INET)
        name.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0 }
        }
        guard bound else { throw Failure(call: "bind", code: errno) }
        port = UInt16(bigEndian: name.sin_port)
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { throw Failure(call: "pipe", code: errno) }
        wake = (ends[0], ends[1])
        let code = pthread_create(&thread, nil, { context in
            Unmanaged<Loop>.fromOpaque(context).takeRetainedValue().run()
            return nil
        }, Unmanaged.passRetained(self).toOpaque())
        guard code == 0 else { throw Failure(call: "pthread_create", code: code) }
    }

    func stop() -> [Connection] {
        sendLast()
        Darwin.close(wake.write)
        pthread_join(thread!, nil)
        Darwin.close(wake.read)
        Darwin.close(descriptor)
        return peers.map { peer in
            var connection = Connection(request: peer.server.streams[0]?.received ?? [], isRequestComplete: peer.server.streams[0]?.isComplete ?? false,
                                        closeCode: peer.server.closed?.code, earlyPacketCount: peer.server.earlyPacketCount)
            connection.streams = peer.server.streams.mapValues {
                Connection.Stream(received: $0.received, isComplete: $0.isComplete, resetCode: $0.resetCode, reliableSize: $0.reliableSize, stopCode: $0.stopCode)
            }
            connection.initialTokens = peer.server.initialTokens
            connection.datagrams = peer.server.receivedDatagrams
            connection.violations = peer.server.violations
            return connection
        }
    }

    /// A datagram behind the clients' last: loopback's are delivered by a thread of the kernel's, in order, and maybe after whoever sent them has gone.
    private func sendLast() {
        let last = socket(AF_INET, SOCK_DGRAM, 0)
        guard last >= 0 else { return }
        var name = sockaddr_in()
        name.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        name.sin_family = sa_family_t(AF_INET)
        name.sin_addr.s_addr = inet_addr("127.0.0.1")
        name.sin_port = port.bigEndian
        var byte: UInt8 = 0
        withUnsafePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = sendto(last, &byte, 1, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        Darwin.close(last)
    }

    private func run() {
        while true {
            let next = peers.lazy.filter { !$0.hasVanished }.compactMap(\.server.nextTimeout).min()
            var entries = [pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0), pollfd(fd: wake.read, events: Int16(POLLIN), revents: 0)]
            poll(&entries, 2, next.map { time in
                let current = Self.now()
                return time <= current ? 0 : Int32(clamping: (time - current + 999_999) / 1_000_000)
            } ?? -1)
            var isLast = receive()
            if entries[1].revents != 0 {
                // What the clients said last may still be on its way (``sendLast()``; a second is for one that was lost).
                while !isLast, !isDead, poll(&entries, 1, 1000) > 0 { isLast = receive() }
                return
            }
            if isDead { return }
            for peer in peers where !peer.hasVanished {
                peer.advance()
                if let timeout = peer.server.nextTimeout, timeout <= Self.now() { peer.server.timeout(now: Self.now()) }
                send(peer)
            }
        }
    }

    private static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// - Returns: Whether ``sendLast()``'s was there.
    private func receive() -> Bool {
        var buffer = [UInt8](repeating: 0, count: 65535)
        while true {
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, &buffer, buffer.count, MSG_DONTWAIT, $0, &length) }
            }
            guard count > 0 else {
                // (Short of memory for the network, the kernel gives up sockets: `poll` says for ever that there's news, and there's only an error.)
                isDead = count < 0 && errno != EAGAIN && errno != EINTR
                return false
            }
            // (No packet is that short.)
            if count == 1 { return true }
            // (A connection starts with a whole Initial packet. Anything else is for whoever had this port before: a client that makes one after the other may get
            // the same port again.)
            let isFirst = count >= 1200 && buffer[0] & 0xC0 == 0xC0
            let known = peers.last { $0.address.sin_port == from.sin_port && !(isFirst && $0.server.closed != nil) }
            guard known != nil || isFirst else { continue }
            let peer = known ?? Peer(from, peers.count, serverOptions(), peers.count < scripts.count ? scripts[peers.count] : [])
            if known == nil { peers.append(peer) }
            guard !peer.hasVanished else { continue }
            peer.server.receive(Array(buffer[..<count]), now: Self.now())
            // (At once: an early answer comes before the rest of what the client is sending is looked at.)
            peer.advance()
            send(peer)
        }
    }

    private func serverOptions() -> QUICTestServer.Options {
        var result = QUICTestServer.Options()
        result.tls.applicationProtocol = options.applicationProtocol
        if let count = options.otherCertificateByteCount { result.tls.otherCertificates = [[UInt8](repeating: 0x30, count: count)] }
        if options.earlyData != .forgotten { result.tls.sessions = peers.compactMap(\.session) }
        result.acceptsEarlyData = options.earlyData == .taken
        if !options.sendsAgain { result.retransmissionTimeout = 3_600_000_000_000 }
        if options.endlessHandshake == peers.count { (result.cryptoFrameByteCount, result.helloByteCount) = (50, 50) }
        let options = options, window = peers.isEmpty ? options.streamWindow : options.laterStreamWindow ?? options.streamWindow
        result.editParameters = { parameters in
            if let count = options.streamCount { parameters.initialMaximumStreamsBidirectional = count }
            if let window { parameters.initialMaximumStreamDataBidirectionalRemote = window }
            if let count = options.unidirectionalStreamCount { parameters.initialMaximumStreamsUnidirectional = count }
            // (Streams the server opens take as much as the others.)
            parameters.initialMaximumStreamDataBidirectionalLocal = parameters.initialMaximumStreamDataBidirectionalRemote
            if options.takesDatagrams {
                parameters.maximumDatagramFrameSize = 65535
                parameters.reliableResets = [.current]
            }
        }
        return result
    }

    private func send(_ peer: Peer) {
        var address = peer.address
        while let datagram = peer.server.nextDatagram(now: Self.now()) {
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { name in
                    _ = datagram.withUnsafeBytes { sendto(descriptor, $0.baseAddress, $0.count, 0, name, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
            }
        }
    }
}
#endif
