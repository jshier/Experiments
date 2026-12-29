#if canImport(Darwin)
import Darwin
import Synchronization

/// The part every small server of a test or a benchmark has in common: a listening socket on this machine's loopback interface (port 0: one nobody has) or at a
/// Unix-domain path, a thread that accepts, a thread for each connection, and an orderly end.
///
/// Plain sockets and threads: nothing here waits for Swift's thread pool, which tests fill, and nothing sleeps.
public final class LoopbackServer: Sendable {
    public enum Address: Sendable { case ipv4, ipv6, unix(path: String) }

    /// A call that failed, and `errno`.
    public struct Failure: Error {
        public var call: String, code: Int32

        public init(call: String, code: Int32) { (self.call, self.code) = (call, code) }
    }

    /// The port it listens on; 0 for a Unix-domain socket.
    public let port: UInt16
    private let listener: Int32
    /// Written to when the server stops.
    private let wake: (read: Int32, write: Int32)
    private let running = Mutex(0)
    private let ended = Signal()

    /// Listens: clients can connect from now on, and are answered once it's started.
    public init(_ address: Address = .ipv4, port: UInt16 = 0) throws(Failure) {
        let family = switch address { case .ipv4: AF_INET; case .ipv6: AF_INET6; case .unix: AF_UNIX }
        let listener = socket(family, SOCK_STREAM, 0)
        guard listener >= 0 else { throw Failure(call: "socket", code: errno) }
        if port != 0 {
            // (One whose last user's connections aren't forgotten yet.)
            var on: Int32 = 1
            // Unsafe: an option read from a number. Safe: it's of the size given.
            unsafe setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        do throws(Failure) {
            var bound: Int32 = -1
            switch address {
            case .ipv4:
                var name = sockaddr_in()
                name.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                name.sin_family = sa_family_t(AF_INET)
                name.sin_port = port.bigEndian
                name.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
                bound = Self.bind(listener, &name)
            case .ipv6:
                var name = sockaddr_in6()
                name.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                name.sin6_family = sa_family_t(AF_INET6)
                name.sin6_port = port.bigEndian
                name.sin6_addr = in6addr_loopback
                bound = Self.bind(listener, &name)
            case let .unix(path):
                var name = sockaddr_un()
                name.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
                name.sun_family = sa_family_t(AF_UNIX)
                precondition(path.utf8.count < MemoryLayout.size(ofValue: name.sun_path), "A Unix socket's path is too long")
                // Unsafe: the path's array as bytes. Safe: the path fits, with the zero after it that's there already.
                withUnsafeMutableBytes(of: &name.sun_path) { unsafe $0.copyBytes(from: path.utf8) }
                bound = Self.bind(listener, &name)
            }
            guard bound == 0 else { throw Failure(call: "bind", code: errno) }
            // (Connections have it from the listener. Asked of one that was reset already, it fails, and the next write ends the process.)
            var on: Int32 = 1
            // Unsafe: an option read from a number. Safe: it's of the size given.
            unsafe setsockopt(listener, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            guard listen(listener, 128) == 0 else { throw Failure(call: "listen", code: errno) }
            if case .unix = address { self.port = 0 } else {
                // The port is in the same place for both families.
                var name = sockaddr_in6(), size = socklen_t(MemoryLayout<sockaddr_in6>.size)
                // Unsafe: a name seen as any family's. Safe: `getsockname` writes `size` bytes at most, which are there.
                _ = withUnsafeMutablePointer(to: &name) { unsafe $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { unsafe getsockname(listener, $0, &size) } }
                self.port = UInt16(bigEndian: name.sin6_port)
            }
            var ends: [Int32] = [0, 0]
            // Unsafe: C writes two descriptors into the array. Safe: it has two places.
            guard unsafe pipe(&ends) == 0 else { throw Failure(call: "pipe", code: errno) }
            wake = (ends[0], ends[1])
        } catch {
            close(listener)
            throw error
        }
        self.listener = listener
        // (Someone in the queue may be gone by the time it's accepted.)
        _ = fcntl(listener, F_SETFL, O_NONBLOCK)
    }

    private static func bind<Name>(_ descriptor: Int32, _ name: inout Name) -> Int32 {
        // Unsafe: a socket's name seen as any family's. Safe: `bind` is given its size, and only reads it.
        withUnsafePointer(to: &name) { unsafe $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { unsafe Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<Name>.size)) } }
    }

