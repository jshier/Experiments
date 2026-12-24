import Darwin
import Synchronization

/// A TCP (or Unix-domain) server that follows a script, one list of steps for each connection in the order they come, and
/// keeps every byte each connection sent.
///
/// Plain blocking sockets and a thread for each connection: nothing here waits for Swift's thread pool, which the tests
/// themselves fill, and nothing sleeps. A connection past the script's last is closed at once, and counted. After its last
/// step a connection waits for the client to go.
final class ScriptedServer: Sendable {
    enum Step: Sendable {
        /// Reads a head and the body it announces (a length or chunks).
        case readRequest
        /// Reads up to the end of a head: what follows stays unread.
        case readHead
        /// Reads so many bytes, noted in hexadecimal digits as if they were a request's head.
        case read(Int)
        /// Reads a SOCKS5 greeting, whose second byte counts the rest, noted without GSSAPI (1): brew's curl has that, swurl hasn't.
        case readGreeting
        /// Reads the body the last head read announced.
        case readBody
        case send([UInt8])
        /// The same in writes of so many bytes.
        case sendInPieces([UInt8], Int)
        /// Reads the body, sending each piece back before reading the next.
        case echoBody
        /// Sends no more, and reads until the client goes.
        case close
        /// Ends the connection with a reset.
        case reset
        /// Reads until the client goes.
        case waitForClose
        /// Lets every step waiting for the gate, in any connection of the same ``Gates``, go on.
        case open(Int)
        case wait(Int)
    }

    /// What connections (of several servers, too) wait for each other with.
    final class Gates: Sendable {
        private let opened = Mutex<Set<Int>>([])
        private let changed = Signal()

        func open(_ gate: Int) {
            opened.withLock { _ = $0.insert(gate) }
            changed.broadcast()
        }

        /// Every gate, for a test that's over: a script the client never finished mustn't hold its threads.
        func openAll() { open(-1) }

        func wait(_ gate: Int) { changed.wait { opened.withLock { $0.contains(gate) || $0.contains(-1) } } }
    }

    enum Address: Sendable { case ipv4, ipv6, unix(path: String) }

    /// The port it listens on; 0 for a Unix-domain socket.
    let port: UInt16
    private let listener: Int32
    /// Written to when the server stops.
    private let wake: (read: Int32, write: Int32)
    private let gates: Gates
    private let records = Mutex<[[UInt8]]>([])
    private let running = Mutex(1)
    private let ended = Signal()

    struct Failure: Error { var call: String, code: Int32 }

