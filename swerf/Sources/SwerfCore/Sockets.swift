internal import Bytes
internal import BytesSockets
internal import Darwin

/// Which addresses and ports this end uses.
package struct LocalEnd: Sendable {
    /// `-B`; `nil` for any.
    package var host: String?
    /// `--bind-dev`, or a `%` after `-B`.
    package var device: String?
    /// `--cport`: the first stream's, the others counting up from it; 0 for any.
    package var port = 0
    /// `-4` or `-6`.
    package var family = AF_UNSPEC

    package init() {}
}

/// Makes sockets, with the options a test asks for.
package enum Sockets {
    @discardableResult
    package static func set(_ descriptor: Int32, _ level: Int32, _ name: Int32, _ value: Int) -> Bool {
        var value = Int32(clamping: value)
        // Unsafe: `setsockopt` reads the value. Safe: it's told its size.
        return unsafe setsockopt(descriptor, level, name, &value, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    package static func get(_ descriptor: Int32, _ level: Int32, _ name: Int32) -> Int? {
        var value: Int32 = 0, count = socklen_t(MemoryLayout<Int32>.size)
        // Unsafe: `getsockopt` writes the value. Safe: it's told its size.
        return unsafe getsockopt(descriptor, level, name, &value, &count) == 0 ? Int(value) : nil
    }

    static func lookUp(_ host: String, port: Int, family: Int32, _ signals: SignalWatch, _ code: TestFailure.Code) throws(TestFailure) -> [SocketAddress] {
        let name = Array(host.utf8), port = UInt16(truncatingIfNeeded: port)
        func find(isNumeric: Bool) -> Result<[SocketAddress], NameLookup.Failure> {
            Result { () throws(NameLookup.Failure) in try NameLookup.addresses(of: name, port: port, family: family, isNumeric: isNumeric) }
        }
        // (An address asks nobody, and needs no thread.)
        if case let .success(addresses) = find(isNumeric: true) { return addresses }
        switch try signals.perform({ find(isNumeric: false) }) {
        case let .success(addresses): return addresses
        case let .failure(.notFound(reason)): throw TestFailure(code, lookupError: reason)
        case .failure(.timedOut): throw TestFailure(code, systemError: ETIMEDOUT)
        }
    }

    // MARK: Listening

    /// What a listener is bound to: `-B`'s address, or any, of both families where neither was asked for.
    static func listeningAddress(_ end: LocalEnd, port: Int, _ signals: SignalWatch, _ code: TestFailure.Code) throws(TestFailure) -> SocketAddress {
        guard let host = end.host else {
            return end.family == AF_INET ? SocketAddress(v4: in_addr(s_addr: INADDR_ANY), port: UInt16(port)) : SocketAddress(v6: in6addr_any, port: UInt16(port))
        }
        guard let address = try lookUp(host, port: port, family: end.family, signals, code).first else { throw TestFailure(code) }
        return address
    }

    /// - Parameter settings: The test's, for streams: a window must be there before a connection comes. `nil` for a listener for any.
    static func listen(_ address: SocketAddress, _ end: LocalEnd, isDatagrams: Bool, _ settings: TestSettings?, _ code: TestFailure.Code) throws(TestFailure) -> Int32 {
        let descriptor = socket(address.family, isDatagrams ? SOCK_DGRAM : SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw .system(code) }
        do throws(TestFailure) {
            if let device = end.device { try bind(descriptor, address.family, to: device, .bindingToDevice) }
            guard set(descriptor, SOL_SOCKET, SO_REUSEADDR, 1) else { throw .system(.reuseAddress) }
            if address.family == AF_INET6 {
                guard set(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, end.family == AF_UNSPEC ? 0 : 1) else { throw .system(.v6Only) }
            }
            if !isDatagrams, let settings { try prepare(descriptor, settings) }
            guard unsafe address.withAddress({ unsafe Darwin.bind(descriptor, $0, $1) }) == 0 else { throw .system(code) }
            if !isDatagrams, Darwin.listen(descriptor, Int32.max) != 0 { throw .system(code) }
            _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    private static func bind(_ descriptor: Int32, _ family: Int32, to device: String, _ code: TestFailure.Code) throws(TestFailure) {
        // Unsafe: `if_nametoindex` reads the name. Safe: a string is passed with the zero after it.
        let index = unsafe if_nametoindex(device)
        guard index != 0 else { throw .system(code) }
        let isSet = family == AF_INET6 ? set(descriptor, IPPROTO_IPV6, IPV6_BOUND_IF, Int(index)) : set(descriptor, IPPROTO_IP, IP_BOUND_IF, Int(index))
        guard isSet else { throw .system(code) }
    }

    // MARK: Connecting

    /// Connects to the first of `addresses` that answers.
    ///
    /// - Parameters:
    ///   - localPort: 0 for any.
    ///   - settings: The test's, for a stream; `nil` for the control connection.
    /// - Returns: The descriptor, which doesn't block, and the address.
    static func connect(
        to addresses: [SocketAddress], _ end: LocalEnd, localPort: Int, isDatagrams: Bool, _ settings: TestSettings?, until deadline: Deadline, _ signals: SignalWatch,
        _ code: TestFailure.Code
    ) throws(TestFailure) -> (descriptor: Int32, address: SocketAddress) {
        let own = try end.host.map { host throws(TestFailure) in try lookUp(host, port: localPort, family: end.family, signals, code) }
        var failure = TestFailure(code)
        for address in addresses {
            let descriptor = socket(address.family, isDatagrams ? SOCK_DGRAM : SOCK_STREAM, 0)
            guard descriptor >= 0 else { throw .system(code) }
            do throws(TestFailure) {
                _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
                _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
                if let device = end.device { try bind(descriptor, address.family, to: device, code) }
                if let own {
                    // (An address of the other family is no use for this one; the system says so.)
                    guard let first = own.first(where: { $0.family == address.family }) ?? own.first else { throw TestFailure(code) }
                    guard unsafe first.withAddress({ unsafe Darwin.bind(descriptor, $0, $1) }) == 0 else { throw .system(code) }
                } else if localPort != 0 {
                    let any = address.family == AF_INET ? SocketAddress(v4: in_addr(s_addr: INADDR_ANY), port: UInt16(truncatingIfNeeded: localPort)) : SocketAddress(v6: in6addr_any, port: UInt16(truncatingIfNeeded: localPort))
                    guard unsafe any.withAddress({ unsafe Darwin.bind(descriptor, $0, $1) }) == 0 else { throw .system(code) }
                }
                if !isDatagrams, let settings { try prepare(descriptor, settings) }
                if unsafe address.withAddress({ unsafe Darwin.connect(descriptor, $0, $1) }) != 0 {
                    guard errno == EINPROGRESS || errno == EINTR else { throw .system(code) }
                    guard try signals.wait(descriptor, for: POLLOUT, until: deadline) else { throw TestFailure(code, systemError: ETIMEDOUT) }
                    let error = get(descriptor, SOL_SOCKET, SO_ERROR) ?? 0
                    guard error == 0 else { throw TestFailure(code, systemError: Int32(error)) }
                }
                return (descriptor, address)
            } catch {
                close(descriptor)
                // The first one's reason is told, as iperf3, which tries no other, has it.
                if error.code == .interrupted { throw error }
                if failure.systemError == 0 { failure = error }
            }
        }
        throw failure
    }

    // MARK: Options

    /// A stream's options that count from its first packet on.
    static func prepare(_ descriptor: Int32, _ settings: TestSettings) throws(TestFailure) {
        set(descriptor, SOL_SOCKET, SO_NOSIGPIPE, 1)
        if settings.hasNoDelay, !set(descriptor, IPPROTO_TCP, TCP_NODELAY, 1) { throw .system(.setNoDelay) }
        if settings.segmentByteCount > 0, !set(descriptor, IPPROTO_TCP, TCP_MAXSEG, settings.segmentByteCount) { throw .system(.setSegmentSize) }
        if settings.windowByteCount > 0 {
            for name in [SO_RCVBUF, SO_SNDBUF] where !set(descriptor, SOL_SOCKET, name, settings.windowByteCount) { throw .system(.setBufferSize) }
            for name in [SO_RCVBUF, SO_SNDBUF] where get(descriptor, SOL_SOCKET, name) ?? 0 < settings.windowByteCount { throw TestFailure(.bufferSizeNotSet) }
        }
        try setTrafficClass(descriptor, settings.trafficClass)
    }

    /// `-S` and `--dscp`.
    static func setTrafficClass(_ descriptor: Int32, _ value: Int) throws(TestFailure) {
        guard value > 0 else { return }
        if family(of: descriptor) == AF_INET6 {
            guard set(descriptor, IPPROTO_IPV6, IPV6_TCLASS, value) else { throw .system(.setTrafficClassV6) }
            // An IPv4 address in IPv6's clothes takes the other option; any other refuses it, which is fine.
            set(descriptor, IPPROTO_IP, IP_TOS, value)
        } else {
            guard set(descriptor, IPPROTO_IP, IP_TOS, value) else { throw .system(.setTrafficClass) }
        }
    }

    static func family(of descriptor: Int32) -> Int32 {
        var storage = sockaddr_storage(), count = socklen_t(MemoryLayout<sockaddr_storage>.size)
        // Unsafe: `getsockname` fills the storage. Safe: it's told its size, and it's as large as any address.
        let result = withUnsafeMutablePointer(to: &storage) { unsafe getsockname(descriptor, UnsafeMutableRawPointer($0).assumingMemoryBound(to: sockaddr.self), &count) }
        return result == 0 ? Int32(storage.ss_family) : AF_UNSPEC
    }

    /// The buffers of a socket for datagrams: large enough for one, by iperf3's rules, and where nobody asked for a size, large enough at the receiving end
    /// for what comes while the receiver isn't running.
    /// (The first stream's size is the test's from there on, which the others' must not take for one that was asked for.)
    static func prepareDatagrams(_ descriptor: Int32, _ settings: inout TestSettings, isSender: Bool, _ warn: (String) -> Void) throws(TestFailure) {
        let block = settings.blockByteCount
        func check(_ window: Int) throws(TestFailure) -> Bool {
            var isLargeEnough = true
            if window > 0 {
                for name in [SO_RCVBUF, SO_SNDBUF] where !set(descriptor, SOL_SOCKET, name, window) { throw .system(.setBufferSize) }
            }
            for (name, text) in [(SO_SNDBUF, "sending"), (SO_RCVBUF, "receiving")] {
                guard let actual = get(descriptor, SOL_SOCKET, name) else { throw .system(.setBufferSize) }
                guard window <= actual else { throw TestFailure(.bufferSizeNotSet) }
                guard block > actual else { continue }
                warn("Block size \(block) > \(text) socket buffer size \(actual)")
                isLargeEnough = false
            }
            return isLargeEnough
        }
        if try !check(settings.windowByteCount), settings.windowByteCount == 0 {
            settings.windowByteCount = block + 1024
            settings.hasOwnWindow = true
            warn("Increasing socket buffer size to \(settings.windowByteCount)")
            _ = try check(settings.windowByteCount)
        }
        // (The kernel takes no more than its limit; as much as it takes is what there is.)
        if settings.windowByteCount == 0 || settings.hasOwnWindow, !isSender { for size in [4 << 20, 2 << 20, 1 << 20] where set(descriptor, SOL_SOCKET, SO_RCVBUF, size) { break } }
        try setTrafficClass(descriptor, settings.trafficClass)
    }

    /// `--fq-rate`: the system spaces the stream's packets.
    ///
    /// - Parameter rate: Bits a second; 0 for none.
    /// - Returns: Whether it will.
    static func setPacing(_ descriptor: Int32, _ rate: UInt64) -> Bool {
        var byteRate = rate / 8
        guard byteRate > 0 else { return true }
        // Unsafe: `setsockopt` reads the value. Safe: it's told its size.
        return unsafe setsockopt(descriptor, SOL_SOCKET, SO_MAX_PACING_RATE, &byteRate, socklen_t(MemoryLayout<UInt64>.size)) == 0
    }

    /// `--dont-fragment`, for datagrams over IPv4.
    static func setDontFragment(_ descriptor: Int32) throws(TestFailure) {
        guard family(of: descriptor) == AF_INET else { return }
        guard set(descriptor, IPPROTO_IP, IP_DONTFRAG, 1) else { throw .system(.setDontFragment) }
    }
}
