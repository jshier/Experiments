internal import Bytes
internal import BytesCrypto
internal import BytesSockets
internal import BytesTLS
internal import HTTP2
internal import HTTPBytes

// A request sent along with a TLS 1.3 handshake that goes on with an earlier session (RFC 8446 §2.3, RFC 8470): `--tls-earlydata`. It saves a round trip, and
// whoever recorded it can send it to the server again, so only requests that ask for something and change nothing go this way. (HTTP/3's: EarlyHTTP3.swift; `-Z`: ParallelEarlyData.swift.)

extension Client {
    /// Whether doing it twice does no harm (RFC 9110 §9.2.1), and there's nothing to send but its head.
    static func isSafe(_ request: RequestOptions, _ kind: RequestKind) -> Bool {
        // (Chunks that the user announced are a body, if only the last one.)
        guard kind == .get || kind == .head, case .none = request.body, request.header("Transfer-Encoding") == nil else { return false }
        guard let method = request.customMethod else { return true }
        let names: [StaticString] = ["GET", "HEAD", "OPTIONS", "TRACE"]
        return names.contains { method.span.bytes.bytesEqual($0.bytes) }
    }

    /// The TLS handshake that waited for the request on `connection`, with the request's bytes on the way before it.
    ///
    /// - Returns: Whether the server took them. If not, they're to be sent as on any other connection.
    /// - Throws: `.unprocessed` if the request is to be made on another connection, without early data: the server speaks another protocol than last time, or can't cope.
    func secureDeferred(
        _ connection: Connection, sending request: RawSpan, _ options: TransferOptions, deadline: Deadline, handler: inout some TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) -> Bool {
        connection.isDeferred = false
        let deadline = deadline.earlier(connection.setupDeadline)
        let expected = connection.tls!.session.earlyApplicationProtocol, name = connection.route.securedName ?? [], tls = connection.route.security
        let isSent = connection.tls!.session.sendEarlyData(request)
        if isSent { handler.didSecure("SSL sending \(request.byteCount) bytes of early data") }
        do throws(TransferError) {
            try connection.finishSecuring(until: Self.setupDeadline(deadline)) { chain throws(Connection.CertificateRefusal) in
                try self.verify(chain, status: connection.tls!.session.certificateStatus, host: name, tls, for: options)
            }
        } catch {
            showCertificates(options, handler: &handler, info: &info)
            // RFC 8446, D.3: a server that has forgotten TLS 1.3 meanwhile fails at the early data, which it couldn't read. It says so by the version it chooses, or
            // by an alert. (Anyone on the way can say that too: such a request may be made twice, and is at most.) One that just goes may have done what was asked.
            let isUnread = switch connection.securingFailure {
            case .unsupportedServerVersion, .peerAlert: true
            default: false
            }
            info.earlyDataByteCount = isSent ? -request.byteCount : 0
            throw isSent && isUnread ? .unprocessed(error) : .transfer(error)
        }
        info.secured = now()
        if connection.isResumed { info.didResumeSession() }
        handler.didSecure(connection.tlsSummary)
        showCertificates(of: connection, options, handler: &handler, info: &info)
        let isTaken = isSent && connection.tls!.session.isEarlyDataAccepted
        if isSent {
            handler.didSecure(isTaken ? "Server accepted \(request.byteCount) bytes of TLS early data." : "Server rejected TLS early data.")
            info.earlyDataByteCount = isTaken ? request.byteCount : -request.byteCount
        }
        guard connection.tls!.session.applicationProtocol == expected else {
            throw .unprocessed(TransferError(.tlsConnectError, "TLS connect error: the server chose another protocol than last time"))
        }
        connection.setupDeadline = .none
        if isTaken { connection.finishEarlyData(until: Self.setupDeadline(deadline)) }
        reader.expectations.dropsTooEarly = isTaken
        return isTaken
    }

    /// As ``secureDeferred``, with what HTTP/2 has to say first and the request that's just been opened.
    func secureDeferredHTTP2(
        _ state: HTTP2State, _ connection: Connection, _ options: TransferOptions, deadline: Deadline, handler: inout some TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) {
        if state.connection.wantsTime { state.connection.measureRoundTrip(now: now()) }
        // (The request in it may have credentials. It's as large as all that's there from the start: if it grew, they'd stay where it was.)
        var bytes: [UInt8] = [], byteCount = 0
        defer { secureZero(&bytes) }
        for index in 0..<state.connection.segmentCount { byteCount &+= state.connection.segment(at: index).bytes.byteCount }
        bytes.reserveCapacity(byteCount)
        while state.connection.hasOutput {
            let count = Self.appendSegment(state.connection, to: &bytes)
            _ = state.connection.didSend(count)
        }
        guard try !secureDeferred(connection, sending: bytes.span.bytes, options, deadline: deadline, handler: &handler, info: &info) else { return }
        do { try connection.send(bytes.span.bytes, RawSpan(), until: deadline) } catch { throw .socket(error) }
    }

    private static func appendSegment(_ http2: borrowing HTTP2ClientConnection, to bytes: inout [UInt8]) -> Int {
        let segment = http2.segment(at: 0)
        bytes.append(copying: segment.bytes)
        return segment.bytes.byteCount
    }
}
