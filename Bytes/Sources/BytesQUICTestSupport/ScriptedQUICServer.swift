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
        case send([UInt8], on: UInt64, isFinal: Bool)
        /// Refuses what's sent on a stream from here on (STOP_SENDING).
        case stopSending(UInt64, code: UInt8)
        /// Ends the connection, as the application (CONNECTION_CLOSE).
        case close(code: UInt8)
        /// Frames as they are, in a packet of their own.
        case frames([UInt8])
        /// Neither hears nor says anything from here on.
        case vanish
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
        /// How many 0-RTT packets came.
        public var earlyPacketCount = 0
    }

    public struct Failure: Error { public var call: String, code: Int32 }

    public let port: UInt16
    private let descriptor: Int32
    private let wake: (read: Int32, write: Int32)
    private let options: Options
    private let scripts: [[Step]]
    private var thread: pthread_t?
    /// The thread's, and after it has ended ``stop()``'s.
    private var peers: [Peer] = []

    private final class Peer {
        let server: QUICTestServer
        let address: sockaddr_in
        var steps: ArraySlice<Step>
        var hasVanished = false
        var session: TestSession?

        init(_ address: sockaddr_in, _ options: QUICTestServer.Options, _ steps: [Step]) {
            self.address = address
            self.steps = steps[...]
            server = QUICTestServer(options)
        }

        /// Takes the steps that needn't wait any more.
        func advance() {
            guard server.isHandshakeComplete else { return }
            while let step = steps.first {
                switch step {
                case .waitForRequest: guard server.streams[0]?.received.isEmpty == false else { return }
                case .waitForRequestEnd: guard server.streams[0]?.isComplete == true else { return }
                case let .waitForStream(id): guard server.streams[id]?.received.isEmpty == false else { return }
                case let .waitForStreamEnd(id): guard server.streams[id]?.isComplete == true else { return }
                case .waitForDelivery: guard server.hasDelivered else { return }
                case let .send(bytes, id, isFinal): server.send(bytes, on: id, isFinal: isFinal)
                case let .stopSending(id, code): server.inject([0x05, UInt8(id), 0x41, code]) // Integers of two bytes: 0x100 + code.
                case let .close(code): server.inject([0x1D, 0x41, code, 0])
                case let .frames(bytes): server.inject(bytes)
                case .vanish: hasVanished = true
                case .giveTicket:
                    var ticket = TestServer.Ticket()
                    ticket.earlyData = .max
                    session = server.give(ticket)
                }
                steps.removeFirst()
            }
        }
    }

    /// Starts answering. The codes in ``Step`` are HTTP/3's, less the 0x100 they all start from.
    public init(_ scripts: [[Step]], options: Options = Options()) throws {
        self.scripts = scripts
        self.options = options
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        self.descriptor = descriptor
        guard descriptor >= 0 else { throw Failure(call: "socket", code: errno) }
        var size: Int32 = 4 << 20
        setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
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
            Unmanaged<ScriptedQUICServer>.fromOpaque(context).takeRetainedValue().run()
            return nil
        }, Unmanaged.passRetained(self).toOpaque())
        guard code == 0 else { throw Failure(call: "pthread_create", code: code) }
    }

    /// Ends the server, and gives what each connection was asked. The clients must be gone.
    public func stop() -> [Connection] {
        sendLast()
        Darwin.close(wake.write)
        pthread_join(thread!, nil)
        Darwin.close(wake.read)
        Darwin.close(descriptor)
        return peers.map { peer in
            Connection(request: peer.server.streams[0]?.received ?? [], isRequestComplete: peer.server.streams[0]?.isComplete ?? false,
                       closeCode: peer.server.closed?.code, earlyPacketCount: peer.server.earlyPacketCount)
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
                while !isLast, poll(&entries, 1, 1000) > 0 { isLast = receive() }
                return
            }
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
            guard count > 0 else { return false }
            // (No packet is that short.)
            if count == 1 { return true }
            let known = peers.first { $0.address.sin_port == from.sin_port }
            let peer = known ?? Peer(from, serverOptions(), peers.count < scripts.count ? scripts[peers.count] : [])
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
        if options.earlyData != .forgotten { result.tls.sessions = peers.compactMap(\.session) }
        result.acceptsEarlyData = options.earlyData == .taken
        let options = options, window = peers.isEmpty ? options.streamWindow : options.laterStreamWindow ?? options.streamWindow
        result.editParameters = { parameters in
            if let count = options.streamCount { parameters.initialMaximumStreamsBidirectional = count }
            if let window { parameters.initialMaximumStreamDataBidirectionalRemote = window }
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
