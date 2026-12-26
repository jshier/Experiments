public import Darwin

/// What a socket can be told, and asked. Nothing here throws: `errno` says why something was refused.
@safe
public enum SocketOptions {
    /// `setsockopt`, for an option that's an `int`.
    ///
    /// - Returns: Whether the system took it.
    @discardableResult
    public static func set(_ descriptor: Int32, _ level: Int32, _ name: Int32, _ value: Int32) -> Bool { setValue(descriptor, level, name, bytesOf: value) }

    /// `setsockopt`, for an option that's something else: a `timeval`, a `UInt64`, a byte, an address. The system is told the value's own size, and refuses some that
    /// are too long, so that the type must be the option's.
    ///
    /// - Returns: Whether the system took it.
    @discardableResult @export(implementation)
    public static func setValue<Value: BitwiseCopyable>(_ descriptor: Int32, _ level: Int32, _ name: Int32, bytesOf value: Value) -> Bool {
        withUnsafeBytes(of: value) { bytes in
            // Unsafe: `setsockopt` reads the value. Safe: it's given its size.
            unsafe setsockopt(descriptor, level, name, bytes.baseAddress!, socklen_t(bytes.count)) == 0
        }
    }

    /// Turns something on or off, which C does with an `int`.
    @discardableResult
    public static func set(_ descriptor: Int32, _ level: Int32, _ name: Int32, _ isOn: Bool) -> Bool { set(descriptor, level, name, isOn ? 1 : 0) }

    /// `getsockopt`, for an option that's an `int`.
    public static func value(_ descriptor: Int32, _ level: Int32, _ name: Int32) -> Int32? {
        var value: Int32 = 0, byteCount = socklen_t(MemoryLayout<Int32>.size)
        // Unsafe: `getsockopt` writes the value. Safe: it's told its size.
        return unsafe getsockopt(descriptor, level, name, &value, &byteCount) == 0 ? value : nil
    }

    /// What went wrong with the socket since that was last asked (`SO_ERROR`), such as how a connection under way ended; 0 for nothing. If it can't be asked, why not.
    public static func takeError(_ descriptor: Int32) -> Int32 { value(descriptor, SOL_SOCKET, SO_ERROR) ?? errno }

    /// The byte of the IP header that says what each packet asks of the network: IPv4's type of service, IPv6's traffic class.
    ///
    /// - Parameter family: The socket's: one option is set, which for an IPv6 socket says nothing of the packets it sends to IPv4 addresses.
    @discardableResult
    public static func setTrafficClass(_ descriptor: Int32, _ family: Int32, _ value: Int32) -> Bool {
        family == AF_INET6 ? set(descriptor, IPPROTO_IPV6, IPV6_TCLASS, value) : set(descriptor, IPPROTO_IP, IP_TOS, value)
    }

    /// Keeps to one network interface, by its number (`if_nametoindex`); 0 for any.
    @discardableResult
    public static func bind(_ descriptor: Int32, _ family: Int32, toInterface index: UInt32) -> Bool {
        family == AF_INET6 ? setValue(descriptor, IPPROTO_IPV6, IPV6_BOUND_IF, bytesOf: index) : setValue(descriptor, IPPROTO_IP, IP_BOUND_IF, bytesOf: index)
    }

    /// Whether calls that would wait fail with `EAGAIN` instead. (Any descriptor's, whose other flags stay as they are.)
    @discardableResult
    public static func setNonblocking(_ descriptor: Int32, _ isNonblocking: Bool) -> Bool {
        // `FIONBIO`, a macro that Swift doesn't import: one call, where `fcntl` needs one to read the flags and one to write them.
        let request: UInt = 0x8004_667E
        var isOn: Int32 = isNonblocking ? 1 : 0
        // Unsafe: `ioctl` reads the value. Safe: the request's own size is an `int`'s.
        return unsafe ioctl(descriptor, request, &isOn) == 0
    }

    /// Keeps programs that this one starts from having it too.
    @discardableResult
    public static func setCloseOnExec(_ descriptor: Int32) -> Bool { fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 }
}