    /// Starts accepting.
    ///
    /// - Parameter serve: Called for each connection on a thread of its own, with a blocking socket that has no delay and raises no `SIGPIPE`, closed
    ///   afterwards; and with how many came before it.
    public func start(_ serve: @escaping @Sendable (_ connection: Int32, _ index: Int) -> Void) {
        detach { [self] in accept(serve) }
    }

    /// Accepts no more, waits for every connection's thread to end, and lets go of the port. Once.
    ///
    /// The clients must be gone, if `serve` waits for that.
    public func stop() {
        close(wake.write)
        ended.wait { running.withLock { $0 == 0 } }
        close(wake.read)
        close(listener)
    }

    private func detach(_ body: @escaping @Sendable () -> Void) {
        running.withLock { $0 += 1 }
        Self.detach { [self] in
            body()
            running.withLock { $0 -= 1 }
            ended.broadcast()
        }
    }

    private func accept(_ serve: @escaping @Sendable (Int32, Int) -> Void) {
        var isStopping = false, count = 0
        while true {
            let connection = Darwin.accept(listener, nil, nil)
            if connection >= 0 {
                let index = count
                count += 1
                var on: Int32 = 1
                let size = socklen_t(MemoryLayout<Int32>.size)
                // Unsafe: an option read from a number. Safe: it's of the size given.
                unsafe setsockopt(connection, IPPROTO_TCP, TCP_NODELAY, &on, size)
                // Accepted sockets inherit the listener's flags on Darwin.
                _ = fcntl(connection, F_SETFL, 0)
                detach {
                    serve(connection, index)
                    close(connection)
                }
                continue
            }
            // Asked to stop, and nobody left in the queue.
            if isStopping { return }
            var entries = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0), pollfd(fd: wake.read, events: Int16(POLLIN), revents: 0)]
            // Unsafe: `poll` reads and writes the entries. Safe: there are two.
            _ = unsafe poll(&entries, 2, -1)
            isStopping = entries[1].revents != 0
        }
    }

    // MARK: Threads

    private final class Work: Sendable {
        let body: @Sendable () -> Void
        init(_ body: @escaping @Sendable () -> Void) { self.body = body }
    }

    /// Runs `body` on a thread of its own.
    public static func detach(_ body: @escaping @Sendable () -> Void) {
        // Unsafe: C passes the closure on as a pointer. Safe: it's retained here, and released once, by the thread.
        let work = unsafe Unmanaged.passRetained(Work(body))
        var thread: pthread_t?
        let code = unsafe pthread_create(&thread, nil, { context in
            unsafe Unmanaged<Work>.fromOpaque(context).takeRetainedValue().body()
            return nil
        }, work.toOpaque())
        precondition(code == 0, "pthread_create: \(code)")
        // (Made: there is one.)
        unsafe pthread_detach(thread!)
    }
}

/// A condition variable: threads wait until something is so, woken by whoever may have made it so.
@safe public final class Signal: @unchecked Sendable {
    // Unsafe: C's lock and condition, which mustn't move. Safe: theirs from `init` to `deinit`, and used only by the calls made for them.
    private let mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
    private let condition = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)

    public init() {
        unsafe pthread_mutex_init(mutex, nil)
        unsafe pthread_cond_init(condition, nil)
    }

    deinit {
        unsafe pthread_cond_destroy(condition)
        unsafe pthread_mutex_destroy(mutex)
        unsafe condition.deallocate()
        unsafe mutex.deallocate()
    }

    public func broadcast() {
        unsafe pthread_mutex_lock(mutex)
        unsafe pthread_cond_broadcast(condition)
        unsafe pthread_mutex_unlock(mutex)
    }

    /// `isSo` is asked with the lock held, so nothing said after it was asked is missed.
    public func wait(until isSo: () -> Bool) {
        unsafe pthread_mutex_lock(mutex)
        while !isSo() { unsafe pthread_cond_wait(condition, mutex) }
        unsafe pthread_mutex_unlock(mutex)
    }
}
#endif
