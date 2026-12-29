internal import Bytes
internal import BytesCrypto
internal import BytesSockets
internal import Darwin
internal import HTTPBytes

/// A SOCKS proxy on a connection's way: whom it leads to first, and as whom.
struct SocksRoute: Equatable {
    var kind: ProxyOptions.Kind
    var host: [UInt8], port: UInt16
    /// Its socket's path (`socks5h://localhost/PATH`), or empty.
    var unixSocketPath: [UInt8] = []
    var credentials: Credentials?

    init(_ proxy: ProxyOptions) {
        kind = proxy.kind
        host = [UInt8](copying: proxy.url.host)
        port = proxy.url.port
        credentials = proxy.credentials
        if proxy.url.host.equalsIgnoringASCIICase("localhost"), proxy.url.path.byteCount > 1 {
            unixSocketPath = HTTPPercentEncoding.decodedLeniently(proxy.url.path)
        }
    }

    /// Whether the proxy is given an address, found here, rather than the name.
    var resolvesHere: Bool { kind == .socks4 || kind == .socks5 }
}

/// Asking a SOCKS proxy for a way through (RFC 1928 and 1929; versions 4 and 4a by their descriptions), in curl's words.
extension Connection {
    /// The proxy can't do the address's family, and there's one of the other: to be tried on another connection.
    enum SocksOutcome: Equatable {
        case open
        case tryOther(ConnectionOptions.Family)
    }

    /// Asks `socks`, whom the connection leads to, for a way to `host`.
    ///
    /// - Parameters:
    ///   - options: How names are resolved, where that's done here.
    ///   - mayTryOther: Whether another connection may be asked for the other family.
    func passSocks(
        _ socks: SocksRoute, to host: [UInt8], port: UInt16, options: ConnectionOptions, mayTryOther: Bool, deadline: Deadline
    ) throws(SocketFailure) -> SocksOutcome {
        let outcome = switch socks.kind {
        case .socks4, .socks4a: try passSocks4(socks, to: host, port: port, options: options, deadline: deadline)
        default: try passSocks5(socks, to: host, port: port, options: options, mayTryOther: mayTryOther, deadline: deadline)
        }
        // What comes unasked would be taken for the server's first words, said before TLS could vouch for them.
        guard outcome != .open || received.isEmpty else { throw Self.failure("The SOCKS proxy answered with more than its reply") }
        return outcome
    }

    private static func failure(_ message: String) -> SocketFailure { .transfer(TransferError(.proxy, message)) }

    // MARK: Version 4

    private func passSocks4(
        _ socks: SocksRoute, to host: [UInt8], port: UInt16, options: ConnectionOptions, deadline: Deadline
    ) throws(SocketFailure) -> SocksOutcome {
        var request: [UInt8] = [4, 1, UInt8(port >> 8), UInt8(truncatingIfNeeded: port)]
        let user = socks.credentials?.user ?? []
        if socks.resolvesHere {
            var options = options
            options.family = .v4
            let addresses = try Self.resolve(host, port, options, deadline)
            guard let address = addresses.first(where: { $0.family == AF_INET }) else {
                throw Self.failure("SOCKS4 connection to \(String(decoding: host, as: UTF8.self)) not supported")
            }
            request += address.bytes
        } else {
            guard host.count < 255 else { throw Self.failure("SOCKS4: too long hostname") }
            // An address that can't be: the name follows.
            request += [0, 0, 0, 1]
        }
        // (A zero ends each: one inside would begin the next.)
        guard user.count <= 255, !user.contains(0) else { throw Self.failure("Too long SOCKS proxy username") }
        request += user + [0]
        if !socks.resolvesHere { request += host + [0] }
        try sendSocks(request, deadline)

        let reply = try receiveSocks(8, deadline)
        guard reply[0] == 0 else { throw Self.failure("SOCKS4 reply has wrong version, version should be 0.") }
        guard reply[1] != 90 else {
            received.consume(8)
            return .open
        }
        let reason = switch reply[1] {
        case 91: "request rejected or failed"
        case 92: "request rejected because SOCKS server cannot connect to identd on the client"
        case 93: "request rejected because the client program and identd report different user-ids"
        default: "Unknown"
        }
        throw Self.failure("[SOCKS] cannot complete SOCKS4 connection to \(reply[4]).\(reply[5]).\(reply[6]).\(reply[7]):"
            + "\(Int(reply[2]) << 8 | Int(reply[3])). (\(reply[1])), \(reason).")
    }

    // MARK: Version 5

