#if canImport(Darwin)
import Darwin

/// The IPv4 sockets this process has open, whoever opened them: for tests of what a client or a server does with its own, which it doesn't show.
public enum OpenSockets {
    /// Whether each socket is closed in programs that are started (`FD_CLOEXEC`): of those that ``descriptors(_:localPort:peerPort:)`` finds.
    public static func closedOnExec(_ type: Int32, localPort: UInt16? = nil, peerPort: UInt16? = nil) -> [Bool] {
        descriptors(type, localPort: localPort, peerPort: peerPort).map { fcntl($0, F_GETFD) & FD_CLOEXEC != 0 }
    }

    /// The sockets of one kind. (TCP and UDP count their ports apart: one's sockets may lead to the same number as the other's, and be another test's.)
    ///
    /// - Parameters:
    ///   - type: `SOCK_STREAM` or `SOCK_DGRAM`.
    ///   - localPort: Only those bound to it: a listener's, and what it accepted. `nil` for any.
    ///   - peerPort: Only those connected to it: a server's clients. `nil` for any.
    public static func descriptors(_ type: Int32, localPort: UInt16? = nil, peerPort: UInt16? = nil) -> [Int32] {
        (0..<min(getdtablesize(), 1 << 16)).filter { descriptor in
            var own: Int32 = 0, byteCount = socklen_t(MemoryLayout<Int32>.size)
            // Unsafe: `getsockopt` writes the value, the others an address. Safe: it's told the value's size, and `port` gives them room and says how much.
            return unsafe getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &own, &byteCount) == 0 && own == type
                && (localPort == nil || port(descriptor, getsockname) == localPort) && (peerPort == nil || port(descriptor, getpeername) == peerPort)
        }
    }

    /// What each descriptor of a program is, by its number: `PROX_FDTYPE_VNODE` for a file, `PROX_FDTYPE_SOCKET`, `PROX_FDTYPE_KQUEUE`, …
    public static func kinds(in process: Int32) -> [Int32: Int32] {
        var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: 4096)
        // Unsafe: the system writes one entry for each. Safe: it's told how many bytes there are, and says how many it wrote.
        let byteCount = entries.withUnsafeMutableBytes { unsafe proc_pidinfo(process, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        return Dictionary(uniqueKeysWithValues: entries.prefix(max(Int(byteCount), 0) / MemoryLayout<proc_fdinfo>.stride).map { ($0.proc_fd, Int32($0.proc_fdtype)) })
    }

    private static func port(_ descriptor: Int32, _ name: (Int32, UnsafeMutablePointer<sockaddr>?, UnsafeMutablePointer<socklen_t>?) -> Int32) -> UInt16? {
        var storage = sockaddr_storage(), byteCount = socklen_t(MemoryLayout<sockaddr_storage>.size)
        return withUnsafeMutableBytes(of: &storage) { bytes in
            // Unsafe: the system writes the address, which is then read as IPv4's. Safe: it's told the room, which is any address's, and the family is looked at first.
            let address = unsafe bytes.baseAddress!.assumingMemoryBound(to: sockaddr.self)
            guard unsafe name(descriptor, address, &byteCount) == 0, unsafe address.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
            return unsafe UInt16(bigEndian: bytes.load(as: sockaddr_in.self).sin_port)
        }
    }
}
#endif
