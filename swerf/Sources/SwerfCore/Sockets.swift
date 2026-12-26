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
            guard SocketOptions.set(descriptor, SOL_SOCKET, SO_REUSEADDR, true) else { throw .system(.reuseAddress) }
            if address.family == AF_INET6 {
                guard SocketOptions.set(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, end.family != AF_UNSPEC) else { throw .system(.v6Only) }
            }
            // (Every connection has it from the listener. One that's been reset by the time it's accepted takes no options, and a write to it would end the process.)
            if !isDatagrams { SocketOptions.set(descriptor, SOL_SOCKET, SO_NOSIGPIPE, true) }
            if !isDatagrams, let settings { try prepare(descriptor, settings) }
            guard address.bind(descriptor) else { throw .system(code) }
            if !isDatagrams, Darwin.listen(descriptor, Int32.max) != 0 { throw .system(code) }
            SocketOptions.setNonblocking(descriptor, true)
            SocketOptions.setCloseOnExec(descriptor)
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    private static func bind(_ descriptor: Int32, _ family: Int32, to device: String, _ code: TestFailure.Code) throws(TestFailure) {
        // Unsafe: `if_nametoindex` reads the name. Safe: a string is passed with the zero after it.
        let index = unsafe if_nametoindex(device)
        guard index != 0, SocketOptions.bind(descriptor, family, toInterface: index) else { throw .system(code) }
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
                SocketOptions.setNonblocking(descriptor, true)
                SocketOptions.setCloseOnExec(descriptor)
                if let device = end.device { try bind(descriptor, address.family, to: device, code) }
                if let own {
                    // (An address of the other family is no use for this one; the system says so.)
                    guard let first = own.first(where: { $0.family == address.family }) ?? own.first else { throw TestFailure(code) }
                    guard first.bind(descriptor) else { throw .system(code) }
                } else if localPort != 0 {
                    let any = address.family == AF_INET ? SocketAddress(v4: in_addr(s_addr: INADDR_ANY), port: UInt16(truncatingIfNeeded: localPort)) : SocketAddress(v6: in6addr_any, port: UInt16(truncatingIfNeeded: localPort))
                    guard any.bind(descriptor) else { throw .system(code) }
                }
                if !isDatagrams, let settings { try prepare(descriptor, settings) }
                if !address.connect(descriptor) {
                    guard errno == EINPROGRESS || errno == EINTR else { throw .system(code) }
                    guard try signals.wait(descriptor, for: POLLOUT, until: deadline) else { throw TestFailure(code, systemError: ETIMEDOUT) }
                    let error = SocketOptions.takeError(descriptor)
                    guard error == 0 else { throw TestFailure(code, systemError: error) }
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
        SocketOptions.set(descriptor, SOL_SOCKET, SO_NOSIGPIPE, true)
        if settings.hasNoDelay, !SocketOptions.set(descriptor, IPPROTO_TCP, TCP_NODELAY, true) { throw .system(.setNoDelay) }
        if settings.segmentByteCount > 0, !SocketOptions.set(descriptor, IPPROTO_TCP, TCP_MAXSEG, Int32(clamping: settings.segmentByteCount)) { throw .system(.setSegmentSize) }
        if settings.windowByteCount > 0 {
            let window = Int32(clamping: settings.windowByteCount)
            for name in [SO_RCVBUF, SO_SNDBUF] where !SocketOptions.set(descriptor, SOL_SOCKET, name, window) { throw .system(.setBufferSize) }
            for name in [SO_RCVBUF, SO_SNDBUF] where SocketOptions.value(descriptor, SOL_SOCKET, name) ?? 0 < window { throw TestFailure(.bufferSizeNotSet) }
        }
        try setTrafficClass(descriptor, settings.trafficClass)
    }

    /// `-S` and `--dscp`.
    static func setTrafficClass(_ descriptor: Int32, _ value: Int) throws(TestFailure) {
        guard value > 0 else { return }
        let family = family(of: descriptor), value = Int32(clamping: value)
        guard SocketOptions.setTrafficClass(descriptor, family, value) else { throw .system(family == AF_INET6 ? .setTrafficClassV6 : .setTrafficClass) }
        // An IPv4 address in IPv6's clothes takes the other option; any other refuses it, which is fine.
        if family == AF_INET6 { SocketOptions.set(descriptor, IPPROTO_IP, IP_TOS, value) }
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
                for name in [SO_RCVBUF, SO_SNDBUF] where !SocketOptions.set(descriptor, SOL_SOCKET, name, Int32(clamping: window)) { throw .system(.setBufferSize) }
            }
            for (name, text) in [(SO_SNDBUF, "sending"), (SO_RCVBUF, "receiving")] {
                guard let actual = SocketOptions.value(descriptor, SOL_SOCKET, name) else { throw .system(.setBufferSize) }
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
        if settings.windowByteCount == 0 || settings.hasOwnWindow, !isSender { for size in [4 << 20, 2 << 20, 1 << 20] as [Int32] where SocketOptions.set(descriptor, SOL_SOCKET, SO_RCVBUF, size) { break } }
        try setTrafficClass(descriptor, settings.trafficClass)
    }

    /// `--fq-rate`: the system spaces the stream's packets.
    ///
    /// - Parameter rate: Bits a second; 0 for none.
    /// - Returns: Whether it will.
    static func setPacing(_ descriptor: Int32, _ rate: UInt64) -> Bool {
        rate < 8 || SocketOptions.setValue(descriptor, SOL_SOCKET, SO_MAX_PACING_RATE, bytesOf: rate / 8)
    }

    /// `--dont-fragment`, for datagrams over IPv4.
    static func setDontFragment(_ descriptor: Int32) throws(TestFailure) {
        guard family(of: descriptor) == AF_INET else { return }
        guard SocketOptions.set(descriptor, IPPROTO_IP, IP_DONTFRAG, true) else { throw .system(.setDontFragment) }
    }
}
