internal import Bytes
internal import BytesSockets
internal import BytesTLS
internal import Darwin

// TLS in TLS, for an `https` server behind an `https` proxy: the server's records are the proxy's plaintext. Only the two calls that
// give the socket ciphertext and take it (`sendSealedOnce`, `receiveEncryptedAvailable`) know of the TLS around it, so a connection
// without such a proxy pays a test of a reference for each.

extension Connection {
    /// Makes room for TLS with the server inside the TLS there is with the proxy. What follows is sent through both.
    ///
    /// The socket no longer blocks: whether a call would wait can't be told by the socket alone any more.
    func enterProxy() {
        proxyTLS = tls
        tls = nil
        makeNonblocking()
    }

    /// The most receives in a row that bring only the proxy's TLS's own messages.
    private static let maximumFruitlessProxyCount = 100

    /// As `recv`, through the proxy's TLS: opens what has come for the server's.
    ///
    /// - Returns: The bytes added to ``SecureState/encrypted``; 0 at the end; -1 with `errno`.
    func receiveThroughProxy(_ proxy: SecureState) -> Int {
        if let tunnel { return receiveThroughTunnel(tunnel, proxy, into: &tls!.encrypted) }
        // Records without data, one after another, would keep this from ever looking at the time.
        var fruitless = 0
        while true {
            let unopened = proxy.encrypted.unreadByteCount
            guard let count = Self.openRecords(of: proxy, into: &tls!.encrypted) else { return Self.fail(EBADMSG) }
            if count > 0 { return count }
            if proxy.encrypted.unreadByteCount < unopened { fruitless &+= 1 }
            guard fruitless < Self.maximumFruitlessProxyCount else { return Self.fail(EBADMSG) }
            if proxy.session.status == .peerClosed { return 0 }
            if proxy.session.hasPendingOutput, proxy.outgoing.isEmpty, !push(proxy), errno != EAGAIN { return -1 }
            let received = proxy.receive(from: descriptor, MSG_DONTWAIT)
            // (An end without TLS's goodbye is one here too: the TLS inside says whether something is missing.)
            guard received > 0 else { return received }
        }
    }

    /// As `send`, through the proxy's TLS: what's sealed for the server is sealed again and given to the socket.
    ///
    /// - Returns: The bytes taken, whether or not the socket has them already (``isProxyWaiting``); -1 with `errno`, `EAGAIN` while
    ///   there's no room.
    func sendThroughProxy(_ proxy: SecureState) -> Int {
        let state = tls!
        if let tunnel { return sendThroughTunnel(tunnel, proxy, state.outgoing.unread, RawSpan()) }
        guard push(proxy) else { return -1 }
        guard let count = Self.seal(state.outgoing, by: proxy) else { return Self.fail(EBADMSG) }
        guard push(proxy) || errno == EAGAIN else { return -1 }
        return count
    }

    /// Gives the socket what's sealed for the proxy; `false` with `errno` if it doesn't take all of it.
    func push(_ proxy: SecureState) -> Bool {
        while true {
            if proxy.outgoing.isEmpty {
                guard proxy.session.hasPendingOutput else { return true }
                guard Self.sealPending(proxy) else { return Self.fail(EBADMSG) == 0 }
                if proxy.outgoing.isEmpty { return true }
            }
            let count = Self.send(proxy.outgoing, to: descriptor)
            guard count >= 0 else { return false }
            sentByteCount &+= count
            proxy.outgoing.consume(count)
        }
    }

    /// Whether TLS has something the socket won't tell of (again): a whole record, or the end, which came with the last data.
    var hasUnreadSecurely: Bool { hasWholeRecord || tunnel?.hasUnread ?? http3Tunnel?.hasUnread ?? false || tls?.session.status == .peerClosed || proxyTLS?.session.status == .peerClosed }

    /// Whether the socket hasn't taken all that's sealed, or framed, for the proxy.
    /// (Datagrams that wait for the socket are the same to who sends.)
    var isProxyWaiting: Bool { proxyTLS.map { !$0.outgoing.isEmpty } ?? false || tunnel?.hasUnsent ?? false || http3Tunnel?.state.session.isBlocked ?? false }

    static func fail(_ code: Int32) -> Int {
        errno = code
        return -1
    }

    /// Opens the records that have come whole; `nil` if one of them isn't good.
    static func openRecords(of proxy: SecureState, into buffer: inout ByteBuffer) -> Int? {
        let before = buffer.unreadByteCount
        while !proxy.encrypted.isEmpty {
            guard let progress = try? open(&proxy.session, proxy.encrypted, into: &buffer) else { return nil }
            proxy.encrypted.consume(progress.consumed)
            guard progress.status == .needsOutput, buffer.unreadByteCount == before else { break }
            buffer.reserveCapacity(buffer.capacity &* 2)
        }
        return buffer.unreadByteCount &- before
    }

    static func seal(_ buffer: borrowing ByteBuffer, by proxy: SecureState) -> Int? {
        try? seal(&proxy.session, buffer.unread, RawSpan(), into: &proxy.outgoing)
    }

    private static func sealPending(_ proxy: SecureState) -> Bool {
        (try? seal(&proxy.session, RawSpan(), RawSpan(), into: &proxy.outgoing)) != nil
    }
}
