import BytesSockets
import Darwin
import Synchronization

/// Sockets on the loopback interface, closed with their owner.
package final class Socket {
    package let descriptor: Int32

    package init(owning descriptor: Int32) {
        self.descriptor = descriptor
        // A read that nothing answers is a failure, not a hang.
        var limit = timeval(tv_sec: 20, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        // A closed connection is an error to see, not the end of the tests.
        var isOn: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &isOn, 4)
    }

    deinit { close(descriptor) }

    private static let nextPort = Atomic(Int.random(in: 0..<20000))

    /// A port of this machine that nobody has, for TCP and UDP, or the first of so many in a row; each is given out once.
    ///
    /// They're below those that the system hands out, so that nobody else has one by the time it's used.
    package static func freePort(_ count: Int = 1) -> Int? {
        for _ in 0..<1000 {
            let first = 20000 + nextPort.add(count, ordering: .relaxed).oldValue % 25000
            if (first..<(first + count)).allSatisfy({ bound(SOCK_STREAM, port: UInt16($0)) != nil && bound(SOCK_DGRAM, port: UInt16($0)) != nil }) { return first }
        }
        return nil
    }

    package var port: UInt16 { UInt16(SocketAddress.described(descriptor, peer: false).port) }

    /// One that has a port of 127.0.0.1's; the system's choice for 0. `nil` if it's taken.
    package static func bound(_ type: Int32, port: UInt16 = 0) -> Socket? {
        let own = Socket(owning: Darwin.socket(AF_INET, type, 0))
        guard SocketAddress.loopback(v6: false, port: port).withAddress({ bind(own.descriptor, $0, $1) }) == 0 else { return nil }
        return own
    }

    package static func connected(_ type: Int32, to port: UInt16) -> Socket? {
        let own = Socket(owning: Darwin.socket(AF_INET, type, 0))
        guard SocketAddress.loopback(v6: false, port: port).withAddress({ connect(own.descriptor, $0, $1) }) == 0 else { return nil }
        return own
    }

    /// Two ends of a TCP connection.
    package static func pair() -> (Socket, Socket)? {
        guard let listener = bound(SOCK_STREAM), listen(listener.descriptor, 1) == 0, let first = connected(SOCK_STREAM, to: listener.port) else { return nil }
        let second = accept(listener.descriptor, nil, nil)
        return second < 0 ? nil : (first, Socket(owning: second))
    }

    /// Two UDP sockets connected to each other.
    package static func datagramPair() -> (Socket, Socket)? {
        guard let first = bound(SOCK_DGRAM), let second = bound(SOCK_DGRAM) else { return nil }
        for (own, other) in [(first, second), (second, first)] {
            guard SocketAddress.loopback(v6: false, port: other.port).withAddress({ connect(own.descriptor, $0, $1) }) == 0 else { return nil }
        }
        return (first, second)
    }

    /// Sends all of `bytes`; whether that went well.
    @discardableResult
    package func send(_ bytes: [UInt8]) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let count = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress! + sent, $0.count - sent) }
            guard count > 0 else { return false }
            sent += count
        }
        return true
    }

    /// Reads up to `count` bytes: fewer only where the other end has finished. Waits at most 20 seconds for each piece.
    package func receive(_ count: Int = .max) -> [UInt8] {
        var result: [UInt8] = []
        while result.count < count {
            guard waitUntilReady(descriptor, for: Int16(POLLIN), Deadline(after: 20_000_000_000, from: now())) != 0 else { break }
            let room = min(count - result.count, 64 << 10)
            let bytes = [UInt8](unsafeUninitializedCapacity: room) { buffer, count in count = max(read(descriptor, buffer.baseAddress!, room), 0) }
            if bytes.isEmpty { break }
            result += bytes
        }
        return result
    }
}

/// Starts a thread.
///
/// - Returns: What waits for its end, once; `nil` when there's no thread.
package func startThread(_ body: sending @escaping () -> Void) -> (() -> Void)? {
    guard let thread = JoinableThread(body) else { return nil }
    let holder = Holder(thread)
    return { holder.thread.take()?.join() }
}

private final class Holder {
    var thread: JoinableThread?
    init(_ thread: consuming JoinableThread) { self.thread = consume thread }
}
