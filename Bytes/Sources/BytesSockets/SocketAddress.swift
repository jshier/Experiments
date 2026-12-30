public import Bytes
public import Darwin

/// An IPv4, IPv6, or Unix-domain address.
@safe
public struct SocketAddress: Sendable {
    private var storage = sockaddr_storage()
    public private(set) var byteCount = socklen_t(0)

    public var family: Int32 { Int32(storage.ss_family) }

    /// 127.0.0.0/8, also as IPv6 has it (`::ffff:127.0.0.1`), or `::1`.
    public var isLoopback: Bool {
        // Unsafe: the address's place in the structure of its family. Safe: the storage is as large as any structure, and initialized.
        withUnsafeBytes(of: storage) { storage in
            switch family {
            case AF_INET: return unsafe storage[4] == 127
            case AF_INET6:
                let value = unsafe UInt128(bigEndian: storage.loadUnaligned(fromByteOffset: 8, as: UInt128.self))
                return value == 1 || value >> 24 == 0xFFFF_7F
            default: return false
            }
        }
    }

    /// fe80::/10.
    public var isLinkLocal: Bool {
        guard family == AF_INET6 else { return false }
        return unsafe withAddress { address, _ in
            // Unsafe: reads the structure the family names. Safe: `storage` is as large as any.
            let bytes = unsafe UnsafeRawPointer(address).load(as: sockaddr_in6.self).sin6_addr.__u6_addr.__u6_addr8
            return bytes.0 == 0xFE && bytes.1 & 0xC0 == 0x80
        }
    }

    /// Copies an address the system made, with `port` in place of its own.
    public init(_ address: UnsafePointer<sockaddr>, byteCount: socklen_t, port: UInt16) {
        self.byteCount = Swift.min(byteCount, socklen_t(MemoryLayout<sockaddr_storage>.size))
        let count = Int(self.byteCount)
        // Unsafe: a copy of the caller's `byteCount` bytes. Safe: no more than the storage holds.
        withUnsafeMutableBytes(of: &storage) { unsafe $0.copyMemory(from: UnsafeRawBufferPointer(start: address, count: count)) }
        setPort(port)
    }

    /// A numeric address, or `nil` if `host` isn't one.
    public init?(numeric host: borrowing[UInt8], port: UInt16) {
        if let address = IPAddress(parsing: host.span.bytes) {
            self.init(address, port: port)
        } else if host.contains(UInt8(ascii: "%")) || Self.isPaddedIPv4(host) {
            guard let found = try? NameLookup.addresses(of: Array(copying: host.span.bytes), port: port, isNumeric: true).first else { return nil }
            self = found
        } else {
            return nil
        }
    }

    /// Whether it's four numbers, any of them with zeros in front, which `--resolve` may have.
    private static func isPaddedIPv4(_ host: borrowing [UInt8]) -> Bool {
        var dotCount = 0
        for index in 0..<host.count {
            if host[index] == UInt8(ascii: ".") { dotCount += 1 } else if !host[index].isASCIIDigit { return false }
        }
        return dotCount == 3
    }

    /// - Parameter scope: The number of the interface that an IPv6 address counts on, if it does: `fe80::1%en0`.
    public init(_ address: IPAddress, port: UInt16, scope: UInt32 = 0) {
        if address.isIPv4 {
            self.init(v4: in_addr(s_addr: UInt32(truncatingIfNeeded: address.value).bigEndian), port: port)
        } else {
            func word(_ index: Int) -> UInt32 { UInt32(truncatingIfNeeded: address.value >> (96 - 32 * index)).bigEndian }
            self.init(v6: in6_addr(__u6_addr: .init(__u6_addr32: (word(0), word(1), word(2), word(3)))), port: port, scope: scope)
        }
    }

    public static func loopback(v6: Bool, port: UInt16) -> Self {
        Self(v6 ? IPAddress(ipv6: 1) : IPAddress(ipv4: 0x7F00_0001), port: port)
    }