    init(_ address: Address = .ipv4, gates: Gates = Gates()) throws {
        self.gates = gates
        let family = switch address { case .ipv4: AF_INET; case .ipv6: AF_INET6; case .unix: AF_UNIX }
        let listener = socket(family, SOCK_STREAM, 0)
        self.listener = listener
        guard listener >= 0 else { throw Failure(call: "socket", code: errno) }
        var bound: Int32 = -1
        switch address {
        case .ipv4:
            var name = sockaddr_in()
            name.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            name.sin_family = sa_family_t(AF_INET)
            name.sin_addr.s_addr = inet_addr("127.0.0.1")
            bound = Self.bind(listener, &name)
        case .ipv6:
            var name = sockaddr_in6()
            name.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            name.sin6_family = sa_family_t(AF_INET6)
            name.sin6_addr = in6addr_loopback
            bound = Self.bind(listener, &name)
        case let .unix(path):
            var name = sockaddr_un()
            name.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            name.sun_family = sa_family_t(AF_UNIX)
            precondition(path.utf8.count < MemoryLayout.size(ofValue: name.sun_path), "a Unix socket's path is too long")
            withUnsafeMutableBytes(of: &name.sun_path) { $0.copyBytes(from: path.utf8) }
            bound = Self.bind(listener, &name)
        }
        guard bound == 0 else { throw Failure(call: "bind", code: errno) }
        guard listen(listener, 64) == 0 else { throw Failure(call: "listen", code: errno) }
        if case .unix = address { port = 0 } else {
            // The port is in the same place for both families.
            var name = sockaddr_in6()
            var size = socklen_t(MemoryLayout<sockaddr_in6>.size)
            _ = withUnsafeMutablePointer(to: &name) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &size) } }
            port = UInt16(bigEndian: name.sin6_port)
        }
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { throw Failure(call: "pipe", code: errno) }
        wake = (ends[0], ends[1])
        _ = fcntl(listener, F_SETFL, O_NONBLOCK)
    }

    private static func bind<Name>(_ descriptor: Int32, _ name: inout Name) -> Int32 {
        withUnsafePointer(to: &name) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<Name>.size)) } }
    }

    /// Starts answering. The scripts come now rather than at `init`, so that they can name the server's port.
    func start(_ scripts: [[Step]]) {
        detach { [self] in
            accept(scripts)
            leave()
        }
    }

    /// Waits for every connection to end, and gives what each sent.
    ///
    /// The clients must be gone: a connection ends when its client does.
    func stop() -> [[UInt8]] {
        gates.openAll()
        close(wake.write)
        ended.wait { running.withLock { $0 == 0 } }
        close(wake.read)
        close(listener)
        return records.withLock { $0 }
    }

    // MARK: Threads

    private func detach(_ body: @escaping @Sendable () -> Void) {
        var thread: pthread_t?
        let work = Unmanaged.passRetained(Work(body))
        let code = pthread_create(&thread, nil, { context in
            Unmanaged<Work>.fromOpaque(context).takeRetainedValue().body()
            return nil
        }, work.toOpaque())
        precondition(code == 0, "pthread_create: \(code)")
        pthread_detach(thread!)
    }

    private final class Work: Sendable {
        let body: @Sendable () -> Void
        init(_ body: @escaping @Sendable () -> Void) { self.body = body }
    }

    private func leave() {
        running.withLock { $0 -= 1 }
        ended.broadcast()
    }

    private func accept(_ scripts: [[Step]]) {
        var stopping = false
        while true {
            let connection = Darwin.accept(listener, nil, nil)
            if connection >= 0 {
                let index = records.withLock { $0.append([]); return $0.count - 1 }
                running.withLock { $0 += 1 }
                detach { [self] in
                    var connection = Connection(descriptor: connection, gates: gates)
                    if index < scripts.count { connection.run(scripts[index]) }
                    Darwin.close(connection.descriptor)
                    records.withLock { $0[index] = connection.received }
                    leave()
                }
                continue
            }
            // Asked to stop, and nobody left in the queue.
            if stopping { return }
            var entries = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0), pollfd(fd: wake.read, events: Int16(POLLIN), revents: 0)]
            _ = poll(&entries, 2, -1)
            stopping = entries[1].revents != 0
        }
    }

    // MARK: A connection

    private struct Connection {
        let descriptor: Int32
        let gates: Gates
        /// Everything the client sent, and how much of it the steps have used.
        var received: [UInt8] = []
        var used = 0
        /// The last head read.
        var head = ArraySlice<UInt8>()

        init(descriptor: Int32, gates: Gates) {
            self.descriptor = descriptor
            self.gates = gates
            var on: Int32 = 1
            let size = socklen_t(MemoryLayout<Int32>.size)
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, size)
            setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &on, size)
            // Accepted sockets inherit the listener's flags on Darwin.
            _ = fcntl(descriptor, F_SETFL, 0)
        }

        mutating func run(_ steps: [Step]) {
            for step in steps {
                switch step {
                case .readRequest: if readHead() { readBody() }
                case .readHead: readHead()
                case .readBody: readBody()
                case let .read(count): read(count)
                case .readGreeting:
                    while received.count - used < 2 || received.count - used < 2 + Int(received[used + 1]) { guard receive() else { return } }
                    let end = used + 2 + Int(received[used + 1]), methods = received[(used + 2)..<end].filter { $0 != 1 }
                    received.replaceSubrange((used + 1)..<end, with: [UInt8(methods.count)] + methods)
                    read(2 + methods.count)
                case let .send(bytes): send(bytes[...])
                case let .sendInPieces(bytes, size):
                    for start in stride(from: 0, to: bytes.count, by: size) {
                        guard send(bytes[start..<min(start + size, bytes.count)]) else { break }
                    }
                case .echoBody: readBody(echoing: true)
                case .close:
                    shutdown(descriptor, SHUT_WR)
                    readToEnd()
                    return
                case .reset:
                    var linger = Darwin.linger(l_onoff: 1, l_linger: 0)
                    setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<Darwin.linger>.size))
                    return
                case .waitForClose:
                    readToEnd()
                    return
                case let .open(gate): gates.open(gate)
                case let .wait(gate): gates.wait(gate)
                }
            }
            readToEnd()
        }

        /// One `recv`: `false` at the end, or when the client reset the connection.
        private mutating func receive() -> Bool {
            let room = 64 << 10
            var isOpen = false
            received += [UInt8](unsafeUninitializedCapacity: room) { buffer, count in
                count = max(recv(descriptor, buffer.baseAddress, room, 0), 0)
                isOpen = count > 0
            }
            return isOpen
        }

        private mutating func readToEnd() { while receive() {} }

        @discardableResult private mutating func readHead() -> Bool {
            var searched = used
            while true {
                if let end = received.offset(of: [0x0D, 0x0A, 0x0D, 0x0A], from: searched) {
                    head = received[used..<(end + 4)]
                    used = end + 4
                    return true
                }
                searched = max(used, received.count - 3)
                guard receive() else { return false }
            }
        }

        private mutating func read(_ count: Int) {
            while received.count - used < count { guard receive() else { return } }
            let digits = received[used..<(used + count)].map { String($0 >> 4, radix: 16) + String($0 & 15, radix: 16) }.joined()
            let note = [UInt8]("BYTES \(digits)\r\n\r\n".utf8)
            received.replaceSubrange(used..<(used + count), with: note)
            used += note.count
        }

        @discardableResult private mutating func readBody(echoing: Bool = false) -> Bool {
            let head = RecordedHead(head)
            guard !head.isChunked else { return readChunks(echoing: echoing) }
            var left = head.contentLength
            while left > 0 {
                if used == received.count, !receive() { return false }
                let count = min(left, received.count - used)
                if echoing, !send(received[used..<(used + count)]) { return false }
                used += count
                left -= count
            }
            return true
        }

        private mutating func readChunks(echoing: Bool) -> Bool {
            while true {
                guard let line = readLine(), let size = Int(line.prefix { $0 != ";" }, radix: 16) else { return false }
                guard size > 0 else { break }
                while received.count - used < size + 2 { guard receive() else { return false } }
                if echoing, !send(received[used..<(used + size)]) { return false }
                used += size + 2
            }
            // Trailers, up to the empty line.
            while let line = readLine() { if line.isEmpty { return true } }
            return false
        }

        private mutating func readLine() -> String? {
            var searched = used
            while true {
                if let end = received.offset(of: [0x0D, 0x0A], from: searched) {
                    defer { used = end + 2 }
                    return String(decoding: received[used..<end], as: UTF8.self)
                }
                searched = max(used, received.count - 1)
                guard receive() else { return nil }
            }
        }

        @discardableResult private func send(_ bytes: ArraySlice<UInt8>) -> Bool {
            bytes.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = Darwin.send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
                    guard count > 0 else { return false }
                    sent += count
                }
                return true
            }
        }
    }
}

