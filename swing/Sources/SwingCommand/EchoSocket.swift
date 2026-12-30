internal import Bytes
internal import BytesSockets
internal import Darwin
internal import SwingCore

/// The socket that packets go through: ICMP's own kind for everybody, or a raw one for root.
package struct EchoSocket: ~Copyable {
    package let descriptor: Int32
    private var destination = SocketAddress(v4: in_addr(), port: 0)
    private var isConnected = false
    /// The IP header, where it's ours to write.
    private var header: [UInt8] = []
    /// Messages that go along with each packet: classes of service.
    private var control: [UInt32] = []

    /// - Returns: `nil` with `errno`.
    package init?(isIPv6: Bool = false, isRoot: Bool) {
        // (Not in `descriptor` until it's one: `deinit` would close it, and `errno` would tell of that.)
        guard let opened = Descriptors.openSocket(isIPv6 ? AF_INET6 : AF_INET, isRoot ? SOCK_RAW : SOCK_DGRAM, isIPv6 ? IPPROTO_ICMPV6 : IPPROTO_ICMP) else { return nil }
        descriptor = opened
    }

    deinit { close(descriptor) }

    @discardableResult
    private func set(_ level: Int32, _ option: Int32, _ value: Int32) -> Bool { SocketOptions.set(descriptor, level, option, value) }

    private func require(_ isDone: Bool, _ name: String) throws(PingFailure) {
        guard isDone else { throw .system("setsockopt\(name)") }
    }

    /// An option of IP's that isn't an `int`.
    private func setIP(_ option: Int32, bytesOf value: some BitwiseCopyable) -> Bool { SocketOptions.setValue(descriptor, IPPROTO_IP, option, bytesOf: value) }

    func bind(_ source: SocketAddress) throws(PingFailure) {
        guard source.bind(descriptor) else { throw .system("bind", 1) }
    }

    /// Sets an IPv6 socket up as the options say. (`Arguments.checkForIPv6` has refused those that it has nothing for.)
    ///
    /// - Parameter warn: Told of what couldn't be done, but doesn't matter.
    mutating func configureIPv6(_ options: Options, _ services: [Service], interfaceIndex: UInt32, to destination: SocketAddress, isRoot: Bool, warn: (String) -> Void) throws(PingFailure) {
        self.destination = destination
        let isOn: Int32 = 1
        set(SOL_SOCKET, DatagramReceiver.SystemOption.receivesFromAnyInterface, isOn)
        try Self.setWay(descriptor, options, interfaceIndex: interfaceIndex)
        if options.debug { set(SOL_SOCKET, SO_DEBUG, isOn) }
        try setServices(services, warn)
        // Every such socket is given all that comes to this machine, others' answers and on loopback the requests too: only what's wanted, by its type's bit.
        var types = InlineArray<8, UInt32>(repeating: options.verbose && isRoot ? .max : 0)
        types[129 >> 5] |= 1 << (129 & 31)
        if !options.hideErrors { for type in 1...4 { types[0] |= 1 << UInt32(type) } }
        try require(SocketOptions.setValue(descriptor, IPPROTO_ICMPV6, ICMP6_FILTER, bytesOf: types), "(ICMP6_FILTER)")
        try require(set(IPPROTO_IPV6, DatagramReceiver.SystemOption.receivesHopLimit, isOn), "(IPV6_RECVHOPLIMIT)")
        if let trafficClass = options.typeOfService {
            try require(set(IPPROTO_IPV6, IPV6_RECVTCLASS, isOn), "(IPV6_RECVTCLASS)")
            try require(SocketOptions.setTrafficClass(descriptor, AF_INET6, Int32(trafficClass)), "(IPV6_TCLASS)")
        }
        if let ttl = options.ttl { try require(set(IPPROTO_IPV6, IPV6_UNICAST_HOPS, ttl), "(IPV6_UNICAST_HOPS)") }
        if options.noLoop { try require(set(IPPROTO_IPV6, IPV6_MULTICAST_LOOP, 0), "(IPV6_MULTICAST_LOOP)") }
        if let ttl = options.multicastTTL { try require(set(IPPROTO_IPV6, IPV6_MULTICAST_HOPS, ttl), "(IPV6_MULTICAST_HOPS)") }
        guard DatagramBatch.enableArrivalTimes(descriptor) else { throw .system("setsockopt SO_TIMESTAMP") }
        if options.connect { try connect() }
    }

    /// Which way an IPv6 socket's packets go, and so which of this machine's addresses they have.
    private static func setWay(_ descriptor: Int32, _ options: Options, interfaceIndex: UInt32) throws(PingFailure) {
        func require(_ isDone: Bool, _ name: String) throws(PingFailure) { guard isDone else { throw .system("setsockopt(\(name))") } }
        if interfaceIndex != 0 { try require(SocketOptions.bind(descriptor, AF_INET6, toInterface: interfaceIndex), "IPV6_BOUND_IF") }
        if options.noCellular { try require(SocketOptions.set(descriptor, IPPROTO_IPV6, DatagramReceiver.SystemOption.excludesCellular, 1), "IPV6_NO_IFT_CELLULAR") }
        if let index = options.multicastInterfaceIndex { try require(SocketOptions.setValue(descriptor, IPPROTO_IPV6, IPV6_MULTICAST_IF, bytesOf: index), "IPV6_MULTICAST_IF") }
    }

    /// The address of this machine's that packets to another have: what the system gives a UDP socket, which sends nothing for that.
    static func source(for destination: SocketAddress, _ options: Options, interfaceIndex: UInt32) throws(PingFailure) -> SocketAddress {
        guard let descriptor = Descriptors.openSocket(AF_INET6, SOCK_DGRAM, 0) else { throw .system("UDP socket", 1) }
        defer { close(descriptor) }
        try setWay(descriptor, options, interfaceIndex: interfaceIndex)
        var destination = destination
        // (Any but 0; ping6 has this one.)
        destination.setPort(10101)
        guard destination.connect(descriptor) else { throw .system("UDP connect", 1) }
        guard let source = SocketAddress(of: descriptor) else { throw .system("getsockname", 1) }
        return source
    }

    private mutating func connect() throws(PingFailure) {
        guard destination.connect(descriptor) else { throw .system("connect") }
        isConnected = true
    }

    /// Sets an IPv4 socket up as the options say, in ping's order.
    ///
    /// - Parameter warn: Told of what couldn't be done, but doesn't matter.
    mutating func configure(_ options: Options, _ services: [Service], interfaceIndex: UInt32, to destination: SocketAddress, from source: SocketAddress?, isRoot: Bool, warn: (String) -> Void) throws(PingFailure) {
        self.destination = destination
        let isOn: Int32 = 1
        set(SOL_SOCKET, DatagramReceiver.SystemOption.receivesFromAnyInterface, isOn)
        if interfaceIndex != 0 { try require(SocketOptions.bind(descriptor, AF_INET, toInterface: interfaceIndex), "(IP_BOUND_IF)") }
        if options.noCellular { try require(set(IPPROTO_IP, DatagramReceiver.SystemOption.excludesCellular, isOn), "(IP_NO_IFT_CELLULAR)") }
        if options.debug { set(SOL_SOCKET, SO_DEBUG, isOn) }
        if options.dontRoute { set(SOL_SOCKET, SO_DONTROUTE, isOn) }
        try setServices(services, warn)
        if options.typeOfService != nil || isRoot && options.dontFragment {
            try header = makeHeader(options, to: destination, from: source)
            set(IPPROTO_IP, IP_HDRINCL, isOn)
        }
        if options.dontFragment, !isRoot { try require(set(IPPROTO_IP, IP_DONTFRAG, isOn), " IP_DONTFRAG") }
        if let ttl = options.ttl { try require(set(IPPROTO_IP, IP_TTL, ttl), " IP_TTL") }
        if options.noLoop { try require(setIP(IP_MULTICAST_LOOP, bytesOf: UInt8(0)), " IP_MULTICAST_LOOP") }
        if let ttl = options.multicastTTL { try require(setIP(IP_MULTICAST_TTL, bytesOf: UInt8(ttl)), " IP_MULTICAST_TTL") }
        if let interface = options.multicastInterface { try require(setIP(IP_MULTICAST_IF, bytesOf: interface), " IP_MULTICAST_IF") }
        // (By the clock that nobody sets, unlike ping's `SO_TIMESTAMP`.)
        guard DatagramBatch.enableArrivalTimes(descriptor) else { throw .system("setsockopt SO_TIMESTAMP") }
        if options.connect { try connect() }
    }

    /// The largest packet, and what the system keeps with it.
    func setBuffers(isRoot: Bool) {
        let byteCount: Int32 = 65535 + 128
        set(SOL_SOCKET, SO_RCVBUF, byteCount)
        if isRoot { set(SOL_SOCKET, SO_SNDBUF, byteCount) }
    }

    private mutating func setServices(_ services: [Service], _ warn: (String) -> Void) throws(PingFailure) {
        var trafficClass = Values.controlClass, serviceType: Int32 = -1, isWithMessage = false
        for service in services {
            switch service {
            case .sendsWithMessage: isWithMessage = true
            case .receivesWithMessage: set(SOL_SOCKET, DatagramReceiver.SystemOption.receivesTrafficClass, 1)
            case let .trafficClass(value): trafficClass = value
            // (Instead of the class that's there without being asked for; `-k` after it counts again.)
            case let .serviceType(value): (serviceType, trafficClass) = (value, -1)
            }
        }
        if isWithMessage {
            // A `cmsghdr` (its length, level, and kind) and a number each.
            if trafficClass >= 0 { control += [16, UInt32(SOL_SOCKET), UInt32(DatagramReceiver.SystemOption.trafficClass), UInt32(trafficClass)] }
            if serviceType >= 0 { control += [16, UInt32(SOL_SOCKET), UInt32(SO_NET_SERVICE_TYPE), UInt32(serviceType)] }
            return
        }
        if serviceType != -1, !set(SOL_SOCKET, SO_NET_SERVICE_TYPE, serviceType) { warn("setsockopt(SO_NET_SERVICE_TYPE: \(String(systemError: errno))") }
        if trafficClass != -1, !set(SOL_SOCKET, DatagramReceiver.SystemOption.trafficClass, trafficClass) { warn("setsockopt(SO_TRAFFIC_CLASS: \(String(systemError: errno))") }
    }

    private func makeHeader(_ options: Options, to destination: SocketAddress, from source: SocketAddress?) throws(PingFailure) -> [UInt8] {
        // (`-T` is there only with a multicast address.)
        let chosen = options.ttl ?? options.multicastTTL
        var ttl = chosen ?? 0
        if chosen == nil {
            var size = MemoryLayout<Int32>.size
            // Unsafe: `sysctlbyname` writes a number. Safe: it's told its size.
            guard unsafe sysctlbyname("net.inet.ip.ttl", &ttl, &size, nil, 0) == 0 else { throw .system("sysctl(net.inet.ip.ttl)", 1) }
        }
        // (Length and offset in this machine's order, as the system wants them; it fills in the number and the checksum.)
        return [0x45, options.typeOfService ?? 0, 0, 0, 0, 0, 0, options.dontFragment ? 0x40 : 0, UInt8(truncatingIfNeeded: ttl), UInt8(IPPROTO_ICMP), 0, 0]
            + (source?.bytes ?? [0, 0, 0, 0]) + destination.bytes
    }

    /// Sends a message.
    ///
    /// - Returns: How many bytes that was, IP header included where it's ours; -1 with `errno`.
    mutating func send(_ message: borrowing RawSpan) -> Int {
        guard message.byteCount >= 8 else {
            errno = EINVAL
            return -1
        }
        let headerByteCount = header.count
        if headerByteCount > 0 {
            let byteCount = headerByteCount + message.byteCount
            (header[2], header[3]) = (UInt8(truncatingIfNeeded: byteCount), UInt8(truncatingIfNeeded: byteCount >> 8))
        }
        // Unsafe: addresses of all that the system reads for one call. Safe: it's told every size, writes nothing, and all of it stays where it is until the call returns.
        return message.withUnsafeBytes { message in
            header.withUnsafeBytes { header in
                control.withUnsafeBytes { control in
                    unsafe destination.withAddress { address, addressByteCount in
                        var vectors = unsafe (
                            iovec(iov_base: UnsafeMutableRawPointer(mutating: header.baseAddress), iov_len: header.count),
                            iovec(iov_base: UnsafeMutableRawPointer(mutating: message.baseAddress), iov_len: message.count)
                        )
                        return withUnsafeMutableBytes(of: &vectors) { vectors in
                            let first = unsafe vectors.baseAddress!.assumingMemoryBound(to: iovec.self)
                            var call = unsafe msghdr()
                            unsafe call.msg_name = isConnected ? nil : UnsafeMutableRawPointer(mutating: address)
                            unsafe call.msg_namelen = isConnected ? 0 : addressByteCount
                            unsafe call.msg_iov = header.count > 0 ? first : first + 1
                            unsafe call.msg_iovlen = header.count > 0 ? 2 : 1
                            unsafe call.msg_control = control.count > 0 ? UnsafeMutableRawPointer(mutating: control.baseAddress) : nil
                            unsafe call.msg_controllen = socklen_t(control.count)
                            return unsafe sendmsg(descriptor, &call, 0)
                        }
                    }
                }
            }
        }
    }
}
