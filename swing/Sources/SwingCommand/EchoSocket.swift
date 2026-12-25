internal import BytesSockets
internal import Darwin
internal import SwingCore

/// The socket that packets go through: ICMP's own kind for everybody, or a raw one for root.
struct EchoSocket: ~Copyable {
    let descriptor: Int32
    private var destination = SocketAddress(v4: in_addr(), port: 0)
    private var isConnected = false
    /// The IP header, where it's ours to write.
    private var header: [UInt8] = []
    /// Messages that go along with each packet: classes of service.
    private var control: [UInt32] = []

    /// - Returns: `nil` with `errno`.
    init?(isRoot: Bool) {
        descriptor = socket(AF_INET, isRoot ? SOCK_RAW : SOCK_DGRAM, IPPROTO_ICMP)
        guard descriptor >= 0 else { return nil }
    }

    deinit { close(descriptor) }

    @discardableResult
    private func set<Value>(_ level: Int32, _ option: Int32, _ value: Value) -> Bool {
        withUnsafeBytes(of: value) { bytes in
            // Unsafe: `setsockopt` reads the value. Safe: it's given its size.
            unsafe setsockopt(descriptor, level, option, bytes.baseAddress!, socklen_t(bytes.count)) == 0
        }
    }

    private func require<Value>(_ level: Int32, _ option: Int32, _ value: Value, _ name: String) throws(PingFailure) {
        guard set(level, option, value) else { throw .system("setsockopt\(name)") }
    }

    func bind(_ source: in_addr) throws(PingFailure) {
        // Unsafe: `bind` reads the address. Safe: it comes with its size.
        guard unsafe SocketAddress(v4: source, port: 0).withAddress({ unsafe Darwin.bind(descriptor, $0, $1) }) == 0 else { throw .system("bind", 1) }
    }

    /// Sets the socket up as the options say, in ping's order.
    ///
    /// - Parameter warn: Told of what couldn't be done, but doesn't matter.
    mutating func configure(_ options: Options, _ services: [Service], interfaceIndex: UInt32, to destination: in_addr, from source: in_addr?, isRoot: Bool, warn: (String) -> Void) throws(PingFailure) {
        self.destination = SocketAddress(v4: destination, port: 0)
        let isOn: Int32 = 1
        set(SOL_SOCKET, DatagramReceiver.SystemOption.receivesFromAnyInterface, isOn)
        if interfaceIndex != 0 { try require(IPPROTO_IP, IP_BOUND_IF, interfaceIndex, "(IP_BOUND_IF)") }
        if options.noCellular { try require(IPPROTO_IP, DatagramReceiver.SystemOption.excludesCellular, isOn, "(IP_NO_IFT_CELLULAR)") }
        if options.debug { set(SOL_SOCKET, SO_DEBUG, isOn) }
        if options.dontRoute { set(SOL_SOCKET, SO_DONTROUTE, isOn) }
        try setServices(services, warn)
        if options.typeOfService != nil || isRoot && options.dontFragment {
            try header = makeHeader(options, to: destination, from: source)
            set(IPPROTO_IP, IP_HDRINCL, isOn)
        }
        if options.dontFragment, !isRoot { try require(IPPROTO_IP, IP_DONTFRAG, isOn, " IP_DONTFRAG") }
        if let ttl = options.ttl { try require(IPPROTO_IP, IP_TTL, ttl, " IP_TTL") }
        if options.noLoop { try require(IPPROTO_IP, IP_MULTICAST_LOOP, UInt8(0), " IP_MULTICAST_LOOP") }
        if let ttl = options.multicastTTL { try require(IPPROTO_IP, IP_MULTICAST_TTL, UInt8(ttl), " IP_MULTICAST_TTL") }
        if let interface = options.multicastInterface { try require(IPPROTO_IP, IP_MULTICAST_IF, interface, " IP_MULTICAST_IF") }
        // (By the clock that nobody sets, unlike ping's `SO_TIMESTAMP`.)
        guard DatagramBatch.enableArrivalTimes(descriptor) else { throw .system("setsockopt SO_TIMESTAMP") }
        if options.connect {
            // Unsafe: `connect` reads the address. Safe: it comes with its size.
            guard unsafe self.destination.withAddress({ unsafe Darwin.connect(descriptor, $0, $1) }) == 0 else { throw .system("connect") }
            isConnected = true
        }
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
            case .receivesWithMessage: set(SOL_SOCKET, DatagramReceiver.SystemOption.receivesTrafficClass, Int32(1))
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
        if serviceType != -1, !set(SOL_SOCKET, SO_NET_SERVICE_TYPE, serviceType) { warn("setsockopt(SO_NET_SERVICE_TYPE: \(PingFailure.text(errno))") }
        if trafficClass != -1, !set(SOL_SOCKET, DatagramReceiver.SystemOption.trafficClass, trafficClass) { warn("setsockopt(SO_TRAFFIC_CLASS: \(PingFailure.text(errno))") }
    }

    private func makeHeader(_ options: Options, to destination: in_addr, from source: in_addr?) throws(PingFailure) -> [UInt8] {
        // (`-T` is there only with a multicast address.)
        let chosen = options.ttl ?? options.multicastTTL
        var ttl = chosen ?? 0
        if chosen == nil {
            var size = MemoryLayout<Int32>.size
            // Unsafe: `sysctlbyname` writes a number. Safe: it's told its size.
            guard unsafe sysctlbyname("net.inet.ip.ttl", &ttl, &size, nil, 0) == 0 else { throw .system("sysctl(net.inet.ip.ttl)", 1) }
        }
        func bytes(_ address: in_addr) -> [UInt8] { withUnsafeBytes(of: address.s_addr) { unsafe [UInt8]($0) } }
        // (Length and offset in this machine's order, as the system wants them; it fills in the number and the checksum.)
        return [0x45, options.typeOfService ?? 0, 0, 0, 0, 0, 0, options.dontFragment ? 0x40 : 0, UInt8(truncatingIfNeeded: ttl), UInt8(IPPROTO_ICMP), 0, 0]
            + bytes(source ?? in_addr()) + bytes(destination)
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
