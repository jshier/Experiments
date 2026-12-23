internal import Bytes
internal import BytesQUIC
internal import BytesTLS
internal import Darwin
internal import HTTP3
internal import HTTPBytes

/// HTTP/3's side of a connection: QUIC on its socket, HTTP/3 in QUIC's streams, and buffers kept from one request to the next.
final class HTTP3State {
    let session: QUICSession
    var connection: HTTP3ClientConnection
    var fields = HTTPFieldStore()
    /// The request body's next bytes, which frames are written from.
    var body = ByteBuffer(capacity: 1)
    /// Everything of the current response has arrived, read or not.
    var isFinished = false
    /// The server wants no more of the current request's body, and why.
    var stopCode: HTTP3ErrorCode?

    /// - Precondition: The session's handshake is complete.
    init?(_ session: QUICSession) {
        // (A server that allows fewer than three isn't an HTTP/3 one: RFC 9114 §6.2.)
        guard let control = session.quic.openStream(bidirectional: false), let encoder = session.quic.openStream(bidirectional: false),
              let decoder = session.quic.openStream(bidirectional: false) else { return nil }
        self.session = session
        connection = HTTP3ClientConnection(control: HTTP3StreamID(control.rawValue), encoder: HTTP3StreamID(encoder.rawValue),
                                           decoder: HTTP3StreamID(decoder.rawValue))
    }

    /// Whether another request can be made on it, once what has come since the last one is dealt with.
    var isReadyForAnotherStream: Bool {
        var reader = ResponseReader(), nobody = NoResponse(), info = TransferInfo()
        do {
            _ = try session.step(until: .none, waits: false)
            // (No stream has that number: a client's are multiples of 4.)
            try readEvents(QUICStreamID(rawValue: .max), &reader, handler: &nobody, info: &info)
        } catch { return false }
        return !connection.isClosingOrFailed && session.quic.availableStreamCount() > 0
    }

    // MARK: Writing

    /// Gives QUIC what HTTP/3 has to say, as far as the streams' buffers take it.
    ///
    /// - Returns: How many bytes of ``body`` that was.
    func writeSegments() -> Int {
        var ours = 0
        while let (stream, written, isEnd) = Self.writeSegment(connection, body, to: &session.quic) {
            let count = connection.didSend(written, on: stream)
            body.consume(count)
            ours &+= count
            if isEnd { session.quic.finish(QUICStreamID(rawValue: stream.rawValue)) }
        }
        return ours
    }

    private static func writeSegment(
        _ http3: borrowing HTTP3ClientConnection, _ body: borrowing ByteBuffer, to quic: inout QUICClientConnection
    ) -> (stream: HTTP3StreamID, written: Int, isEnd: Bool)? {
        guard let segment = http3.nextSegment else { return nil }
        let id = QUICStreamID(rawValue: segment.stream.rawValue)
        var written = segment.bytes.byteCount > 0 ? quic.write(segment.bytes, to: id) : 0
        if written == segment.bytes.byteCount, segment.bodyByteCount > 0 { written &+= quic.write(body.unread.extracting(first: segment.bodyByteCount), to: id) }
        return (segment.stream, written, segment.endsStream && written == segment.byteCount)
    }

    // MARK: Reading

    /// Goes through what has happened, giving `stream`'s part to the reader.
    func readEvents(
        _ stream: QUICStreamID, _ reader: inout ResponseReader, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo
    ) throws(Client.ExchangeFailure) {
        do throws(HTTP3Failure) {
            while let event = session.quic.nextEvent() {
                switch event {
                case let .streamReadable(id): try read(id, isFinished: id == stream && isFinished, stream, &reader, handler: &handler, info: &info)
                case let .streamFinished(id):
                    if id == stream { isFinished = true }
                    try read(id, isFinished: true, stream, &reader, handler: &handler, info: &info)
                case let .streamReset(id, code):
                    let reset: HTTP3StreamReset?
                    do { reset = try connection.didReset(HTTP3StreamID(id.rawValue), code: HTTP3ErrorCode(rawValue: code)) } catch { throw .connection(error) }
                    if let reset, id == stream, !reader.isDone { throw .stream(reset) }
                case let .streamStopped(id, code):
                    do { try connection.didStopSending(HTTP3StreamID(id.rawValue)) } catch { throw .connection(error) }
                    if id == stream { stopCode = HTTP3ErrorCode(rawValue: code) }
                case let .streamWritable(id): connection.didBecomeWritable(HTTP3StreamID(id.rawValue))
                case .closed: throw .closed
                case .certificateDecision, .established, .confirmed, .streamsAvailable: break
                }
            }
            do { try handler.flush() } catch { throw .transfer(error) }
        } catch {
            try? handler.flush()
            // What goes wrong after the whole response is the connection's affair (which isn't used again).
            if reader.isDone, !error.isTransfer { return }
            throw failure(error, stream, reader)
        }
    }