    private func passSocks5(
        _ socks: SocksRoute, to host: [UInt8], port: UInt16, options: ConnectionOptions, mayTryOther: Bool, deadline: Deadline
    ) throws(SocketFailure) -> SocksOutcome {
        guard socks.resolvesHere || host.count <= 255 else {
            throw Self.failure("SOCKS5: the destination hostname is too long to be resolved remotely by the proxy.")
        }
        // The ways to say who's asking: none, or a name and password.
        try sendSocks(socks.credentials == nil ? [5, 1, 0] : [5, 2, 0, 2], deadline)
        let greeting = try receiveSocks(2, deadline)
        guard greeting[0] == 5 else { throw Self.failure("Received invalid version in initial SOCKS5 response.") }
        received.consume(2)
        switch greeting[1] {
        case 0: break
        case 1: throw Self.failure("SOCKS5 GSSAPI per-message authentication is not supported.")
        case 2: try sayWho(socks.credentials, deadline)
        case 255: throw Self.failure("No authentication method was acceptable.")
        default: throw Self.failure("Unknown SOCKS5 mode attempted to be used by server.")
        }

        var request: [UInt8] = [5, 1, 0], other: ConnectionOptions.Family?
        let literal = SocketAddress(numeric: host, port: port)
        if socks.resolvesHere {
            let addresses = try Self.resolve(host, port, options, deadline)
            guard let address = addresses.first(where: { $0.family == AF_INET6 }) ?? addresses.first else {
                throw Self.failure("Failed to resolve \"\(String(decoding: host, as: UTF8.self))\" for SOCKS5 connect.")
            }
            let isV6 = address.family == AF_INET6
            request += [isV6 ? 4 : 1] + address.bytes
            if literal == nil, options.family == .any, addresses.contains(where: { $0.family != address.family }) { other = isV6 ? .v4 : .v6 }
        } else if let literal {
            request += [literal.family == AF_INET6 ? 4 : 1] + literal.bytes
        } else {
            request.append(3)
            request.append(sectionPrefixedBy: UInt8.self) { $0 += host }
        }
        request.append(port, as: Byte2.self, .bigEndian)
        try sendSocks(request, deadline)

        // The address it connected from, of whatever kind, is part of the reply.
        let reply = try receiveSocks(8, deadline)
        guard reply[0] == 5 else { throw Self.failure("SOCKS5 reply has version \(reply[0]), version should be 5.") }
        let count = switch reply[3] {
        case 1: 10
        case 3: 7 + Int(reply[4])
        case 4: 22
        default: throw Self.failure("SOCKS5 reply has wrong address type.")
        }
        _ = try receiveSocks(count, deadline)
        received.consume(count)
        if reply[1] == 8, mayTryOther, let other { return .tryOther(other) }
        guard reply[1] == 0 else {
            throw Self.failure("cannot complete SOCKS5 connection to \(String(decoding: host, as: UTF8.self)). (\(reply[1]))")
        }
        return .open
    }

    private func sayWho(_ credentials: Credentials?, _ deadline: Deadline) throws(SocketFailure) {
        let user = credentials?.user ?? [], password = credentials?.password ?? SecretBytes(copying: RawSpan())
        guard user.count <= 255 else { throw Self.failure("Excessive username length for proxy auth") }
        guard password.byteCount <= 255 else { throw Self.failure("Excessive password length for proxy auth") }
        var message: [UInt8] = []
        message.reserveCapacity(3 + user.count + password.byteCount)
        defer { secureZero(&message) }
        message.append(1)
        message.append(UInt8(user.count))
        message += user
        message.append(UInt8(password.byteCount))
        password.withBytes { message.append(copying: $0) }
        try sendSocks(message, deadline)
        let answer = try receiveSocks(2, deadline)
        guard answer[1] == 0 else { throw Self.failure("User was rejected by the SOCKS5 server (\(answer[0]) \(answer[1])).") }
        received.consume(2)
    }

    // MARK: Parts

    private static func resolve(_ host: [UInt8], _ port: UInt16, _ options: ConnectionOptions, _ deadline: Deadline) throws(SocketFailure) -> [SocketAddress] {
        do { return try Resolver.addresses(of: host, port: port, options: options, deadline: deadline) } catch {
            switch error {
            case .timedOut: throw .timedOut
            case .notFound: throw .transfer(TransferError(.couldNotResolveHost, "Could not resolve host: \(String(decoding: host, as: UTF8.self))"))
            }
        }
    }

    private func sendSocks(_ bytes: [UInt8], _ deadline: Deadline) throws(SocketFailure) {
        do { try send(bytes.span.bytes, RawSpan(), until: deadline) } catch {
            if case .timedOut = error { throw error }
            throw Self.failure("Failed to send SOCKS request: Failed sending data to the peer")
        }
    }

    /// The first `count` bytes there are, waiting for them. They stay in ``received``.
    private func receiveSocks(_ count: Int, _ deadline: Deadline) throws(SocketFailure) -> [UInt8] {
        while received.unreadByteCount < count {
            let more: Int
            do { more = try receive(until: deadline) } catch {
                if case .timedOut = error { throw error }
                guard case let .system(code) = error else { throw error }
                throw Self.failure("Recv failure: \(String(systemError: code))")
            }
            guard more > 0 else { throw Self.failure("Failed to receive SOCKS response, proxy closed connection") }
        }
        return received.first(count)
    }
}

private extension ByteBuffer {
    func first(_ count: Int) -> [UInt8] {
        let bytes = unread
        return [UInt8](copying: bytes.extracting(first: count))
    }
}
