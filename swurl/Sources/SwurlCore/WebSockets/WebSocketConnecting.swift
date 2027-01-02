internal import Bytes
internal import BytesSockets
internal import Darwin
public import HTTPBytes
public import WebSocket
public import WebSocketDeflate

/// How a WebSocket is made, and what it accepts.
public struct WebSocketClientOptions: Sendable {
    /// The subprotocols offered, the one preferred first (RFC 6455 §1.9).
    public var subprotocols: [String] = []
    /// Fields of the handshake besides its own: `Origin`, `Cookie`, `Authorization`.
    public var fields = HTTPFieldStore()
    /// Proxies, addresses, timeouts, and TLS. (What it says of requests, redirects, and versions of HTTP isn't looked at.)
    public var transfer = TransferOptions()
    /// Whether a `wss` server may have the WebSocket as a stream of HTTP/2 (RFC 8441), if it chooses that and takes WebSockets so. It costs a server that doesn't
    /// a second connection, and gains nothing while a connection has one WebSocket: for servers, and what's between, that speak nothing else.
    public var offersHTTP2 = false
    /// Whether a `wss` server is asked by HTTP/3 (RFC 9220) as well as by TCP, at a moment's distance: the first to answer has the WebSocket, if it takes WebSockets so. A
    /// lost packet holds up nothing but what's in it, and the connection is this process's own work: somebody has to receive, or wait to, for what was sent to be sent
    /// again. Not through a proxy, and not for ``WebSocketLoop/adopt(_:)``.
    public var offersHTTP3 = false
    /// Compression offered (RFC 7692): messages take less of the network, for time and memory at both ends. Not for a secret in one message with what an attacker chose:
    /// see ``PerMessageDeflate``.
    public var compression: PerMessageDeflate?
    /// What's accepted of the server.
    public var socket = WebSocketOptions()
    /// The TLS sessions, roots, and certificates it has in common with others. (A ``ConnectionContext`` of one's own keeps it apart: servers can tell those who share one.)
    public var context = ConnectionContext.shared

    public init() {}
}

/// Why a WebSocket can't be made, or used any more.
public enum WebSocketFailure: Error, Sendable {
    /// There's no connection to the server: its name, its address, a proxy, TLS. (Not for want of time: ``timedOut``.)
    case transfer(TransferError)
    /// The options can't be made a request of.
    case invalidRequest(WebSocketUpgradeWriterError)
    /// The server answered the handshake with something else: a redirect, a 401.
    case refused(WebSocketUpgradeRefusal)
    /// The server's answer isn't a handshake's.
    case upgrade(WebSocketUpgradeError)
    /// The peer broke the protocol, and was told.
    case violation(WebSocketError)
    /// The connection ended without the peer's Close: messages may be missing.
    case cut
    /// The time given is over, whatever was waited for. A WebSocket that was being made is gone, and there's nothing to use; one that's open can still be used, and the call made again.
    case timedOut
    /// It's closed, or being closed: nothing more can be sent.
    case closing
    /// The task was cancelled. A WebSocket that's open can still be used, by another.
    case cancelled
}

extension WebSocketFailure {
    init(_ failure: SocketFailure) {
        switch failure {
        case .timedOut: self = .timedOut
        case .system, .source, .tls: self = .cut
        case let .transfer(error): self.init(error)
        }
    }

    /// (Time that's over is that, whatever was waited for: an address, a proxy, TLS.)
    init(_ error: TransferError) { self = error.code == .timedOut ? .timedOut : .transfer(error) }
}

/// A WebSocket's connection after the handshake.
struct WebSocketTransport: ~Copyable {
    let connection: Connection
    /// What came after the handshake.
    var received: ByteBuffer
    let response: WebSocketUpgradeResponse
}