    /// What can end an exchange, before it's put in curl's words.
    private enum HTTP3Failure: Error {
        case transfer(TransferError)
        case stream(HTTP3StreamReset)
        case connection(HTTP3Error)
        case closed

        var isTransfer: Bool { if case .transfer = self { true } else { false } }
    }

    private func failure(_ failure: HTTP3Failure, _ stream: QUICStreamID, _ reader: borrowing ResponseReader) -> Client.ExchangeFailure {
        switch failure {
        case let .transfer(error): return .transfer(error)
        case let .stream(reset):
            let error = reset.transferError(stream)
            return reset.isUnprocessed && !reader.hasBegun ? .unprocessed(error) : .transfer(error)
        case let .connection(error):
            let code = switch error { case let .connection(code), let .stream(code): code }
            session.quic.close(code: code.rawValue, now: now())
            return .transfer(TransferError(.http3, "HTTP/3 connection error: \(code)"))
        case .closed:
            let error = session.quic.error?.transferError() ?? TransferError(.http3, "HTTP/3 connection closed")
            // As a kept TCP connection that turns out to be gone; but one that was asked, pinged, and stayed silent isn't that.
            return reader.hasBegun || session.quic.error == .idleTimeout ? .transfer(error) : .lost(error)
        }
    }

    /// Reads all there is on a stream.
    private func read(
        _ id: QUICStreamID, isFinished: Bool, _ stream: QUICStreamID, _ reader: inout ResponseReader,
        handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo
    ) throws(HTTP3Failure) {
        var hasUnblocked = false
        while true {
            // (The bytes are in a ring: the stream ends after the last of its two pieces.)
            let result = try Self.readEvent(&connection, session.quic, id, isFinished: isFinished, stream, &reader, handler: &handler, info: &info)
            // What the handler was given is the stream's own memory, which the server may fill again once it's consumed.
            if result.consumed > 0 {
                do { try handler.flush() } catch { throw .transfer(error) }
                session.quic.consume(result.consumed, from: id)
            }
            switch result.next {
            case .more: continue
            case .unblocked: hasUnblocked = true
            case let .stop(id, code): session.quic.stopReceiving(id, code: code.rawValue)
            case let .reset(reset):
                if reset.cause != .peer { session.quic.cancel(stream, code: reset.code.rawValue) }
                if !reader.isDone { throw .stream(reset) }
            case let .needsMore(isEnd):
                guard isEnd || result.consumed == 0 || session.quic.readableByteCount(of: id) == 0 else { continue }
                // A response that waited for the fields that just came. (It doesn't wait twice for the same: this goes one deep.)
                if hasUnblocked, id != stream { try read(stream, isFinished: self.isFinished, stream, &reader, handler: &handler, info: &info) }
                return
            }
        }
    }

    private enum Next {
        case more, unblocked
        case needsMore(isEnd: Bool)
        case stop(QUICStreamID, HTTP3ErrorCode)
        case reset(HTTP3StreamReset)
    }

    /// One event.
    private static func readEvent(
        _ http3: inout HTTP3ClientConnection, _ quic: borrowing QUICClientConnection, _ id: QUICStreamID, isFinished: Bool, _ stream: QUICStreamID,
        _ reader: inout ResponseReader, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo
    ) throws(HTTP3Failure) -> (consumed: Int, next: Next) {
        let isEnd = isFinished && quic.readableBytes(of: id).byteCount == quic.readableByteCount(of: id)
        let ours = HTTP3StreamID(stream.rawValue)
        var consumed = 0
        let event: HTTP3ClientEvent
        do { event = try http3.next(in: quic.readableBytes(of: id), isFinished: isEnd, on: HTTP3StreamID(id.rawValue), consumed: &consumed) } catch { throw .connection(error) }
        do throws(TransferError) {
            switch event {
            case let .head(id, status) where id == ours: reader.beginHead(status, version: .http3, info: &info)
            case let .field(id, field) where id == ours:
                if reader.isReadingTrailers {
                    try handler.receiveTrailer(field)
                } else {
                    try reader.addField(field, handler: &handler, info: &info)
                }
            case let .headEnd(id, _) where id == ours: try reader.endHead(handler: &handler, info: &info)
            case let .data(id, bytes) where id == ours: try reader.addBody(bytes, handler: &handler, info: &info)
            case let .trailers(id) where id == ours: reader.isReadingTrailers = true
            case let .end(id) where id == ours: try reader.endBody(handler: &handler)
            case let .reset(id, reset) where id == ours: return (consumed, .reset(reset))
            case let .unblocked(id) where id == ours: return (consumed, .unblocked)
            case let .stopReceiving(id, code): return (consumed, .stop(QUICStreamID(rawValue: id.rawValue), code))
            case .needsMore: return (consumed, .needsMore(isEnd: isEnd))
            default: break
            }
        } catch { throw .transfer(error) }
        return (consumed, .more)
    }
}

