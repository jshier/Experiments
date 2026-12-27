public import Bytes
internal import Darwin

/// Bytes to and from a connected socket, by one system call each.
public enum SocketCalls {
    /// One `send`, or `sendmsg`, of `head` and then `body`. No `SIGPIPE`, whatever the socket's options say.
    ///
    /// - Parameter flags: What the system is told besides `MSG_NOSIGNAL`.
    /// - Returns: How many bytes the system took; -1 with `errno`.
    public static func send(_ head: RawSpan, _ body: RawSpan = RawSpan(), to descriptor: Int32, _ flags: Int32 = 0) -> Int {
        let flags = MSG_NOSIGNAL | flags
        // Unsafe: `send` and `sendmsg` read the spans. Safe: they're given their sizes, two vectors for two spans, and both are borrowed for the call, which
        // never writes through them.
        guard body.byteCount > 0 else { return head.withUnsafeBytes { unsafe Darwin.send(descriptor, $0.baseAddress, $0.count, flags) } }
        return head.withUnsafeBytes { head in
            body.withUnsafeBytes { body in
                var vectors = unsafe (iovec(iov_base: UnsafeMutableRawPointer(mutating: head.baseAddress), iov_len: head.count),
                                      iovec(iov_base: UnsafeMutableRawPointer(mutating: body.baseAddress), iov_len: body.count))
                return withUnsafeMutablePointer(to: &vectors) { vectors in
                    unsafe vectors.withMemoryRebound(to: iovec.self, capacity: 2) { vectors in
                        var message = unsafe msghdr(msg_name: nil, msg_namelen: 0, msg_iov: vectors, msg_iovlen: 2, msg_control: nil, msg_controllen: 0, msg_flags: 0)
                        return unsafe sendmsg(descriptor, &message, flags)
                    }
                }
            }
        }
    }
}

public extension ByteBuffer {
    /// One `recv` into the free space at the buffer's end.
    ///
    /// - Parameters:
    ///   - byteCount: The most to receive, for which there must be room; `nil` for as much as there's room for.
    ///   - flags: What the system is told: `MSG_DONTWAIT`, `MSG_WAITALL`.
    /// - Returns: How many bytes came; 0 when the other end has finished sending; -1 with `errno`.
    mutating func receive(from descriptor: Int32, atMost byteCount: Int? = nil, _ flags: Int32 = 0) -> Int {
        var result = 0
        withFreeCapacity(byteCount: byteCount) { span, written in
            // Unsafe: `recv` writes at most the span's size into it. Safe: that's the size it's given.
            result = span.withUnsafeMutableBytes { unsafe recv(descriptor, $0.baseAddress!, $0.count, flags) }
            written = Swift.max(result, 0)
        }
        return result
    }
}