public extension HTTPURL {
    /// A `ws:` or `wss:` URL as the `http:` or `https:` one it stands for (RFC 6455 §3); `nil` for any other.
    static func text(ofWebSocket text: [UInt8]) -> [UInt8]? {
        guard let scheme = scheme(of: text.span.bytes), scheme.equalsIgnoringASCIICase("ws") || scheme.equalsIgnoringASCIICase("wss") else { return nil }
        return [UInt8]("http".utf8) + text[2...]
    }
}

extension Client {
    /// Connects to a `ws:` or `wss:` URL, and does the handshake over HTTP/1.1, unless another was asked for.
    ///
    /// The connection, TLS's part of it too, has the time `options.transfer` gives it for that at most, and the handshake as much again.
    func openWebSocket(_ url: String, _ options: borrowing WebSocketClientOptions, until deadline: Deadline, abort: HandshakeAbort? = nil) throws(WebSocketFailure) -> WebSocketTransport {
        // (Each of them only if the server takes it.)
        if options.offersHTTP3, let opened = try openWebSocket(url, options, offersHTTP2: options.offersHTTP2, offersHTTP3: true, until: deadline, abort: abort) { return opened }
        if options.offersHTTP2, let opened = try openWebSocket(url, options, offersHTTP2: true, until: deadline, abort: abort) { return opened }
        // (Over HTTP/1.1 there's no reason not to.)
        guard let opened = try openWebSocket(url, options, offersHTTP2: false, until: deadline, abort: abort) else { throw .cut }
        return opened
    }

    /// - Returns: `nil` if the server chose HTTP/2 or HTTP/3 and has no WebSockets there.
    private func openWebSocket(
        _ url: String, _ options: borrowing WebSocketClientOptions, offersHTTP2: Bool, offersHTTP3: Bool = false, until deadline: Deadline, abort: HandshakeAbort?
    ) throws(WebSocketFailure) -> WebSocketTransport? {
        let url = try Self.webSocketURL(url)
        var transfer = options.transfer, info = TransferInfo(), record = ConnectionRecord()
        transfer.http3 = offersHTTP3 ? .preferred : .never
        transfer.sendsEarlyData = false
        transfer.assumesHTTP2 = false
        // (Whoever waits for a WebSocket waits for its socket.)
        if transfer.connection.datagramSockets.isShared { transfer.connection.datagramSockets = .own }
        transfer.tls.offersHTTP2 = offersHTTP2
        // (So a proxy is a tunnel whatever the scheme: one that isn't would answer the handshake itself.)
        transfer.isWebSocket = true
        info.started = now()
        var hop = Hop(to: url, transfer, authentication: nil)
        if let proxy = hop.proxy, proxy.asksWhoIsThere {
            let authentication = Authentication()
            authentication.ask(proxy, isSameAsBefore: true)
            hop.authentication = authentication
        }
        self.abort = abort
        defer {
            self.abort = nil
            abort?.end()
        }
        let connection: Connection
        do { connection = try makeConnection(to: url, transfer, hop, deadline: deadline, handler: &record, info: &info) } catch {
            // (Which may look like time that's over.)
            if abort?.isAborted ?? false { throw .cancelled }
            throw WebSocketFailure(error)
        }
        guard abort?.begin(connection) ?? true else { throw .cancelled }
        // (Without a time given it's curl's, as for the connection.)
        let deadline = deadline.earlier(Self.setupDeadline(.limit(transfer.connection.connectTimeout, from: now())))
        var handshake = WebSocketClientHandshake(subprotocols: options.subprotocols, extensions: options.compression.map { [$0.offer] } ?? [])
        if connection.http3 != nil { return try openHTTP3Stream(of: &handshake, to: url, options.fields, on: connection, until: deadline) }
        // Messages leave when they're sent, not when the last is acknowledged.
        SocketOptions.set(connection.descriptor, IPPROTO_TCP, TCP_NODELAY, true)
        if offersHTTP2, connection.isHTTP2 { return try openStream(of: &handshake, to: url, options.fields, on: connection, until: deadline) }
        let request = try Self.head(of: handshake, to: url, options.fields)
        do throws(SocketFailure) { try connection.send(request.span.bytes, RawSpan(), until: deadline) } catch { throw WebSocketFailure(error) }
        while true {
            if let response = try Self.response(to: &handshake, in: connection.received) {
                connection.received.consume(response.headByteCount)
                var received = ByteBuffer(capacity: 0)
                swap(&received, &connection.received)
                return WebSocketTransport(connection: connection, received: received, response: response)
            }
            // (Which may come a byte at a time, and never let this wait.)
            if now() >= deadline.time { throw .timedOut }
            // (The handshake says how long a head may be.)
            if connection.received.isFull { connection.received.reserveCapacity(connection.received.capacity * 2) }
            let count: Int
            do throws(SocketFailure) { count = try connection.receive(until: deadline) } catch { throw WebSocketFailure(error) }
            guard count > 0 else { throw .cut }
        }
    }