/// Between requests nobody is there to be told of a response.
private struct NoResponse: ~Copyable, ResponseHandler {
    mutating func receiveField(_: HTTPFieldView) {}
    mutating func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .discard }
    mutating func receiveBody(_: RawSpan) throws(TransferError) {}
    mutating func receiveTrailer(_: HTTPFieldView) throws(TransferError) {}
    mutating func flush() throws(TransferError) {}
}

// MARK: - A request

extension Client {
    /// Makes the request whose head is written in `head` on a stream of its own, and reads its response.
    func runHTTP3(
        _ state: HTTP3State, _ url: borrowing HTTPURL, _ kind: RequestKind, _ body: RequestBody, _ options: TransferOptions, deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) {
        var isUploading = true
        if case .none = body { isUploading = false }
        info.expectedUpload = body.byteCount ?? -1
        try checkMethod(options)
        let isIdempotent = Self.isIdempotent(options.request.customMethod, kind)
        state.isFinished = false
        state.stopCode = nil
        let stream = try newStream(state, deadline: deadline, handler: &handler, info: &info)
        do throws(ExchangeFailure) { try openStream(state, stream, url, endStream: !isUploading) } catch {
            state.session.quic.cancel(stream, code: HTTP3ErrorCode.requestCancelled.rawValue)
            throw error
        }
        if isUploading {
            state.body.removeAll()
            state.body.reserveCapacity(HTTP2State.bodyByteCount)
        }
        var upload = Upload(head: RawSpan(), body: body, isChunked: false)
        defer { consumedStream = upload.consumedStream }
        /// The body bytes in `state.body` that are in frames already.
        var framed = 0
        let hasBody = isUploading
        var isBodyRead = false, isSourceReady = false, hasSaidSent = false
        do throws(ExchangeFailure) {
            while true {
                if state.stopCode != nil {
                    isUploading = false
                    framed = 0
                }
                if reader.isDone {
                    // A success before all of the body is there doesn't mean that the rest isn't wanted, unless the server says so
                    // (RFC 9114 §4.1), and what's written is only in QUIC's hands, which this process moves: it's done when the
                    // server has it.
                    if !hasBody || reader.finalStatus >= 300 || state.stopCode == .noError { break }
                    if let code = state.stopCode { throw .transfer(TransferError(.http3, "HTTP/3 stream \(stream.rawValue) stopped by server (\(code))")) }
                    if !isUploading, framed == 0, state.session.quic.isDelivered(stream) { break }
                    if state.session.quic.error != nil || state.connection.failure != nil {
                        throw .transfer(TransferError(.partialFile, "transfer closed with outstanding read data remaining"))
                    }
                }
                var waitsForSource = false
                // The body: read some, and frame it.
                if isUploading {
                    if state.body.isEmpty, !isBodyRead {
                        do {
                            switch try upload.take(into: &state.body, isReady: isSourceReady) {
                            case .bytes: isBodyRead = try upload.isAtEnd
                            case .waits: waitsForSource = true
                            case .end: isBodyRead = true
                            }
                        } catch { throw .socket(error, canResend: false) }
                        isSourceReady = false
                    }
                    let count = state.body.unreadByteCount &- framed
                    if !waitsForSource, count > 0 || isBodyRead {
                        if let taken = state.connection.sendData(byteCount: count, endStream: isBodyRead, on: HTTP3StreamID(stream.rawValue)) {
                            framed &+= taken
                            if taken == count, isBodyRead { isUploading = false }
                        } else {
                            isUploading = false
                            framed = 0
                        }
                    }
                }
                let ours = state.writeSegments()
                framed &-= Swift.min(ours, framed)
                info.uploaded &+= ours
                // (Written is QUIC's now, which sends it as the network allows.)
                if !isUploading, framed == 0, !hasSaidSent {
                    hasSaidSent = true
                    info.sent = now()
                    handler.didSend(info)
                }
                // With room for more of the body, only a look at what has come.
                let hasMore = isUploading && !waitsForSource && framed == 0
                let limit = options.reportsProgress ? deadline.earlier(Deadline(after: 1_000_000_000, from: now())) : deadline
                do {
                    if try state.session.step(until: limit, source: waitsForSource ? upload.sourceDescriptor : -1, waits: !hasMore) { isSourceReady = true }
                } catch { throw .socket(error, canResend: isIdempotent) }
                do { try state.readEvents(stream, &reader, handler: &handler, info: &info) } catch {
                    // The server may have acted on it: only what can be done twice is asked again.
                    if case let .lost(reason) = error, !isIdempotent { throw .transfer(reason) }
                    throw error
                }
                if options.reportsProgress { do { try handler.progress(info) } catch { throw .transfer(error) } }
                // (Whatever is still to come: the answer, or the rest of the body's way.)
                if !deadline.isNone, now() >= deadline.time, !reader.isDone || hasBody && !state.session.quic.isDelivered(stream) {
                    throw .socket(.timedOut, canResend: false)
                }
            }
        } catch {
            state.connection.cancel(HTTP3StreamID(stream.rawValue))
            state.session.quic.cancel(stream, code: HTTP3ErrorCode.requestCancelled.rawValue)
            throw error
        }
        // The response is all there. A request that isn't is of no use any more (RFC 9114 §4.1).
        if isUploading || framed > 0 {
            state.connection.cancel(HTTP3StreamID(stream.rawValue))
            state.session.quic.cancel(stream, code: HTTP3ErrorCode.noError.rawValue)
        }
        _ = state.writeSegments()
        try? state.session.sendDatagrams()
    }

