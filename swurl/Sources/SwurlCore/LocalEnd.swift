internal import Bytes
internal import Darwin

/// This machine's end of the connections to make: `--interface` and `--local-port`.
public struct LocalEnd: Sendable, Equatable {
    /// A network interface (`if!NAME`), whose address is taken.
    private var interface: [UInt8]?
    /// An address or a name of this machine's (`host!NAME`).
    private var host: [UInt8]?
    /// `--interface` said neither: an interface, or else a host.
    private var isEither = false
    /// The first port to try, or 0 for any; and how many.
    private var port: UInt16 = 0, portCount = 1

    public init() {}

    /// Reads `--interface`'s value.
    ///
    /// - Returns: `false` if it isn't one.
    public mutating func setInterface(_ text: [UInt8]) -> Bool {
        guard text.count <= 512 else { return false }
        if text.starts(with: "if!".utf8) {
            interface = Array(text.dropFirst(3))
        } else if text.starts(with: "host!".utf8) {
            host = Array(text.dropFirst(5))
        } else if text.starts(with: "ifhost!".utf8) {
            let parts = text.dropFirst(7).split(separator: UInt8(ascii: "!"), maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return false }
            interface = Array(parts[0])
            host = Array(parts[1])
            return !host!.isEmpty
        } else {
            interface = text
            isEither = true
        }
        return !(interface ?? host ?? []).isEmpty
    }

    /// Reads `--local-port`'s value: a port, or the first and the last of some.
    ///
    /// - Returns: `false` if it isn't one.
    public mutating func setPorts(_ text: [UInt8]) -> Bool {
        var rest = text[...]
        guard let first = Self.takePort(&rest) else { return false }
        var last = first
        if !rest.isEmpty {
            if Self.isBlank(rest.first) { rest.removeFirst() }
            guard rest.popFirst() == UInt8(ascii: "-") else { return false }
            if Self.isBlank(rest.first) { rest.removeFirst() }
            guard let end = Self.takePort(&rest), rest.isEmpty, end >= first else { return false }
            last = end
        }
        port = first
        portCount = Int(last - first) + 1
        return true
    }

    private static func isBlank(_ byte: UInt8?) -> Bool { byte == 0x20 || byte == 0x09 }

    private static func takePort(_ text: inout ArraySlice<UInt8>) -> UInt16? {
        let digits = text.prefix { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
        text = text.dropFirst(digits.count)
        return UInt16(String(decoding: digits, as: UTF8.self))
    }

    /// Gives a socket this end, for a connection to `peer`.
    ///
    /// - Returns: Whether it has it.
    func bind(_ descriptor: Int32, to peer: SocketAddress) -> Bool {
        guard var address = address(for: peer) else { return false }
        for offset in 0..<portCount {
            address.setPort(port &+ UInt16(offset))
            // Unsafe: `bind` reads the address. Safe: it's given its size.
            if unsafe address.withAddress({ unsafe Darwin.bind(descriptor, $0, $1) }) == 0 { return true }
        }
        return false
    }

    /// The address to take, of `peer`'s family.
    private func address(for peer: SocketAddress) -> SocketAddress? {
        guard interface != nil || host != nil else {
            return peer.family == AF_INET6 ? SocketAddress(v6: in6_addr(), port: 0) : SocketAddress(v4: in_addr(), port: 0)
        }
        if let interface, host == nil {
            let (address, isInterface) = Self.address(ofInterface: interface, for: peer)
            if isInterface || !isEither { return address }
        }
        guard let name = host ?? interface else { return nil }
        if let address = SocketAddress(numeric: name, port: 0) { return address.family == peer.family ? address : nil }
        var options = ConnectionOptions()
        options.family = peer.family == AF_INET6 ? .v6 : .v4
        return try? Resolver.addresses(of: name, port: 0, options: options, deadline: .none).first
    }

    /// An interface's address of `peer`'s family, one of the same reach (link-local or not) for IPv6; and whether there's such an interface.
    private static func address(ofInterface name: [UInt8], for peer: SocketAddress) -> (SocketAddress?, isInterface: Bool) {
        var list: UnsafeMutablePointer<ifaddrs>?
        // Unsafe: C's list of interfaces, read and freed here. Safe: each entry's name ends in a zero, and its address is as long as
        // it says.
        guard unsafe getifaddrs(&list) == 0 else { return (nil, false) }
        defer { unsafe freeifaddrs(list) }
        var isInterface = false, next = unsafe list
        while let entry = unsafe next {
            unsafe next = entry.pointee.ifa_next
            guard unsafe String(cString: entry.pointee.ifa_name).utf8.elementsEqual(name) else { continue }
            isInterface = true
            guard let address = unsafe entry.pointee.ifa_addr, unsafe Int32(address.pointee.sa_family) == peer.family else { continue }
            let found = unsafe SocketAddress(address, byteCount: socklen_t(address.pointee.sa_len), port: 0)
            if found.isLinkLocal == peer.isLinkLocal { return (found, true) }
        }
        return (nil, isInterface)
    }
}
