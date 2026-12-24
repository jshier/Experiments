import Darwin
import Synchronization

/// Passes datagrams between the first few clients of a port and a server's; what the others send gets nowhere.
///
/// A thread of its own that waits for its sockets, as ``ScriptedServer``'s do.
final class DatagramRelay: Sendable {
    private let listener: Int32, server: UInt16, clientCount: Int
    private let wake: (read: Int32, write: Int32)
    private let isRunning = Mutex(true)
    private let ended = Signal()
    private let didRefuse: @Sendable () -> Void

    /// - Parameter didRefuse: Called for each datagram that gets nowhere.
    init(from port: UInt16, to server: UInt16, clients clientCount: Int, didRefuse: @escaping @Sendable () -> Void) throws {
        (self.server, self.clientCount, self.didRefuse) = (server, clientCount, didRefuse)
        let listener = socket(AF_INET, SOCK_DGRAM, 0)
        self.listener = listener
        guard listener >= 0 else { throw ScriptedServer.Failure(call: "socket", code: errno) }
        guard Self.name(port, { Darwin.bind(listener, $0, $1) }) == 0 else { throw ScriptedServer.Failure(call: "bind", code: errno) }
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { throw ScriptedServer.Failure(call: "pipe", code: errno) }
        wake = (ends[0], ends[1])
        var thread: pthread_t?
        let code = pthread_create(&thread, nil, { context in
            Unmanaged<DatagramRelay>.fromOpaque(context).takeRetainedValue().run()
            return nil
        }, Unmanaged.passRetained(self).toOpaque())
        guard code == 0, let thread else { throw ScriptedServer.Failure(call: "pthread_create", code: code) }
        pthread_detach(thread)
    }

    func stop() {
        close(wake.write)
        ended.wait { isRunning.withLock { !$0 } }
        close(wake.read)
        close(listener)
    }

    private static func name(_ port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var name = sockaddr_in()
        name.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        name.sin_family = sa_family_t(AF_INET)
        name.sin_port = port.bigEndian
        name.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &name) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    }

    private func run() {
        /// The clients' ports, and the socket each one's datagrams leave from.
        var clients: [(port: UInt16, socket: Int32)] = [], buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            var entries = [wake.read, listener].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) } + clients.map { pollfd(fd: $0.socket, events: Int16(POLLIN), revents: 0) }
            guard poll(&entries, nfds_t(entries.count), -1) > 0, entries[0].revents == 0 else { break }
            for (index, client) in clients.enumerated() where entries[index + 2].revents != 0 {
                let count = recv(client.socket, &buffer, buffer.count, 0)
                if count > 0 { _ = Self.name(client.port) { Int32(sendto(listener, buffer, count, 0, $0, $1)) } }
            }
            guard entries[1].revents != 0 else { continue }
            var from = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(listener, &buffer, buffer.count, 0, $0, &size) }
            }
            guard count > 0 else { continue }
            let port = UInt16(bigEndian: from.sin_port)
            if !clients.contains(where: { $0.port == port }), clients.count < clientCount {
                let socket = socket(AF_INET, SOCK_DGRAM, 0)
                _ = Self.name(server) { connect(socket, $0, $1) }
                clients.append((port, socket))
            }
            if let client = clients.first(where: { $0.port == port }) { _ = send(client.socket, buffer, count, 0) } else { didRefuse() }
        }
        for client in clients { close(client.socket) }
        isRunning.withLock { $0 = false }
        ended.broadcast()
    }
}
