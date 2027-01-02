internal import Darwin

/// Makes descriptors that the programs this one starts don't get: a socket or a pipe's end that a child process has too stays open after it's closed here.
/// The other side then waits for an end that doesn't come.
///
/// Darwin has no `SOCK_CLOEXEC`, `accept4`, or `pipe2`, which would do it in one call, so a child that another thread starts between the two calls still gets
/// the descriptor, unless it's started with `POSIX_SPAWN_CLOEXEC_DEFAULT`. Nor does an accepted socket have the flag from its listener, as it has other options.
///
/// What a socket needs besides is ``SocketOptions``' to set.
@safe
public enum Descriptors {
    /// `socket`.
    ///
    /// - Parameters:
    ///   - family: `AF_INET`, `AF_INET6`, `AF_UNIX`.
    ///   - type: `SOCK_STREAM`, `SOCK_DGRAM`, `SOCK_RAW`.
    ///   - transport: `IPPROTO_ICMP` and the like; 0 for the type's own.
    /// - Returns: `nil` with `errno`.
    public static func openSocket(_ family: Int32, _ type: Int32, _ transport: Int32 = 0) -> Int32? { closedOnExec(socket(family, type, transport)) }

    /// `accept`.
    ///
    /// - Returns: `nil` with `errno`: `EAGAIN` where nobody waits, for a listener that doesn't block.
    public static func acceptSocket(from listener: Int32) -> Int32? {
        closedOnExec(accept(listener, nil, nil))
    }

    /// `pipe`.
    ///
    /// - Returns: `nil` with `errno`.
    public static func openPipe() -> (reader: Int32, writer: Int32)? {
        var ends: (reader: Int32, writer: Int32) = (-1, -1)
        // Unsafe: `pipe` writes two descriptors. Safe: a pair of `Int32` is that array.
        guard withUnsafeMutableBytes(of: &ends, { unsafe pipe($0.baseAddress!.assumingMemoryBound(to: Int32.self)) }) == 0 else { return nil }
        SocketOptions.setCloseOnExec(ends.reader)
        SocketOptions.setCloseOnExec(ends.writer)
        return ends
    }

    /// `socketpair`: two stream sockets connected to each other.
    ///
    /// - Returns: `nil` with `errno`.
    public static func openPair() -> (Int32, Int32)? {
        var ends: (Int32, Int32) = (-1, -1)
        // Unsafe: `socketpair` writes two descriptors. Safe: a pair of `Int32` is that array.
        guard withUnsafeMutableBytes(of: &ends, { unsafe socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress!.assumingMemoryBound(to: Int32.self)) }) == 0 else { return nil }
        SocketOptions.setCloseOnExec(ends.0)
        SocketOptions.setCloseOnExec(ends.1)
        return ends
    }

    private static func closedOnExec(_ descriptor: Int32) -> Int32? {
        guard descriptor >= 0 else { return nil }
        SocketOptions.setCloseOnExec(descriptor)
        return descriptor
    }
}
