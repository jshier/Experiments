internal import Bytes
internal import BytesSockets
internal import BytesTLS
internal import Darwin
internal import HTTP1
internal import HTTP2
internal import HTTPBytes
internal import WebSocket

// A WebSocket as a stream of an HTTP/2 connection (RFC 8441): what an `https` proxy's tunnel is, but for the request that opens it. So the connection's TLS is
// `proxyTLS`, the server's words come out of the stream's DATA, and nothing above knows (``ProxyTunnel``).

extension Client {
    /// Opens the stream, once the server's settings are there.
    ///
    /// - Returns: `nil` if they don't allow it.
    func openStream(
        of handshake: inout WebSocketClientHandshake, to url: borrowing HTTPURL, _ fields: borrowing HTTPFieldStore, on connection: Connection, until deadline: Deadline
    ) throws(WebSocketFailure) -> WebSocketTransport? {
        let tunnel = ProxyTunnel(), tls = connection.tls!
        tunnel.isExtended = true
        connection.makeNonblocking()
        connection.http2 = nil
        connection.proxyTLS = tls
        connection.tls = nil
        // What came with TLS's last words is frames.
        swap(&tunnel.wire, &connection.received)
        connection.received.removeAll()
        while !tunnel.connection.hasPeerSettings { try step(tunnel, tls, connection, until: deadline) }
        let streamFields: HTTPFieldStore
        do throws(WebSocketUpgradeWriterError) { streamFields = try handshake.streamFields(adding: fields) } catch { throw .invalidRequest(error) }
        let authority = Self.authority(of: url), target = Self.target(of: url)
        guard let target else { throw .transfer(TransferError(.malformedURL, "URL rejected")) }
        do throws(HTTP2OpenStreamError) {
            tunnel.stream = try tunnel.connection.openTunnel(protocol: ("websocket" as StaticString).bytes, scheme: ("https" as StaticString).bytes,
                                                             authority: authority.span.bytes, path: target.span.bytes, fields: streamFields)
        } catch {
            if case .extendedConnectUnsupported = error { return nil }
            throw .invalidRequest(.head(.invalidFieldValue))
        }
        var answer = StreamAnswer()
        while !answer.isWhole { try step(tunnel, tls, connection, &answer, until: deadline) }
        let response: WebSocketUpgradeResponse
        do throws(WebSocketUpgradeError) { response = try handshake.response(status: answer.status, fields: answer.fields) } catch {
            guard case .refused = error, let refusal = handshake.refusal else { throw .upgrade(error) }
            throw .refused(refusal)
        }
        connection.tunnel = tunnel
        var received = ByteBuffer(capacity: 0)
        tunnel.readFrames(into: &received)
        return WebSocketTransport(connection: connection, received: received, response: response)
    }

    private struct StreamAnswer {
        var status = HTTPStatus.ok, fields = HTTPFieldStore(), isWhole = false
    }

    private func step(_ tunnel: ProxyTunnel, _ tls: SecureState, _ connection: Connection, until deadline: Deadline) throws(WebSocketFailure) {
        var answer = StreamAnswer()
        try step(tunnel, tls, connection, &answer, until: deadline)
    }

    /// Sends what there is to send, and goes through what has come, or waits for more.
    private func step(_ tunnel: ProxyTunnel, _ tls: SecureState, _ connection: Connection, _ answer: inout StreamAnswer, until deadline: Deadline) throws(WebSocketFailure) {
        while !connection.pushTunnel(tunnel, tls) {
            guard errno == EAGAIN || errno == EINTR else { throw .cut }
            guard waitUntilReady(connection.descriptor, for: Int16(POLLOUT), deadline) != 0 else { throw .timedOut }
        }
        let (consumed, isLast) = try Self.read(&tunnel.connection, tunnel.wire, tunnel.stream, &answer)
        tunnel.wire.consume(consumed)
        // (What was gone through may be what was waited for, or ask for something to be sent.)
        guard isLast, consumed == 0, !answer.isWhole else { return }
        if !deadline.isNone, now() >= deadline.time { throw .timedOut }
        guard let opened = Connection.openRecords(of: tls, into: &tunnel.wire) else { throw .cut }
        if opened > 0 { return }
        let count = tls.session.status == .peerClosed ? 0 : tls.encrypted.receive(from: connection.descriptor, MSG_DONTWAIT)
        guard count != 0 else { throw .cut }
        guard count < 0 else { return }
        guard errno == EAGAIN || errno == EINTR else { throw .cut }
        guard waitUntilReady(connection.descriptor, for: Int16(POLLIN), deadline) != 0 else { throw .timedOut }
    }

    /// - Returns: Whether more has to come first.
    private static func read(
        _ connection: inout HTTP2ClientConnection, _ wire: borrowing ByteBuffer, _ stream: HTTP2StreamID, _ answer: inout StreamAnswer
    ) throws(WebSocketFailure) -> (consumed: Int, isLast: Bool) {
        var consumed = 0
        do throws(HTTP2Error) {
            switch try connection.next(in: wire.unread, consumed: &consumed) {
            case .needsMore: return (consumed, true)
            case let .head(id, status) where id == stream:
                answer.status = status
                answer.fields.removeAll()
            // (Its grammar was checked, and its size is a header list's.)
            case let .field(id, field) where id == stream: try? answer.fields.append(field)
            case let .headEnd(id, head) where id == stream: answer.isWhole = !head.isInterim
            case let .reset(id, _) where id == stream: throw .stream(id, .protocolError)
            default: break
            }
        } catch { throw .cut }
        return (consumed, answer.isWhole)
    }
}