    private static func response(to handshake: inout WebSocketClientHandshake, in received: borrowing ByteBuffer) throws(WebSocketFailure) -> WebSocketUpgradeResponse? {
        do throws(WebSocketUpgradeError) { return try handshake.response(in: received.unread) } catch {
            guard case .refused = error, let refusal = handshake.refusal else { throw .upgrade(error) }
            throw .refused(refusal)
        }
    }

    /// The URL as one of HTTP's: `ws` is `http` by another name, `wss` `https` (RFC 6455 §3).
    private static func webSocketURL(_ text: String) throws(WebSocketFailure) -> HTTPURL {
        let bytes = Array(text.utf8), url = HTTPURL.text(ofWebSocket: bytes) ?? bytes
        do { return try HTTPURL(inAnyScript: url.span.bytes, defaultScheme: nil) } catch {
            if error == .unsupportedScheme || error == .missingScheme { throw .transfer(TransferError(.unsupportedProtocol, "Not a WebSocket's URL")) }
            throw .transfer(.rejectedURL(error))
        }
    }

    /// The host, and the port unless it's the scheme's.
    static func authority(of url: borrowing HTTPURL) -> [UInt8] {
        let isIPv6 = url.hostKind == .ipv6
        var host: [UInt8] = isIPv6 ? [UInt8(ascii: "[")] : []
        host.append(copying: url.host)
        if isIPv6 { host.append(UInt8(ascii: "]")) }
        if url.port != url.scheme.defaultPort { host += Array(":\(url.port)".utf8) }
        return host
    }

    /// - Returns: `nil` for one that can't be written.
    static func target(of url: borrowing HTTPURL) -> [UInt8]? {
        var target = [UInt8](repeating: 0, count: url.requestTargetByteCount)
        do {
            var span = target.mutableSpan
            var writer = AlignedBytesWriter(&span)
            try url.writeRequestTarget(to: &writer)
        } catch { return nil }
        return target
    }

    private static func head(of handshake: borrowing WebSocketClientHandshake, to url: borrowing HTTPURL, _ fields: borrowing HTTPFieldStore) throws(WebSocketFailure) -> [UInt8] {
        let host = authority(of: url), target = target(of: url)
        guard let target else { throw .transfer(.rejectedURL()) }
        let offered = handshake.subprotocols.reduce(0) { $0 + $1.utf8.count + 2 }
        // The handshake's own fields are some 200 bytes.
        let room = 512 + target.count + host.count + offered + fields.byteCount + 4 * fields.count
        var head = [UInt8](repeating: 0, count: room), count = 0
        do throws(WebSocketUpgradeWriterError) {
            var span = head.mutableSpan
            var writer = AlignedBytesWriter(&span)
            try handshake.writeRequest(target: target.span.bytes, host: host.span.bytes, fields: fields, to: &writer)
            count = writer.byteOffset
        } catch { throw .invalidRequest(error) }
        head.removeLast(room - count)
        return head
    }
}
