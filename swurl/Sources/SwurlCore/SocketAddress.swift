internal import Bytes
internal import Darwin

/// An IPv4, IPv6, or Unix-domain address.
@safe
struct SocketAddress: Sendable {
    private var storage = sockaddr_storage()
    private(set) var byteCount = socklen_t(0)

    var family: Int32 { Int32(storage.ss_family) }

    /// 127.0.0.0/8 or ::1.
    var isLoopback: Bool {
        unsafe withAddress { address, _ in
            // Unsafe: reads the structure the family names. Safe: `storage` is as large as any.
            switch family {
            case AF_INET:
                unsafe UnsafeRawPointer(address).load(as: sockaddr_in.self).sin_addr.s_addr & 0xFF == 127
            case AF_INET6:
                unsafe UnsafeRawPointer(address).load(as: sockaddr_in6.self).sin6_addr.__u6_addr.__u6_addr8.15 == 1
                    && UnsafeRawPointer(address).load(fromByteOffset: 8, as: UInt64.self) == 0
            default: false
            }
        }
    }

    /// fe80::/10.
    var isLinkLocal: Bool {
        guard family == AF_INET6 else { return false }
        return unsafe withAddress { address, _ in
            // Unsafe: reads the structure the family names. Safe: `storage` is as large as any.
            let bytes = unsafe UnsafeRawPointer(address).load(as: sockaddr_in6.self).sin6_addr.__u6_addr.__u6_addr8
            return bytes.0 == 0xFE && bytes.1 & 0xC0 == 0x80
        }
    }

    /// Copies an address the system made, with `port` in place of its own.
    init(_ address: UnsafePointer<sockaddr>, byteCount: socklen_t, port: UInt16) {
        self.byteCount = Swift.min(byteCount, socklen_t(MemoryLayout<sockaddr_storage>.size))
        let count = Int(self.byteCount)
        // Unsafe: a copy of the caller's `byteCount` bytes. Safe: no more than the storage holds.
        withUnsafeMutableBytes(of: &storage) { unsafe $0.copyMemory(from: UnsafeRawBufferPointer(start: address, count: count)) }
        setPort(port)
    }

    /// A numeric address, or `nil` if `host` isn't one. A scope (`fe80::1%en0`) is left to `getaddrinfo`.
    init?(numeric host: borrowing[UInt8], port: UInt16) {
        // The longest IPv6 address as text is 45 bytes: anything longer is a name.
        guard host.count < 46, host.count > 1 else { return nil }
        var text = InlineArray<48, CChar>(repeating: 0)
        for index in 0..<host.count { text[index] = CChar(bitPattern: host[index]) }
        var v4 = in_addr(), v6 = in6_addr()
        let isV6 = host.span.bytes.containsByte(where: { $0.matching(UInt8(ascii: ":")) })
        var span = text.mutableSpan
        // Unsafe: `inet_pton` reads a C string and writes the address given. Safe: the text ends in a zero (48 bytes, at
        // most 45 used), and each destination is the structure its family fills.
        let parsed = span.withUnsafeMutableBufferPointer { text in
            unsafe isV6 ? inet_pton(AF_INET6, text.baseAddress!, &v6) : inet_pton(AF_INET, text.baseAddress!, &v4)
        }
        guard parsed == 1 else { return nil }
        if isV6 { self.init(v6: v6, port: port) } else { self.init(v4: v4, port: port) }
    }

    static func loopback(v6: Bool, port: UInt16) -> Self {
        v6 ? Self(v6: in6_addr(__u6_addr: .init(__u6_addr32: (0, 0, 0, UInt32(1).bigEndian))), port: port)
            : Self(v4: in_addr(s_addr: UInt32(0x7F00_0001).bigEndian), port: port)
    }

