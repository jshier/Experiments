import Bytes
import BytesQUICTestSupport
import BytesTestSupport
import Darwin
import Synchronization

/// Stands before a ``ScriptedQUICServer`` and tells connections apart by their IDs, as servers do. (That one goes by the client's port, which connections one after another may have in common.)
///
/// Each connection reaches the server from a port of its own. A thread waits for all of them, without a clock.
final class QUICFront: Sendable {
    struct Failure: Error { var call: String, code: Int32 }

    struct Options {
        /// Whether a connection gets no answer if an earlier one had its port.
        var ignoresUsedPorts = false
        /// Whether a connection first gets everything the server sent to the one before from the same port, again.
        var repeatsOld = false
    }

    var port: UInt16 { relay.port }
    private let server: ScriptedQUICServer, relay: Relay

    /// - Parameter port: 0 for any.
    init(_ server: ScriptedQUICServer, on port: UInt16 = 0, options: Options = Options()) throws {
        self.server = server
        relay = try Relay(to: server.port, on: port, options)
    }

    deinit { relay.stop() }

    /// The client's port of each connection so far.
    var clientPorts: [UInt16] { relay.clientPorts }

    /// Sends a datagram to the last client: a packet of a connection it has had.
    func sendLate() { if let port = clientPorts.last { relay.sendLate(to: port) } }

    /// Lets nothing more from the server through to the connections there have been: acknowledgements that it still owed, say.
    func hush() { relay.hush() }

    /// Sends a client's port the last thing that comes to it from those: a datagram of one byte.
    func sendMark(to client: UInt16) { relay.sendMark(to: client) }

    /// Passes on what the clients sent last, and ends both. The clients must be gone.
    ///
    /// - Parameter leavesPort: For another front on the same port. Otherwise nobody else gets it, and whoever asks there is refused.
    @discardableResult
    func stop(leavesPort: Bool = false) -> [ScriptedQUICServer.Connection] {
        relay.stop(leavesPort: leavesPort)
        return server.stop()
    }
}

/// What a front's thread has, which would keep the front.
private final class Relay: Sendable {
    let port: UInt16
    private let server: UInt16, options: QUICFront.Options, listener: Int32
    private let state = Mutex(State()), ended = Signal()

    private struct State {
        /// The client's port of each connection.
        var clientPorts: [UInt16] = []
        var isRunning = true, isStopped = false, hasLeftPort = false
        /// How many connections the server may say nothing more to: the first ones.
        var hushedCount = 0
    }

    private struct Flow {
        let client: UInt16, socket: Int32, isIgnored: Bool
        /// The client's first name for the server, and the server's own.
        var names: [ArraySlice<UInt8>]
        var sent: [[UInt8]] = []
    }

