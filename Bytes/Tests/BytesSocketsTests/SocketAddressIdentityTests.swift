import Bytes
import BytesSockets
import Darwin
import Testing

/// What makes two addresses the same, and how they're written.
struct SocketAddressIdentityTests {
    private static func address(_ text: String, port: UInt16 = 80) throws -> SocketAddress {
        try #require(SocketAddress(numeric: Array(text.utf8), port: port))
    }

    private static func path(_ text: String) throws -> SocketAddress { try #require(SocketAddress(path: Array(text.utf8))) }

    @Test(arguments: [
        ("127.0.0.1", "127.0.0.1:80"), ("0.0.0.0", "0.0.0.0:80"), ("::1", "[::1]:80"), ("2001:DB8::0:1", "[2001:db8::1]:80"),
        ("::ffff:1.2.3.4", "[::ffff:1.2.3.4]:80"), ("fe80::1%lo0", "[fe80::1%lo0]:80"),
    ])
    func descriptions(text: String, expected: String) throws {
        #expect(try Self.address(text).description == expected)
    }

    @Test func otherDescriptions() throws {
        #expect(try Self.address("::1", port: 0).description == "[::1]:0")
        #expect(try Self.path("/tmp/a socket").description == "/tmp/a socket")
        // An interface there isn't: by its number.
        var address = sockaddr_in6()
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_addr.__u6_addr.__u6_addr8.0 = 0xFE
        address.sin6_addr.__u6_addr.__u6_addr8.1 = 0x80
        address.sin6_scope_id = 60000
        #expect(Self.made(&address).description == "[fe80::%60000]:443")
    }

    /// The system's structure as an address.
    private static func made<Address>(_ address: inout Address, byteCount: Int = MemoryLayout<Address>.size, port: UInt16 = 443) -> SocketAddress {
        withUnsafeMutableBytes(of: &address) {
            SocketAddress($0.baseAddress!.assumingMemoryBound(to: sockaddr.self), byteCount: socklen_t(byteCount), port: port)
        }
    }

    /// Family, address, port, and interface count.
    @Test func different() throws {
        let addresses = try [
            Self.address("127.0.0.1"), Self.address("127.0.0.2"), Self.address("127.0.0.1", port: 81), Self.address("::1"), Self.address("::2"), Self.address("::1", port: 81),
            Self.address("::ffff:127.0.0.1"), Self.address("fe80::1"), Self.address("fe80::1%lo0"), Self.path("/a"), Self.path("/b"), Self.path("/a/b"),
        ]
        #expect(Set(addresses).count == addresses.count)
        for (index, address) in addresses.enumerated() {
            #expect(addresses.firstIndex(of: address) == index)
        }
    }

    /// What the structures have besides doesn't: padding, a flow label, a length, what follows a path.
    @Test func same() throws {
        var v4 = sockaddr_in()
        v4.sin_family = sa_family_t(AF_INET)
        v4.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        v4.sin_zero = (1, 2, 3, 4, 5, 6, 7, 8)
        var v6 = sockaddr_in6()
        v6.sin6_len = 28
        v6.sin6_family = sa_family_t(AF_INET6)
        v6.sin6_flowinfo = 77
        v6.sin6_addr = in6addr_loopback
        var local = sockaddr_un()
        local.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &local.sun_path) { path in
            for (index, byte) in "/a\0rest".utf8.enumerated() { path[index] = byte }
        }
        let pairs = try [
            (Self.made(&v4), Self.address("127.0.0.1", port: 443)), (Self.made(&v6), Self.address("::1", port: 443)),
            // (As the kernel gives it, no longer than it has to be; and with a tail.)
            (Self.made(&local, byteCount: 4), Self.path("/a")), (Self.made(&local), Self.path("/a")),
        ]
        for (one, other) in pairs {
            #expect(one == other && one.hashValue == other.hashValue, "\(one)")
        }
    }
}