    /// A Unix-domain socket's path, or `nil` if it's too long for one.
    public init?(path: borrowing[UInt8]) {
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
    public init?(bytes: [UInt8], port: UInt16) {
        guard let address = IPAddress(bytes: bytes.span.bytes) else { return nil }
        self.init(address, port: port)
    }

    public init(v4 address: in_addr, port: UInt16) {
        var value = sockaddr_in()
        value.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        value.sin_family = sa_family_t(AF_INET)
        value.sin_port = port.bigEndian
        value.sin_addr = address
        store(value, byteCount: MemoryLayout<sockaddr_in>.size)
    }

    public init(v6 address: in6_addr, port: UInt16, scope: UInt32 = 0) {
        var value = sockaddr_in6()
        value.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        value.sin6_family = sa_family_t(AF_INET6)
        value.sin6_port = port.bigEndian
        value.sin6_addr = address
        value.sin6_scope_id = scope
        store(value, byteCount: MemoryLayout<sockaddr_in6>.size)
    }

    private mutating func store<Address>(_ address: Address, byteCount: Int) {
        withUnsafeBytes(of: address) { source in
            // Unsafe: copies the structure over the storage. Safe: `sockaddr_storage` is made to hold any of them.
            withUnsafeMutableBytes(of: &storage) { unsafe $0.copyMemory(from: source) }
        }
        self.byteCount = socklen_t(byteCount)
    }

    /// Room for an address that a system call is yet to write (``fill(_:)``).
    init() {}

    /// The port; meaningful for an IP address only.
    public var port: UInt16 {
        // Unsafe: the port's offset. Safe: as in ``setPort(_:)``.
        withUnsafeBytes(of: storage) { unsafe UInt16(bigEndian: $0.load(fromByteOffset: 2, as: UInt16.self)) }
    }

    public mutating func setPort(_ port: UInt16) {
        guard family == AF_INET || family == AF_INET6 else { return }
        // Unsafe: the port's offset. Safe: `sockaddr_in` and `sockaddr_in6` both have it at 2.
        withUnsafeMutableBytes(of: &storage) { unsafe $0.storeBytes(of: port.bigEndian, toByteOffset: 2, as: UInt16.self) }
    }

    public func withAddress<Result>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result {
        // Unsafe: the storage seen as the `sockaddr` system calls take. Safe: that's what `sockaddr_storage` is for.
        withUnsafeBytes(of: storage) { unsafe body($0.baseAddress!.assumingMemoryBound(to: sockaddr.self), byteCount) }
    }

    /// `bind`: gives a socket this address.
    ///
    /// - Returns: Whether it has it; `errno` says why not.
    public func bind(_ descriptor: Int32) -> Bool {
        // Unsafe: `bind` reads the address. Safe: it's told its size.
        unsafe withAddress { unsafe Darwin.bind(descriptor, $0, $1) } == 0
    }

    /// `connect`: gives a socket this address for its other end.
    ///
    /// - Returns: Whether it's connected; `errno` says why not, or that it's under way (`EINPROGRESS`).
    public func connect(_ descriptor: Int32) -> Bool {
        // Unsafe: `connect` reads the address. Safe: it's told its size.
        unsafe withAddress { unsafe Darwin.connect(descriptor, $0, $1) } == 0
    }

    /// Whether both are one machine's, on the same link where the address says which (`fe80::1%en0`). (Not a word of the port.)
    public func isSame(as other: SocketAddress) -> Bool { family == other.family && bytes == other.bytes && scope == other.scope }

    /// Whether a datagram that came from there is this address's: `name` is what ``DatagramBatch/takeAllNamed(_:)`` gives. The port counts, too.
    public func isNamed(_ name: RawSpan) -> Bool {
        // Unsafe: the places of the parts in the structure of each family. Safe: the storage is as large as any, and the name's size is checked.
        withUnsafeBytes(of: storage) { storage in
            func isSame<Part: FixedWidthInteger & BitwiseCopyable & ConvertibleFromBytes>(_ offset: Int, _: Part.Type) -> Bool {
                unsafe storage.loadUnaligned(fromByteOffset: offset, as: Part.self) == name.load(fromByteOffset: offset, as: Part.self)
            }
            // (Each begins with its size and family, a byte each, and the port.)
            switch family {
            case AF_INET: return name.byteCount >= 8 && isSame(1, UInt8.self) && isSame(2, UInt16.self) && isSame(4, UInt32.self)
            case AF_INET6:
                return name.byteCount >= 28 && isSame(1, UInt8.self) && isSame(2, UInt16.self) && isSame(8, UInt64.self) && isSame(16, UInt64.self)
                    && (unsafe storage.loadUnaligned(fromByteOffset: 24, as: UInt32.self) == 0 || isSame(24, UInt32.self))
            default: return false
            }
        }
    }

    /// A Unix-domain socket's path as it is in the structure, up to the zero after it; empty for any other address, and a socket without one.
    private var path: [UInt8] {
        guard family == AF_UNIX else { return [] }
        return withUnsafeBytes(of: storage) { storage in
            // Unsafe: the path's place in `sockaddr_un`. Safe: the storage is as large as any structure and initialized, and the end within it.
            let end = min(max(2, Int(byteCount)), storage.count)
            return unsafe Array(storage[2..<end].prefix { $0 != 0 })
        }
    }

    /// The number of the interface that an IPv6 address counts on (``NetworkInterfaces/name(of:)`` has its name), or 0.
    public var scope: UInt32 {
        guard family == AF_INET6 else { return 0 }
        // Unsafe: the scope's place in `sockaddr_in6`. Safe: the storage is as large as any structure, and initialized.
        return withUnsafeBytes(of: storage) { unsafe $0.load(fromByteOffset: 24, as: UInt32.self) }
    }

    /// The address alone, without port and ``scope``; `nil` for one that isn't IPv4's or IPv6's.
    public var internetAddress: IPAddress? {
        switch family {
        case AF_INET: IPAddress(ipv4: UInt32(bigEndian: UInt32(truncatingIfNeeded: value)))
        case AF_INET6: IPAddress(ipv6: UInt128(bigEndian: value))
        default: nil
        }
    }

    /// Has a system call write an address over this one.
    ///
    /// - Parameter body: Is given the room and its size, which it changes to the address's: 0 for none.
    mutating func fill<Result>(_ body: (UnsafeMutablePointer<sockaddr>, inout socklen_t) -> Result) -> Result {
        let room = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var count = room
        let result = withUnsafeMutablePointer(to: &storage) { storage in
            // Unsafe: the storage seen as the `sockaddr` system calls take. Safe: that's what `sockaddr_storage` is for, and its size goes with it.
            unsafe body(UnsafeMutableRawPointer(storage).assumingMemoryBound(to: sockaddr.self), &count)
        }
        // (What was there before isn't it.)
        if count == 0 { storage.ss_family = 0 }
        byteCount = Swift.min(count, room)
        return result
    }

    /// The address alone, as it goes over a network: 4 bytes or 16; empty for a socket's path.
    public var bytes: [UInt8] {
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
    public static func described(_ descriptor: Int32, peer: Bool) -> (address: String, port: Int) {
        Self(of: descriptor, peer: peer)?.described ?? ("", 0)
    }

    /// The address that a socket has, or its other end's: `getsockname`, `getpeername`.
    ///
    /// - Returns: `nil` with `errno`.
    public init?(of descriptor: Int32, peer: Bool = false) {
        self.init()
        // Unsafe: the calls write an address. Safe: they're told how much room there is.
        guard unsafe fill({ unsafe peer ? getpeername(descriptor, $0, &$1) : getsockname(descriptor, $0, &$1) }) == 0 else { return nil }
    }

    /// The address as text, and its port; nothing for one that isn't IPv4's or IPv6's.
    public var described: (address: String, port: Int) {
        guard let address = IPAddress(bytes: bytes.span.bytes) else { return ("", 0) }
        return (address.description, Int(port))
    }
}

/// By what an address says: its family, the address itself, the port, and for IPv6 the interface it counts on; for a Unix-domain socket the path. What else the
/// system's structures have (padding, lengths, a flow label) makes no difference. An IPv4 address isn't equal to the same one as IPv6 has it.
extension SocketAddress: Hashable {
    /// An address of either kind as a number: no array for each.
    private var value: UInt128 {
        // Unsafe: the address's place in the structure of its family. Safe: the storage is as large as any structure, and initialized.
        withUnsafeBytes(of: storage) { storage in
            switch family {
            case AF_INET: unsafe UInt128(storage.load(fromByteOffset: 4, as: UInt32.self))
            case AF_INET6: unsafe storage.loadUnaligned(fromByteOffset: 8, as: UInt128.self)
            default: 0
            }
        }
    }

    private var isInternet: Bool { family == AF_INET || family == AF_INET6 }

    public static func ==(a: Self, b: Self) -> Bool {
        guard a.family == b.family else { return false }
        return a.isInternet ? a.value == b.value && a.port == b.port && a.scope == b.scope : a.path == b.path
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(family)
        guard isInternet else { return hasher.combine(path) }
        hasher.combine(value)
        hasher.combine(port)
        hasher.combine(scope)
    }
}

extension SocketAddress: CustomStringConvertible {
    /// As URLs and messages have it: `127.0.0.1:80`, `[::1]:80`, `[fe80::1%en0]:80`; a Unix-domain socket's path; empty for none.
    public var description: String {
        guard let address = IPAddress(bytes: bytes.span.bytes) else { return String(decoding: path, as: UTF8.self) }
        guard !address.isIPv4 else { return "\(address):\(port)" }
        guard scope != 0 else { return "[\(address)]:\(port)" }
        // (No name for an interface that's gone: then its number.)
        return "[\(address)%\(NetworkInterfaces.name(of: scope) ?? "\(scope)")]:\(port)"
    }
}