    /// A Unix-domain socket's path, or `nil` if it's too long for one.
    init?(path: borrowing[UInt8]) {
        var address = sockaddr_un()
        let room = MemoryLayout.size(ofValue: address.sun_path)
        guard path.count < room, !path.isEmpty else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        // Unsafe: copies the path into the structure. Safe: it fits, with the zero after it already there.
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            for index in 0..<path.count { unsafe destination[index] = path[index] }
        }
        store(address, byteCount: MemoryLayout<sockaddr_un>.size)
    }

    /// The address in ``bytes``' form; `nil` unless they're 4 or 16.
    init?(bytes: [UInt8], port: UInt16) {
        func word(_ index: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[index * 4 + $1]) << UInt32($1 * 8) } }
        switch bytes.count {
        case 4: self.init(v4: in_addr(s_addr: word(0)), port: port)
        case 16: self.init(v6: in6_addr(__u6_addr: .init(__u6_addr32: (word(0), word(1), word(2), word(3)))), port: port)
        default: return nil
        }
    }

    init(v4 address: in_addr, port: UInt16) {
        var value = sockaddr_in()
        value.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        value.sin_family = sa_family_t(AF_INET)
        value.sin_port = port.bigEndian
        value.sin_addr = address
        store(value, byteCount: MemoryLayout<sockaddr_in>.size)
    }

    init(v6 address: in6_addr, port: UInt16) {
        var value = sockaddr_in6()
        value.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        value.sin6_family = sa_family_t(AF_INET6)
        value.sin6_port = port.bigEndian
        value.sin6_addr = address
        store(value, byteCount: MemoryLayout<sockaddr_in6>.size)
    }

    private mutating func store<Address>(_ address: Address, byteCount: Int) {
        withUnsafeBytes(of: address) { source in
            // Unsafe: copies the structure over the storage. Safe: `sockaddr_storage` is made to hold any of them.
            withUnsafeMutableBytes(of: &storage) { unsafe $0.copyMemory(from: source) }
        }
        self.byteCount = socklen_t(byteCount)
    }

    mutating func setPort(_ port: UInt16) {
        guard family == AF_INET || family == AF_INET6 else { return }
        // Unsafe: the port's offset. Safe: `sockaddr_in` and `sockaddr_in6` both have it at 2.
        withUnsafeMutableBytes(of: &storage) { unsafe $0.storeBytes(of: port.bigEndian, toByteOffset: 2, as: UInt16.self) }
    }

    func withAddress<Result>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result {
        // Unsafe: the storage seen as the `sockaddr` system calls take. Safe: that's what `sockaddr_storage` is for.
        withUnsafeBytes(of: storage) { unsafe body($0.baseAddress!.assumingMemoryBound(to: sockaddr.self), byteCount) }
    }

    /// Whether both are one machine's. (Not a word of the port.)
    func isSame(as other: SocketAddress) -> Bool { family == other.family && bytes == other.bytes }

    /// The address alone, as it goes over a network: 4 bytes or 16; empty for a socket's path.
    var bytes: [UInt8] {
        withUnsafeBytes(of: storage) { storage in
            switch family {
            // Unsafe: the bytes of the structure's address. Safe: the storage is as large as any structure, and initialized.
            case AF_INET: unsafe [UInt8](storage[4..<8])
            case AF_INET6: unsafe [UInt8](storage[8..<24])
            default: []
            }
        }
    }

    /// The address as text, and its port, as `getsockname` and `getpeername` give them.
    static func described(_ descriptor: Int32, peer: Bool) -> (address: String, port: Int) {
        var storage = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var text = InlineArray<64, CChar>(repeating: 0)
        // Unsafe: the calls fill the storage they're given the size of, and `inet_ntop` the text it's given the size of.
        // Safe: both sizes are the buffers' own; the family says which structure was filled.
        let port: Int? = withUnsafeMutablePointer(to: &storage) { pointer in
            let raw = UnsafeMutableRawPointer(pointer)
            let address = unsafe raw.assumingMemoryBound(to: sockaddr.self)
            guard unsafe (peer ? getpeername(descriptor, address, &length) : getsockname(descriptor, address, &length)) == 0 else { return nil }
            let family = unsafe Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { return nil }
            var span = text.mutableSpan
            return span.withUnsafeMutableBufferPointer { text in
                guard unsafe inet_ntop(family, raw + (family == AF_INET ? 4 : 8), text.baseAddress!, socklen_t(text.count)) != nil else { return nil }
                return unsafe Int(UInt16(bigEndian: raw.load(fromByteOffset: 2, as: UInt16.self)))
            }
        }
        guard let port else { return ("", 0) }
        var bytes: [UInt8] = []
        for index in 0..<64 where text[index] != 0 { bytes.append(UInt8(bitPattern: text[index])) }
        return (String(decoding: bytes, as: UTF8.self), port)
    }
}