extension [UInt8] {
    /// Where `bytes` are first found, by `memmem`: the standard library's searches are unspecialized, and very slow, in a debug build.
    func offset(of bytes: [UInt8], from start: Int) -> Int? {
        withUnsafeBytes { all in
            guard start < all.count, let found = memmem(all.baseAddress! + start, all.count - start, bytes, bytes.count) else { return nil }
            return UnsafeRawPointer(found) - all.baseAddress!
        }
    }
}

/// What a request's head says about its body.
struct RecordedHead {
    var lines: [String]

    init(_ bytes: ArraySlice<UInt8>) {
        lines = String(decoding: bytes, as: UTF8.self).split(separator: "\r\n", omittingEmptySubsequences: true).map(String.init)
    }

    func value(_ name: String) -> String? {
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == name else { continue }
            return String(line[line.index(after: colon)...].drop { $0 == " " })
        }
        return nil
    }

    var contentLength: Int { value("content-length").flatMap { Int($0) } ?? 0 }
    var isChunked: Bool { value("transfer-encoding")?.lowercased().hasSuffix("chunked") ?? false }
}

/// A condition variable: threads wait until something is so, woken by whoever may have made it so.
final class Signal: @unchecked Sendable {
    private let mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
    private let condition = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)

    init() {
        pthread_mutex_init(mutex, nil)
        pthread_cond_init(condition, nil)
    }

    deinit {
        pthread_cond_destroy(condition)
        pthread_mutex_destroy(mutex)
        condition.deallocate()
        mutex.deallocate()
    }

    func broadcast() {
        pthread_mutex_lock(mutex)
        pthread_cond_broadcast(condition)
        pthread_mutex_unlock(mutex)
    }

    /// `isSo` is asked with the lock held, so nothing said after it was asked is missed.
    func wait(until isSo: () -> Bool) {
        pthread_mutex_lock(mutex)
        while !isSo() { pthread_cond_wait(condition, mutex) }
        pthread_mutex_unlock(mutex)
    }
}
