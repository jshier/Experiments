import BytesSockets
import Darwin
import Testing

struct SocketOptionsTests {
    /// A socket of each IP version, closed at the end.
    private static func withSockets(_ body: (_ descriptor: Int32, _ family: Int32) throws -> Void) rethrows {
        for family in [AF_INET, AF_INET6] {
            let descriptor = socket(family, SOCK_DGRAM, 0)
            defer { close(descriptor) }
            try body(descriptor, family)
        }
    }

    @Test func `options are set and read`() {
        Self.withSockets { descriptor, family in
            #expect(SocketOptions.value(descriptor, SOL_SOCKET, SO_KEEPALIVE) == 0)
            #expect(SocketOptions.set(descriptor, SOL_SOCKET, SO_KEEPALIVE, true) && SocketOptions.value(descriptor, SOL_SOCKET, SO_KEEPALIVE) != 0)
            #expect(SocketOptions.set(descriptor, SOL_SOCKET, SO_KEEPALIVE, false) && SocketOptions.value(descriptor, SOL_SOCKET, SO_KEEPALIVE) == 0)
            #expect(SocketOptions.set(descriptor, SOL_SOCKET, SO_RCVBUF, 50000) && SocketOptions.value(descriptor, SOL_SOCKET, SO_RCVBUF) == 50000)
            // Of the value's own size: a structure, and a byte.
            #expect(SocketOptions.setValue(descriptor, SOL_SOCKET, SO_RCVTIMEO, bytesOf: timeval(tv_sec: 3, tv_usec: 0)))
            #expect(family != AF_INET || SocketOptions.setValue(descriptor, IPPROTO_IP, IP_MULTICAST_TTL, bytesOf: UInt8(9)))
            #expect(SocketOptions.setTrafficClass(descriptor, family, 0xB8))
            #expect((family == AF_INET6 ? SocketOptions.value(descriptor, IPPROTO_IPV6, IPV6_TCLASS) : SocketOptions.value(descriptor, IPPROTO_IP, IP_TOS)) == 0xB8)
        }
    }

    /// (One that the system refuses unless the value is exactly an `int`.)
    @Test func `IPv6 alone`() {
        let descriptor = socket(AF_INET6, SOCK_STREAM, 0)
        defer { close(descriptor) }
        for value: Int32 in [1, 0] { #expect(SocketOptions.set(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, value) && SocketOptions.value(descriptor, IPPROTO_IPV6, IPV6_V6ONLY) == value) }
        #expect(SocketOptions.set(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, 1) && SocketOptions.value(descriptor, IPPROTO_IPV6, IPV6_V6ONLY) == 1)
        errno = 0
        #expect(!SocketOptions.setValue(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, bytesOf: 0) && errno == EINVAL && SocketOptions.value(descriptor, IPPROTO_IPV6, IPV6_V6ONLY) == 1)
    }

    @Test func `errno says why not`() {
        errno = 0
        #expect(!SocketOptions.set(-1, SOL_SOCKET, SO_KEEPALIVE, true) && errno == EBADF)
        errno = 0
        #expect(SocketOptions.value(-1, SOL_SOCKET, SO_KEEPALIVE) == nil && errno == EBADF)
        #expect(SocketOptions.takeError(-1) == EBADF && !SocketOptions.setNonblocking(-1, true) && !SocketOptions.setCloseOnExec(-1))
    }

    @Test func `a socket kept to an interface reaches only what's there`() {
        let loopback = if_nametoindex("lo0")
        Self.withSockets { descriptor, family in
            #expect(SocketOptions.bind(descriptor, family, toInterface: loopback))
            #expect((family == AF_INET6 ? SocketOptions.value(descriptor, IPPROTO_IPV6, IPV6_BOUND_IF) : SocketOptions.value(descriptor, IPPROTO_IP, IP_BOUND_IF)) == Int32(loopback))
            #expect(SocketOptions.bind(descriptor, family, toInterface: 0) && !SocketOptions.bind(descriptor, family, toInterface: 0xFFFF))
        }
    }

    /// (`fcntl` tells of it, and of the other flags, which stay.)
    @Test func `flags`() {
        var ends: [Int32] = [-1, -1]
        #expect(pipe(&ends) == 0)
        defer { for end in ends { close(end) } }
        Self.withSockets { descriptor, _ in
            for descriptor in [descriptor, ends[0]] {
                let before = fcntl(descriptor, F_GETFL)
                #expect(before & O_NONBLOCK == 0 && SocketOptions.setNonblocking(descriptor, true) && fcntl(descriptor, F_GETFL) == before | O_NONBLOCK)
                var byte: UInt8 = 0
                #expect(read(descriptor, &byte, 1) == -1 && errno == EAGAIN)
                #expect(SocketOptions.setNonblocking(descriptor, false) && fcntl(descriptor, F_GETFL) == before)
                #expect(SocketOptions.setCloseOnExec(descriptor) && fcntl(descriptor, F_GETFD) == FD_CLOEXEC)
            }
        }
    }

    @Test func `an error is taken once`() {
        // Nobody listens at a port that's bound and no more.
        let other = socket(AF_INET, SOCK_DGRAM, 0), descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(descriptor) }
        #expect(SocketAddress.loopback(v6: false, port: 0).bind(other))
        let port = UInt16(SocketAddress.described(other, peer: false).port)
        close(other)
        #expect(SocketAddress.loopback(v6: false, port: port).connect(descriptor) && send(descriptor, "a", 1, 0) == 1)
        #expect(waitUntilReady(descriptor, for: Int16(POLLIN), Deadline(after: 20_000_000_000, from: now())) != 0)
        #expect(SocketOptions.takeError(descriptor) == ECONNREFUSED && SocketOptions.takeError(descriptor) == 0)
    }

