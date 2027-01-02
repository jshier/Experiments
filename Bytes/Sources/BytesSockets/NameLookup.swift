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
        let lookup = Lookup(name, port: port, family: family, flags: name.isEmpty ? AI_PASSIVE : isNumeric ? AI_NUMERICHOST : 0), answer: Lookup.Answer
        if !deadline.isNone, !isNumeric, let call = BlockingCall({ lookup.run() }) {
            guard waitUntilReady(call.descriptor, for: Int16(POLLIN), deadline) != 0 else { throw .timedOut }
            answer = call.takeResult()!
        } else {
            answer = lookup.run()
        }
        guard !answer.found.isEmpty else { throw .notFound(answer.error) }
        return answer.found
    }

    /// What the system says about ``Failure/notFound(_:)``'s number.
    public static func message(for error: Int32) -> String {
        // Unsafe: C's text for the number. Safe: static, and ends in a zero.
        unsafe gai_strerror(error).map { unsafe String(cString: $0) } ?? ""
    }

    /// A lookup, which outlives the wait for it when that ends first.
    private struct Lookup: Sendable {
        struct Answer: Sendable { var found: [SocketAddress] = [], error = EAI_NONAME }

        let name: [CChar], port: UInt16, family: Int32, flags: Int32

        init(_ name: [UInt8], port: UInt16, family: Int32, flags: Int32) {
            self.name = name.map(CChar.init(bitPattern:)) + [0]
            self.port = port
            self.family = family
            self.flags = flags
        }

        func run() -> Answer {
            var answer = Answer()
            // Unsafe: a structure with pointers, all nil. Safe: `getaddrinfo` reads only the fields set here.
            var hints = unsafe addrinfo()
            unsafe hints.ai_flags = flags
            unsafe hints.ai_family = family
            unsafe hints.ai_socktype = SOCK_STREAM
            var list: UnsafeMutablePointer<addrinfo>?, service: [CChar] = [0x30, 0]
            // Unsafe: C's list of addresses, read and freed here. Safe: the name ends in a zero, and each entry's address is as
            // long as the entry says. (A service is needed only where there's no name.)
            answer.error = name.withUnsafeBufferPointer { name in
                unsafe name.count == 1 ? getaddrinfo(nil, &service, &hints, &list) : getaddrinfo(name.baseAddress!, nil, &hints, &list)
            }
            guard answer.error == 0 else { return answer }
            defer { unsafe freeaddrinfo(list) }
            var next = unsafe list
            while let entry = unsafe next {
                if let address = unsafe entry.pointee.ai_addr {
                    answer.found.append(unsafe SocketAddress(address, byteCount: entry.pointee.ai_addrlen, port: port))
                }
                unsafe next = entry.pointee.ai_next
            }
            return answer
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
/// it waits, and of its end at all. (`kevent`, and `poll`, which is made of it, see what's in one when they begin, and never that its last writer has gone.)
///
/// - Parameter descriptors: Any number of any value; negative ones are passed over.
/// - Returns: Which have; none when the deadline passed first or a signal came.
public func waitUntilReadable(_ descriptors: [Int32], _ deadline: Deadline) -> [Bool] {
    let last = max(descriptors.max() ?? -1, -1)
    // A bit for each descriptor, in whole words, as C's `fd_set` has them (but of any size): a descriptor's is that of its byte, as words are little-endian.
    var set = [UInt64](repeating: 0, count: Int(max(last, 0)) / 64 + 1), timeout = timeval()
    for descriptor in descriptors where descriptor >= 0 { set[Int(descriptor) / 64] |= 1 << UInt64(descriptor % 64) }
    if !deadline.isNone {
        let current = now(), left = deadline.time > current ? deadline.time - current : 0
        timeout = timeval(tv_sec: Int(min(left / 1_000_000_000, 86400)), tv_usec: Int32(left % 1_000_000_000 / 1000))
    }
    // Unsafe: C reads and writes the set, and reads the time. Safe: the set has a bit for each descriptor below the number it's told, and both are only used for the call.
    let count = withUnsafeMutablePointer(to: &timeout) { timeout in set.withUnsafeMutableBytes { unsafe selectAny(last + 1, $0.baseAddress!, nil, nil, deadline.isNone ? nil : timeout) } }
    guard count > 0 else { return descriptors.map { _ in false } }
    return descriptors.map { $0 >= 0 && set[Int($0) / 64] >> UInt64($0 % 64) & 1 != 0 }
}

/// `select` for any number of descriptors: what C has by that name with `_DARWIN_UNLIMITED_SELECT`. The usual one refuses those from 1,024 on.
@_extern(c, "select$DARWIN_EXTSN")
private func selectAny(
    _ count: Int32, _ reading: UnsafeMutableRawPointer?, _ writing: UnsafeMutableRawPointer?, _ failing: UnsafeMutableRawPointer?, _ timeout: UnsafeMutablePointer<timeval>?
) -> Int32