    init(to server: UInt16, on port: UInt16, _ options: QUICFront.Options) throws {
        (self.server, self.options) = (server, options)
        let listener = try Self.socket()
        self.listener = listener
        guard Self.name(port, { Darwin.bind(listener, $0, $1) }) == 0 else { throw QUICFront.Failure(call: "bind", code: errno) }
        var name = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &name) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &size) } }
        self.port = UInt16(bigEndian: name.sin_port)
        LoopbackServer.detach { [self] in run() }
    }

    var clientPorts: [UInt16] { state.withLock(\.clientPorts) }

    func hush() { state.withLock { $0.hushedCount = $0.clientPorts.count } }
    func sendMark(to client: UInt16) { Self.send([0], from: listener, to: client) }
    func sendLate(to client: UInt16) { Self.send([0x40] + [UInt8](repeating: 7, count: 40), from: listener, to: client) }

    func stop(leavesPort: Bool = false) {
        guard !state.withLock({ state in
            defer { (state.isStopped, state.hasLeftPort) = (true, state.hasLeftPort || leavesPort) }
            return state.isStopped
        }) else { return }
        // (No packet is that short. What's sent on the loopback interface comes in order.)
        if let last = try? Self.socket() {
            Self.send([0], from: last, to: port)
            close(last)
        }
        ended.wait { state.withLock { !$0.isRunning } }
        // (Connected to where nobody is, the socket keeps the port, and whoever sends to it is refused: another test's server, of another process even, would answer.)
        if leavesPort { close(listener) } else { _ = Self.name(9) { connect(listener, $0, $1) } }
    }

    deinit { if !state.withLock(\.hasLeftPort) { close(listener) } }

    private static func socket() throws -> Int32 {
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw QUICFront.Failure(call: "socket", code: errno) }
        var size: Int32 = 4 << 20
        setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        return descriptor
    }

    private static func name(_ port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var name = sockaddr_in()
        name.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        name.sin_family = sa_family_t(AF_INET)
        name.sin_port = port.bigEndian
        name.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &name) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    }

    private static func send(_ datagram: [UInt8], from descriptor: Int32, to port: UInt16) {
        _ = name(port) { Int32(sendto(descriptor, datagram, datagram.count, 0, $0, $1)) }
    }

    /// The IDs of a packet with a long header (RFC 9000 §17.2); `nil` for any other.
    private static func names(_ packet: [UInt8]) -> (destination: ArraySlice<UInt8>, source: ArraySlice<UInt8>)? {
        guard packet.count > 6, packet[0] & 0xC0 == 0xC0 else { return nil }
        let end = 6 + Int(packet[5])
        guard end < packet.count, end + 1 + Int(packet[end]) <= packet.count else { return nil }
        return (packet[6..<end], packet[end + 1..<end + 1 + Int(packet[end])])
    }

    /// Whose a client's packet is: with a short header, the server's name comes right after the first byte. (What names nobody is the last one's.)
    private func flow(of datagram: [UInt8], from client: UInt16, in flows: [Flow]) -> Flow? {
        let destination = Self.names(datagram)?.destination
        return flows.last { flow in
            flow.client == client && flow.names.contains { name in destination.map { $0 == name } ?? (!name.isEmpty && datagram.dropFirst().starts(with: name)) }
        } ?? flows.last { $0.client == client }
    }

    private func run() {
        var flows: [Flow] = [], buffer = [UInt8](repeating: 0, count: 65536)
        defer {
            for flow in flows { close(flow.socket) }
            state.withLock { $0.isRunning = false }
            ended.broadcast()
        }
        while true {
            var polled = ([listener] + flows.map(\.socket)).map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            guard poll(&polled, nfds_t(polled.count), -1) > 0 else { return }
            for index in flows.indices where polled[index + 1].revents != 0 {
                let count = recv(flows[index].socket, &buffer, buffer.count, 0)
                guard count > 0 else { continue }
                let datagram = Array(buffer[..<count])
                if let names = Self.names(datagram) { flows[index].names.append(names.source) }
                flows[index].sent.append(datagram)
                // (With the lock: once somebody is hushed, nothing of theirs is on its way.)
                state.withLock { if index >= $0.hushedCount { Self.send(datagram, from: listener, to: flows[index].client) } }
            }
            guard polled[0].revents != 0 else { continue }
            var from = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(listener, &buffer, buffer.count, 0, $0, &size) }
            }
            if count == 1 { return }
            guard count > 0 else { continue }
            let datagram = Array(buffer[..<count]), client = UInt16(bigEndian: from.sin_port)
            // (Type 0 is Initial.)
            if let destination = Self.names(datagram)?.destination, datagram[0] & 0x30 == 0, !flows.contains(where: { $0.client == client && $0.names.contains(destination) }) {
                guard let socket = try? Self.socket() else { return }
                _ = Self.name(server) { connect(socket, $0, $1) }
                if options.repeatsOld, let old = flows.last(where: { $0.client == client }) { for datagram in old.sent { Self.send(datagram, from: listener, to: client) } }
                flows.append(Flow(client: client, socket: socket, isIgnored: options.ignoresUsedPorts && flows.contains { $0.client == client }, names: [destination]))
                state.withLock { $0.clientPorts.append(client) }
            }
            if let flow = flow(of: datagram, from: client, in: flows), !flow.isIgnored { _ = Darwin.send(flow.socket, datagram, datagram.count, 0) }
        }
    }
}