    @Test func `bind and connect say whether they did`() {
        for isV6 in [false, true] {
            let listener = socket(isV6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0), client = socket(isV6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
            defer { for descriptor in [listener, client] { close(descriptor) } }
            #expect(SocketAddress.loopback(v6: isV6, port: 0).bind(listener) && listen(listener, 1) == 0)
            let own = SocketAddress.described(listener, peer: false)
            #expect(SocketAddress.loopback(v6: isV6, port: UInt16(own.port)).connect(client) && SocketAddress.described(client, peer: true) == own)
            // Of the other family, and taken already.
            #expect(!SocketAddress.loopback(v6: !isV6, port: 0).bind(listener) && !SocketAddress.loopback(v6: isV6, port: UInt16(own.port)).connect(client) && errno == EISCONN)
        }
    }
}

struct DifferentiatedServicesTests {
    @Test func `names of classes`() {
        var expected: [(String, UInt8)] = [("EF", 0xB8), ("AF11", 0x28), ("AF12", 0x30), ("AF13", 0x38), ("AF21", 0x48), ("AF22", 0x50), ("AF23", 0x58)]
        expected += [("AF31", 0x68), ("AF32", 0x70), ("AF33", 0x78), ("AF41", 0x88), ("AF42", 0x90), ("AF43", 0x98)]
        expected += [("CS0", 0), ("CS1", 0x20), ("CS2", 0x40), ("CS3", 0x60), ("CS4", 0x80), ("CS5", 0xA0), ("CS6", 0xC0), ("CS7", 0xE0)]
        for (name, value) in expected {
            #expect(DifferentiatedServices.trafficClass(named: name) == value && DifferentiatedServices.trafficClass(named: name.lowercased()) == value, "\(name)")
        }
        #expect(DifferentiatedServices.trafficClass(named: "xCs7".dropFirst()) == 0xE0)
    }

    @Test(arguments: ["", "E", "EFF", "AF", "AF1", "AF01", "AF10", "AF14", "AF51", "AF111", "CS", "CS8", "CS/", "CS11", "DF", "VA", "40", "ＥＦ", "ef "])
    func `other names`(name: String) { #expect(DifferentiatedServices.trafficClass(named: name) == nil) }
}

struct NetworkInterfacesTests {
    @Test func `the loopback interface has its addresses`() throws {
        for isV6 in [false, true] {
            let found = try #require(NetworkInterfaces.first { $0.address?.isSame(as: .loopback(v6: isV6, port: 0)) == true })
            #expect(found.name == "lo0" && found.flags & UInt32(IFF_LOOPBACK) != 0 && found.broadcastAddress == nil && found.address?.port == 0)
        }
    }

    /// Against a walk by hand, entry by entry.
    @Test func `every entry comes in the system's order`() throws {
        var entries: [NetworkInterfaces.Entry] = []
        #expect(NetworkInterfaces.first { entries.append($0); return false } == nil)
        var list: UnsafeMutablePointer<ifaddrs>?
        try #require(getifaddrs(&list) == 0)
        defer { freeifaddrs(list) }
        let expected = sequence(first: list!) { $0.pointee.ifa_next }.map(\.pointee)
        #expect(entries.map(\.name) == expected.map { String(cString: $0.ifa_name) } && entries.map(\.flags) == expected.map(\.ifa_flags))
        #expect(entries.map { $0.address?.family } == expected.map { ($0.ifa_addr?.pointee.sa_family).map(Int32.init) })
        for (entry, item) in zip(entries, expected) {
            guard item.ifa_flags & UInt32(IFF_BROADCAST) != 0, let address = item.ifa_dstaddr, address.pointee.sa_family == AF_INET else { continue }
            #expect(entry.broadcastAddress?.bytes == UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in.self).sin_addr.s_addr.littleEndianBytes)
        }
    }
}

private extension UInt32 {
    var littleEndianBytes: [UInt8] { withUnsafeBytes(of: littleEndian) { Array($0) } }
}
