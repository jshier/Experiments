internal import Bytes
public import Darwin

/// Names' addresses, from the system: `getaddrinfo`, which blocks, and can be left behind when that takes too long.
public enum NameLookup {
    /// Why a name has no addresses.
    public enum Failure: Error {
        /// There are none, for the reason `getaddrinfo` gives (`EAI_NONAME`; see ``NameLookup/message(for:)``).
        case notFound(Int32)
        case timedOut
    }

    /// `name`'s addresses, in the order to try them.
    ///
    /// - Parameters:
    ///   - name: A name or a numeric address; empty for any of this machine's, to listen on.
    ///   - family: `AF_INET`, `AF_INET6`, or `AF_UNSPEC` for both.
    ///   - isNumeric: Whether only a numeric address will do, which asks nobody.
    ///   - deadline: When to stop waiting. With one the lookup has a thread of its own, which goes on until the system answers.
    public static func addresses(of name: [UInt8], port: UInt16, family: Int32 = AF_UNSPEC, isNumeric: Bool = false, deadline: Deadline = .none) throws(Failure) -> [SocketAddress] {
        let lookup = Lookup(name, port: port, family: family, flags: name.isEmpty ? AI_PASSIVE : isNumeric ? AI_NUMERICHOST : 0)
        if !deadline.isNone, !isNumeric, let call = BlockingCall({ lookup.run() }) {
            guard waitUntilReady(call.descriptor, for: Int16(POLLIN), deadline) != 0 else { throw .timedOut }
        } else {
            lookup.run()
        }
        guard !lookup.found.isEmpty else { throw .notFound(lookup.error) }
        return lookup.found
    }

    /// What the system says about ``Failure/notFound(_:)``'s number.
    public static func message(for error: Int32) -> String {
        // Unsafe: C's text for the number. Safe: static, and ends in a zero.
        unsafe gai_strerror(error).map { unsafe String(cString: $0) } ?? ""
    }

    /// A lookup, which outlives the wait for it when that ends first.
    private final class Lookup: @unchecked Sendable {
        let name: [CChar], port: UInt16, family: Int32, flags: Int32
        /// Written by a ``BlockingCall``, and read only when that's done (hence `@unchecked`).
        var found: [SocketAddress] = [], error = EAI_NONAME

        init(_ name: [UInt8], port: UInt16, family: Int32, flags: Int32) {
            self.name = name.map(CChar.init(bitPattern:)) + [0]
            self.port = port
            self.family = family
            self.flags = flags
        }

        func run() {
            // Unsafe: a structure with pointers, all nil. Safe: `getaddrinfo` reads only the fields set here.
            var hints = unsafe addrinfo()
            unsafe hints.ai_flags = flags
            unsafe hints.ai_family = family
            unsafe hints.ai_socktype = SOCK_STREAM
            var list: UnsafeMutablePointer<addrinfo>?, service: [CChar] = [0x30, 0]
            // Unsafe: C's list of addresses, read and freed here. Safe: the name ends in a zero, and each entry's address is as
            // long as the entry says. (A service is needed only where there's no name.)
            error = name.withUnsafeBufferPointer { name in
                unsafe name.count == 1 ? getaddrinfo(nil, &service, &hints, &list) : getaddrinfo(name.baseAddress!, nil, &hints, &list)
            }
            guard error == 0 else { return }
            defer { unsafe freeaddrinfo(list) }
            var next = unsafe list
            while let entry = unsafe next {
                if let address = unsafe entry.pointee.ai_addr {
                    found.append(unsafe SocketAddress(address, byteCount: entry.pointee.ai_addrlen, port: port))
                }
                unsafe next = entry.pointee.ai_next
            }
        }
    }
}

/// Waits for `events` on a descriptor.
///
/// - Returns: The events that came (`POLLHUP` and `POLLERR` too), 0 when the deadline passed first.
public func waitUntilReady(_ descriptor: Int32, for events: Int16, _ deadline: Deadline) -> Int16 {
    var entry = pollfd(fd: descriptor, events: events, revents: 0)
    while true {
        // Unsafe: `poll` reads and writes the one entry given. Safe: its count is 1.
        let count = unsafe poll(&entry, 1, deadline.pollTimeout)
        if count > 0 { return entry.revents }
        if count == 0 || errno != EINTR { return 0 }
    }
}

/// Waits until one of some descriptors has something to read, or has ended: with `select`, the only call here that hears of what's written to a named pipe while
/// it waits. (`kevent`, and `poll`, which is made of it, look at one only when they begin.)
///
/// (Descriptors from 1,024 on, which `select` can't take, wait with `poll` after all.)
///
/// - Returns: Which have; none when the deadline passed first or a signal came.
public func waitUntilReadable(_ descriptors: [Int32], _ deadline: Deadline) -> [Bool] {
    guard descriptors.allSatisfy({ 0..<FD_SETSIZE ~= $0 }) else {
        var entries = descriptors.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        // Unsafe: `poll` reads and writes the entries. Safe: it's given their number.
        guard unsafe poll(&entries, nfds_t(entries.count), deadline.pollTimeout) > 0 else { return descriptors.map { _ in false } }
        return entries.map { $0.revents != 0 }
    }
    var set = fd_set(), timeout = timeval()
    // (Whole words, little-endian: a descriptor's bit is that of its byte.) Unsafe: bytes by index. Safe: no descriptor is outside the set, as was just seen.
    withUnsafeMutableBytes(of: &set) { bytes in for descriptor in descriptors { unsafe bytes[Int(descriptor) >> 3] |= 1 << UInt8(descriptor & 7) } }
    if !deadline.isNone {
        let current = now(), left = deadline.time > current ? deadline.time - current : 0
        timeout = timeval(tv_sec: Int(min(left / 1_000_000_000, 86400)), tv_usec: Int32(left % 1_000_000_000 / 1000))
    }
    // Unsafe: `select` reads and writes the set, and reads the time. Safe: each is the type it takes, and no descriptor is outside the set.
    let count = withUnsafePointer(to: &timeout) { unsafe select((descriptors.max() ?? -1) + 1, &set, nil, nil, deadline.isNone ? nil : UnsafeMutablePointer(mutating: $0)) }
    guard count > 0 else { return descriptors.map { _ in false } }
    return withUnsafeBytes(of: &set) { bytes in descriptors.map { unsafe bytes[Int($0) >> 3] >> UInt8($0 & 7) & 1 != 0 } }
}