    /// A stream for a request, waited for if the server allows none yet.
    private func newStream(
        _ state: HTTP3State, deadline: Deadline, handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) -> QUICStreamID {
        while true {
            if let stream = state.session.quic.openStream() { return stream }
            guard !state.connection.isClosingOrFailed else { throw .unprocessed(TransferError(.http3, "The HTTP/3 connection is closing")) }
            do { _ = try state.session.step(until: deadline) } catch { throw .socket(error, canResend: true) }
            // (No stream has that number.)
            try state.readEvents(QUICStreamID(rawValue: .max), &reader, handler: &handler, info: &info)
            if !deadline.isNone, now() >= deadline.time { throw .socket(.timedOut, canResend: false) }
        }
    }

    private func openStream(_ state: HTTP3State, _ stream: QUICStreamID, _ url: borrowing HTTPURL, endStream: Bool) throws(ExchangeFailure) {
        // (A copy of the reference, whose memory the spans below borrow.)
        let head = head
        let text = head.span.bytes, parts = try StreamedRequestHead(text, fields: &state.fields)
        do {
            try state.connection.openStream(HTTP3StreamID(stream.rawValue), method: text.extracting(parts.method), scheme: url.scheme.name.bytes,
                                            authority: text.extracting(parts.authority), path: text.extracting(parts.target),
                                            fields: state.fields, endStream: endStream)
        } catch {
            switch error {
            case .connectionClosing: throw .unprocessed(TransferError(.http3, "The HTTP/3 connection is closing"))
            default: throw .transfer(TransferError(.sendError, "A request HTTP/3 doesn't allow"))
            }
        }
    }
}

// MARK: - A connection

extension Client {
    /// How long a server that says nothing at all is waited for when there's another address, or TCP, to turn to: a round trip to the
    /// other side of the world. Its first answer comes after one; wrongly given up, it costs HTTP/2 in place of HTTP/3.
    private static let silenceLimit: UInt64 = 300_000_000

    /// A QUIC connection to one of `addresses`, tried in turn, and HTTP/3 on it.
    ///
    /// - Parameter hasAlternative: Whether something else will be tried if this fails.
    func connectHTTP3(
        to addresses: [SocketAddress], for route: Route, _ options: TransferOptions, hasAlternative: Bool, deadline: Deadline
    ) throws(HTTP3ConnectFailure) -> Connection {
        var last = HTTP3ConnectFailure.system(ECONNREFUSED)
        // Silence is waited for once if TCP comes next, whatever the number of addresses, and never for more than half the time there is.
        let started = now()
        let patience = deadline.isNone ? Self.silenceLimit : Swift.min(Self.silenceLimit, (Swift.max(deadline.time, started) &- started) / 2)
        for (index, address) in addresses.enumerated() {
            let isLast = index == addresses.count &- 1 && !hasAlternative
            let silenceEnds = isLast ? Deadline.none : Deadline(time: (hasAlternative ? started : now()) &+ patience)
            if hasAlternative, index > 0, now() >= silenceEnds.time { break }
            guard let descriptor = QUICSession.open(address) else {
                last = .system(errno)
                continue
            }
            // (Its end closes the socket.)
            let connection = Connection(descriptor: descriptor, isNonblocking: true, route: route)
            do throws(HTTP3ConnectFailure) {
                let session = QUICSession(descriptor: descriptor, isLoopback: address.isLoopback, TLSClientConfiguration(
                    serverName: String(decoding: route.securedName ?? [], as: UTF8.self), applicationProtocols: [[UInt8]("h3".utf8)]
                ))
                try handshake(session, route, options, until: deadline, silenceEnds: silenceEnds)
                guard let state = HTTP3State(session) else { throw .transfer(TransferError(.quicConnect, "QUIC: the server allows no streams")) }
                connection.http3 = state
                return connection
            } catch {
                last = error
                // A server that's there and isn't trusted, or time that has run out, isn't a reason to ask another.
                switch error {
                case .untrusted: throw error
                case .timedOut where !deadline.isNone && now() >= deadline.time: throw error
                default: continue
                }
            }
        }
        throw last
    }

    enum HTTP3ConnectFailure: Error {
        case timedOut
        case system(Int32)
        case untrusted(TransferError)
        case transfer(TransferError)
    }

    private func handshake(_ session: QUICSession, _ route: Route, _ options: TransferOptions, until deadline: Deadline, silenceEnds: Deadline) throws(HTTP3ConnectFailure) {
        while true {
            do { _ = try session.step(until: session.quic.hasReceivedPacket ? deadline : deadline.earlier(silenceEnds)) } catch {
                if case let .system(code) = error { throw .system(code) }
                throw .timedOut
            }
            while let event = session.quic.nextEvent() {
                switch event {
                case .certificateDecision:
                    if options.tls.verifies {
                        do throws(Connection.CertificateRefusal) { try verify(session.quic.certificateChain, host: route.securedName ?? [], options.tls) } catch {
                            session.quic.rejectCertificate(error.alert, now: now())
                            try? session.sendDatagrams()
                            throw .untrusted(error.reason)
                        }
                    }
                    session.quic.acceptCertificate(now: now())
                case .established: return
                case .closed: throw .transfer(session.quic.error?.transferError() ?? TransferError(.quicConnect, "QUIC connection closed"))
                default: break
                }
            }
            let time = now()
            if time >= (session.quic.hasReceivedPacket ? deadline : deadline.earlier(silenceEnds)).time { throw .timedOut }
        }
    }
}

private extension QUICConnectionError {
    /// The server's words, or anyone's who can send a first packet, without what a terminal would act on.
    static func shown(_ reason: [UInt8]) -> String {
        String(decoding: reason.prefix(200).map { (0x20..<0x7F).contains($0) ? $0 : UInt8(ascii: "?") }, as: UTF8.self)
    }

    func transferError() -> TransferError {
        switch self {
        case let .protocolError(code): TransferError(.quicConnect, "QUIC: the server broke the protocol: \(code)")
        case let .tls(error): error.connectError()
        case let .peerClosed(code, reason):
            TransferError(.quicConnect, "QUIC: the server closed the connection: \(code)\(reason.isEmpty ? "" : ": " + Self.shown(reason))")
        case let .peerApplicationClosed(code, _): TransferError(.http3, "HTTP/3: the server closed the connection: \(HTTP3ErrorCode(rawValue: code))")
        case .versionNegotiation: TransferError(.quicConnect, "QUIC: the server doesn't speak version 1")
        case .idleTimeout: TransferError(.receiveError, "QUIC: the server went silent")
        case .statelessReset: TransferError(.receiveError, "QUIC: the server forgot the connection")
        case .closed: TransferError(.quicConnect, "QUIC connection closed")
        }
    }
}

private extension HTTP3StreamReset {
    func transferError(_ stream: QUICStreamID) -> TransferError {
        switch cause {
        case .peer, .goingAway: TransferError(.http3, "HTTP/3 stream \(stream.rawValue) reset by server (\(code))")
        case .contentLengthMismatch: TransferError(.http3, "HTTP/3 stream \(stream.rawValue) ended with another length than announced")
        case .fieldSectionTooLarge: TransferError(.receiveError, "Too large response headers: more than \(ResponseReader.maximumHeadByteCount)")
        default: TransferError(.http3, "Invalid HTTP/3 response: \(cause)")
        }
    }
}
