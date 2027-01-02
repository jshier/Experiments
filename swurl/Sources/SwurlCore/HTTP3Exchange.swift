internal import Bytes
internal import BytesQUIC
internal import BytesSockets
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
    var body = UploadWindow()
    /// Everything of the current response has arrived, read or not.
    var isFinished = false
    /// The server wants no more of the current request's body, and why.
    var stopCode: HTTP3ErrorCode?
    /// Whether the server's settings are where the next connection finds them.
    var hasNotedSettings = false
    /// What ``isReadyForAnotherStream`` reads events with, which are none of a response's: it's kept because one has memory.
    private var nobodysReader = ResponseReader()

    /// - Precondition: The session's handshake is complete, or it takes early data.
    init?(_ session: QUICSession, _ options: HTTP3ClientOptions = HTTP3ClientOptions()) {
        // (A server that allows fewer than three isn't an HTTP/3 one: RFC 9114 §6.2.)
        guard let control = session.quic.openStream(bidirectional: false), let encoder = session.quic.openStream(bidirectional: false),
              let decoder = session.quic.openStream(bidirectional: false) else { return nil }
        self.session = session
        connection = HTTP3ClientConnection(control: HTTP3StreamID(control.rawValue), encoder: HTTP3StreamID(encoder.rawValue),
                                           decoder: HTTP3StreamID(decoder.rawValue), options: options)
    }

    /// How long a server without a request left to answer may take to allow another stream, which it needn't ever: one that does says so about when it ends
    /// the last, or with its handshake.
    func allowanceTime(_ allowance: UInt64 = streamAllowance) -> UInt64 { now() &+ 2 &* session.quic.roundTrip &+ allowance }

    static let streamAllowance: UInt64 = 50_000_000

    /// Whether another request can be made on it, once what has come since the last one is dealt with.
    var isReadyForAnotherStream: Bool {
        var nobody = NoResponse(), info = TransferInfo()
        do {
            // (Not when a datagram has just come, and nothing after it: what comes now, or a moment after this look, the request finds.)
            if !session.isUpToDate { _ = try session.step(until: .none, waits: false) }
            // (No stream has that number: a client's are multiples of 4.)
            try readEvents(QUICStreamID(rawValue: .max), &nobodysReader, handler: &nobody, info: &info)
        } catch { return false }
        return !connection.isClosingOrFailed && session.quic.availableStreamCount() > 0
    }

    /// Goes on until the server's settings are there. (Nothing else is asked for yet, so nothing else comes.)
    func waitForSettings(until deadline: Deadline) throws(SocketFailure) {
        var nobody = NoResponse(), info = TransferInfo()
        while !connection.hasPeerSettings {
            _ = writeSegments()
            _ = try session.step(until: deadline)
            do throws(Client.ExchangeFailure) { try readEvents(QUICStreamID(rawValue: .max), &nobodysReader, handler: &nobody, info: &info) } catch {
                throw switch error {
                case let .transfer(error), let .lost(error), let .closed(error), let .unprocessed(error): .transfer(error)
                case let .socket(error): error
                }
            }
            if !deadline.isNone, now() >= deadline.time, !connection.hasPeerSettings { throw .timedOut }
        }
    }

    // MARK: Writing

    /// Gives QUIC what HTTP/3 has to say, as far as the streams' buffers take it.
    ///
    /// - Returns: How many bytes of ``body`` that was.
    func writeSegments() -> Int {
        var ours = 0
        while let (stream, written, isEnd) = connection.giveSegment(body.unread, to: &session.quic) {
            let count = connection.didSend(written, on: stream)
            body.consume(count)
            ours &+= count
            if isEnd { session.quic.finish(QUICStreamID(rawValue: stream.rawValue)) }
        }
        return ours
    }

    // MARK: Reading

    /// Goes through what has happened, giving `stream`'s part to the reader.
    func readEvents(
        _ stream: QUICStreamID, _ reader: inout ResponseReader, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo
    ) throws(Client.ExchangeFailure) {
        // (However it ends: a server may close the connection with its first answer.)
        defer { noteSettings() }
        do throws(HTTP3Failure) {
            while let event = session.quic.nextEvent() {
                switch event {
                case let .streamReadable(id): try read(id, isFinished: id == stream && isFinished, stream, &reader, handler: &handler, info: &info)
                case let .streamFinished(id):
                    if id == stream { isFinished = true }
                    try read(id, isFinished: true, stream, &reader, handler: &handler, info: &info)
                case let .streamReset(id, code, _):
                    let reset: HTTP3StreamReset?
                    do { reset = try connection.didReset(HTTP3StreamID(id.rawValue), code: HTTP3ErrorCode(rawValue: code)) } catch { throw .connection(error) }
                    if let reset, id == stream, !reader.isDone { throw .stream(reset) }
                case let .streamStopped(id, code, _):
                    do { try connection.didStopSending(HTTP3StreamID(id.rawValue)) } catch { throw .connection(error) }
                    if id == stream { stopCode = HTTP3ErrorCode(rawValue: code) }
                case let .streamWritable(id): connection.didBecomeWritable(HTTP3StreamID(id.rawValue))
                case .closed: throw .closed
                case .certificateDecision, .established, .confirmed, .streamsAvailable, .streamDiscarded: break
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

    /// What a connection's end before an answer is. One that was asked, pinged, and stayed silent isn't a kept one that turns out to be gone.
    static func failure(_ reason: QUICConnectionError?, _ error: TransferError) -> Client.ExchangeFailure {
        switch reason {
        case .idleTimeout: .transfer(error)
        case .statelessReset: .lost(error)
        default: .closed(error)
        }
    }

    private func failure(_ failure: HTTP3Failure, _ stream: QUICStreamID, _ reader: borrowing ResponseReader) -> Client.ExchangeFailure {
        switch failure {
        case let .transfer(error): return .transfer(error)
        case let .stream(reset):
            let error = reset.transferError(stream)
            return reset.isUnprocessed && !reader.hasBegun ? .unprocessed(error) : .transfer(error)
        case let .connection(error):
            session.quic.close(code: error.code.rawValue, now: now())
            return .transfer(.brokenHTTP3(error.code))
        case .closed:
            let error = session.quic.error?.transferError() ?? .closedHTTP3
            return reader.hasBegun ? .transfer(error) : Self.failure(session.quic.error, error)
        }
    }

    /// Reads all there is on a stream.
    private func read(
        _ id: QUICStreamID, isFinished: Bool, _ stream: QUICStreamID, _ reader: inout ResponseReader,
        handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo
    ) throws(HTTP3Failure) {
        var hasUnblocked = false
        while true {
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
                guard !session.quic.hasMore(of: id, afterConsuming: result.consumed, isEnd: isEnd) else { continue }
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
        let isEnd = quic.isLastPiece(of: id, isFinished: isFinished)
        let ours = HTTP3StreamID(stream.rawValue)
        var consumed = 0
        let event: HTTP3ClientEvent
        do { event = try http3.next(in: quic.readableBytes(of: id), isFinished: isEnd, on: HTTP3StreamID(id.rawValue), consumed: &consumed) } catch { throw .connection(error) }
        do throws(TransferError) {
            switch event {
            case let .head(id, status) where id == ours: reader.beginHead(status, version: .http3, info: &info)
            case let .field(id, field) where id == ours: try reader.addField(field, handler: &handler, info: &info)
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
    /// (A value without a size has no address of its own, and ThreadSanitizer takes an `inout` of one for changes of whatever is there.)
    private let size: UInt8 = 0

    mutating func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .discard }
    mutating func receiveBody(_: RawSpan) throws(TransferError) {}
}

// MARK: - A request

extension Client {
    /// Makes the request whose head is written in `head` on a stream of its own, and reads its response.
    func runHTTP3(
        _ state: HTTP3State, _ connection: Connection, _ url: borrowing HTTPURL, _ body: RequestBody, _ options: TransferOptions, deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) {
        var isUploading = true
        if case .none = body { isUploading = false }
        info.expectedUpload = body.byteCount ?? -1
        try checkMethod(options)
        state.isFinished = false
        state.stopCode = nil
        let stream = try newStream(state, deadline: deadline, handler: &handler, info: &info)
        do throws(ExchangeFailure) { try openStream(state, stream, url, endStream: !isUploading) } catch {
            state.session.quic.cancel(stream, code: HTTP3ErrorCode.requestCancelled.rawValue)
            throw error
        }
        // (What came with the handshake's end is looked at before the socket is: there may be all of the answer, and nobody there any more.)
        var mayHaveAnswer = connection.isDeferred
        if mayHaveAnswer { try secureDeferredHTTP3(state, connection, options, deadline: deadline, handler: &handler, info: &info) }
        var upload = Upload(head: RawSpan(), body: body, isChunked: false, supplied: supplied, observer: options.sentBody)
        defer {
            consumedStream = upload.consumedStream
            state.body.release()
        }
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
                // (What's written is only in QUIC's hands, which this process moves: it's out when the server has it.)
                if reader.isOver(isBodyWanted: hasBody && state.stopCode != .noError) { break }
                if reader.isDone {
                    if let code = state.stopCode { throw .transfer(TransferError(.http3, "HTTP/3 stream \(stream.rawValue) stopped by server (\(code))")) }
                    if !isUploading, framed == 0, state.session.quic.isDelivered(stream) { break }
                    if state.session.quic.error != nil || state.connection.failure != nil {
                        throw .transfer(.unfinishedBody)
                    }
                }
                var waitsForSource = false
                // The body: read some, and frame it.
                if isUploading {
                    if state.body.isEmpty, !isBodyRead {
                        do { waitsForSource = try !upload.fill(&state.body, isReady: &isSourceReady, isRead: &isBodyRead) } catch { throw .socket(error) }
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
                // (A body that doesn't say how long it is may be any.)
                let expected = info.expectedDownload < 0 ? info.downloaded > 0 ? .max : 0 : info.expectedDownload &- info.downloaded
                if mayHaveAnswer { mayHaveAnswer = false } else {
                    do {
                        if try state.session.step(until: limit, source: waitsForSource ? upload.descriptorToWaitFor() : -1, waits: !hasMore, expecting: expected) { isSourceReady = true }
                    } catch { throw .socket(error) }
                }
                try state.readEvents(stream, &reader, handler: &handler, info: &info)
                if options.reportsProgress { try watch(info, deadline, session: state.session, handler: &handler) }
                // (Whatever is still to come: the answer, or the rest of the body's way.)
                if !deadline.isNone, now() >= deadline.time, !reader.isDone || hasBody && !state.session.quic.isDelivered(stream) {
                    throw .socket(.timedOut)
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

    /// A stream for a request, waited for a moment if the server allows none yet: then another connection is tried, as with `-Z`.
    private func newStream(
        _ state: HTTP3State, deadline: Deadline, handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) -> QUICStreamID {
        var limit = Deadline.none
        while true {
            if let stream = state.session.quic.openStream() { return stream }
            guard !state.connection.isClosingOrFailed else { throw .unprocessed(.closingHTTP3) }
            if limit.isNone { limit = Deadline(time: state.allowanceTime()) }
            do { _ = try state.session.step(until: deadline.earlier(limit)) } catch { throw .socket(error) }
            // (No stream has that number.)
            try state.readEvents(QUICStreamID(rawValue: .max), &reader, handler: &handler, info: &info)
            if !deadline.isNone, now() >= deadline.time { throw .socket(.timedOut) }
            if now() >= limit.time { throw .unprocessed(TransferError(.http3, "The server allows no HTTP/3 requests")) }
        }
    }

    func openStream(_ state: HTTP3State, _ stream: QUICStreamID, _ url: borrowing HTTPURL, endStream: Bool) throws(ExchangeFailure) {
        // (A copy of the reference, whose memory the spans below borrow.)
        let head = head
        defer { if state.fields.hasNeverIndexed { state.fields.clear() } }
        let text = head.span.bytes, parts = try StreamedRequestHead(text, fields: &state.fields)
        do {
            try state.connection.openStream(HTTP3StreamID(stream.rawValue), method: text.extracting(parts.method), scheme: url.scheme.name.bytes,
                                            authority: text.extracting(parts.authority), path: text.extracting(parts.target),
                                            fields: state.fields, endStream: endStream)
        } catch {
            switch error {
            case .connectionClosing: throw .unprocessed(.closingHTTP3)
            default: throw .transfer(TransferError(.sendError, "A request HTTP/3 doesn't allow"))
            }
        }
    }
}

// MARK: - A connection

extension Client {
    /// QUIC's handshake under way with one address.
    final class QUICAttempt {
        let session: QUICSession
        private let webTransport: WebTransportConnectionOptions?
        /// Until the attempt wins.
        private var connection: Connection?
        /// The round trip on its socket, if that was another connection's.
        let keptRoundTrip: UInt64?

        /// - Parameter takesKeptSocket: Whether one that's kept will do: then the server may not answer, though it would on a new one.
        init?(
            _ address: SocketAddress, _ route: Route, _ configuration: TLSClientConfiguration, _ options: TransferOptions, _ context: ConnectionContext, bodyWindow: Int,
            takesKeptSocket: Bool = false
        ) {
            let keeper = context.socketKeeper(for: route, to: address, options.connection), kept = takesKeptSocket ? keeper?.take() : nil
            // (Without a place on one, it gets a socket of its own.)
            let line = context.line(for: route, to: address, options.connection)
            keptRoundTrip = kept?.roundTrip
            func open() -> Int32? { QUICSession.open(address, from: route.way.localEnd, options.connection) }
            guard let descriptor = line?.socket.descriptor ?? kept?.descriptor ?? open() ?? (context.makesRoom(after: errno) ? open() : nil) else { return nil }
            // (Its end closes the socket, or leaves it.)
            let connection = Connection(descriptor: descriptor, isNonblocking: true, route: route, terms: options.connection.terms, line: line)
            connection.socketKeeper = keeper
            if kept != nil { connection.socketUse = .handedOn } else if line != nil { connection.socketUse = options.connection.datagramSockets }
            self.connection = connection
            var configuration = configuration
            connection.prepareToResume(&configuration, route.security, context)
            connection.sessionKeeper?.origin = SessionOrigin(address)
            webTransport = options.webTransport
            session = QUICSession(descriptor: descriptor, isLoopback: address.isLoopback, configuration, options.webTransport?.quic ?? Self.quicConfiguration(bodyWindow: bodyWindow),
                                  keeping: connection.sessionKeeper, on: line)
        }

        /// With ``ParallelLimits/bodyWindow``, that for each stream. The connection's is given again only once half of it is consumed: with every other stream held
        /// back, the one that's read has a window left in the other half.
        private static func quicConfiguration(bodyWindow: Int) -> QUICConfiguration {
            var configuration = QUICConfiguration()
            guard bodyWindow > 0 else { return configuration }
            (configuration.streamReceiveWindow, configuration.windowsFollowPath) = (bodyWindow, true)
            configuration.connectionReceiveWindow = 2 * (ParallelConnection.maximumStreamCount + 1) * bodyWindow
            return configuration
        }

        /// A server that has answered is told that it's not wanted.
        deinit {
            guard let connection else { return }
            connection.hasGoneSilent = session.hasGoneSilent
            if session.quic.hasReceivedPacket { session.finish() }
        }

        /// The connection with HTTP/3 on it, once the handshake is complete.
        func win() throws(HTTP3ConnectFailure) -> Connection {
            guard let connection, let state = HTTP3State(session, webTransport?.http3 ?? HTTP3ClientOptions()) else {
                throw .transfer(TransferError(.quicConnect, "QUIC: the server allows no streams"))
            }
            connection.http3 = state
            self.connection = nil
            return connection
        }
    }

    /// Attempts that TCP was faster than, kept until TLS is up over it, two round trips later. Nothing is waited for: whether datagrams come through at all is seen by then, and a server that
    /// was only slower isn't taken for one that's never heard (``BlockedDatagrams``). (Nothing had come from any when TCP won.)
    final class QUICWitness {
        private let attempts: [QUICAttempt], isDoubtful: Bool, route: Route, blocked: BlockedDatagrams

        init(_ attempts: [QUICAttempt], isDoubtful: Bool, _ route: Route, _ blocked: BlockedDatagrams) {
            (self.attempts, self.isDoubtful, self.route, self.blocked) = (attempts, isDoubtful, route, blocked)
        }

        func judge() {
            // (How the attempt itself does no longer matters.)
            for attempt in attempts { _ = try? attempt.session.step(until: .none, waits: false) }
            if attempts.contains(where: { $0.session.firstHeard != nil }) { blocked.remove(route) } else if !isDoubtful {
                // (Remembered already, that isn't put off: one day QUIC is to have its start again.)
                blocked.add(route)
            }
        }
    }

    func quicConfiguration(for route: Route) throws(TransferError) -> TLSClientConfiguration {
        let tls = route.security
        var configuration = TLSClientConfiguration(serverName: String(decoding: route.securedName ?? [], as: UTF8.self), applicationProtocols: [[UInt8]("h3".utf8)], minimumVersion: .tls1_3)
        try tls.choices.apply(to: &configuration)
        configuration.serverKeyUsage = .asOpenSSL
        configuration.keyLog = context.keyLog
        configuration.identity = try identity(tls)
        configuration.requestsCertificateStatus = tls.asksStatus
        return configuration
    }

    /// A connection to one of `addresses` with HTTP/3 on it, or, if `plain` is given and TCP wins ``ProtocolRace``, a TCP connection for that route,
    /// with nothing on it yet.
    func connectHTTP3(
        to addresses: [SocketAddress], for route: Route, orByTCP plain: Route?, _ options: TransferOptions, deadline: Deadline
    ) throws(HTTP3ConnectFailure) -> Connection {
        let configuration: TLSClientConfiguration
        do { configuration = try quicConfiguration(for: route) } catch { throw .transfer(error) }
        var waiting = ConnectionRace.interleaved(addresses)[...]
        // (Whom TCP doesn't stand by has nothing to turn to, and learns nothing.)
        let isDoubtful = plain != nil && context.blockedDatagrams.contains(route)
        var race = ProtocolRace(addressCount: waiting.count, hasTCP: plain != nil, happyEyeballsDelay: options.connection.happyEyeballsDelay?.wholeNanoseconds ?? .max,
                                isQUICDoubtful: isDoubtful, at: now(), deadline: deadline.time)
        var attempts: [QUICAttempt] = [], tcp = ConnectionRace(to: addresses, options: options.connection)
        /// Whether a server has said anything over QUIC.
        var hasHeard = false
        var isConnecting = false, last = HTTP3ConnectFailure.system(ECONNREFUSED)
        /// The address that was tried on a kept socket.
        var keptAddress: SocketAddress?
        /// Why TCP failed: the reason to tell, if there is one.
        var plainFailure: HTTP3ConnectFailure?
        while true {
            let time = now(), wake: UInt64
            if time >= deadline.time { throw .timedOut }
            if let abort, abort.isAborted { throw .system(ECANCELED) }
            switch race.next(at: time) {
            case .startQUIC:
                guard let address = waiting.popFirst(), let attempt = QUICAttempt(address, route, configuration, options, context, bodyWindow: bodyWindow, takesKeptSocket: keptAddress == nil) else {
                    last = .system(errno)
                    race.didFailQUIC(at: time)
                    continue
                }
                if let roundTrip = attempt.keptRoundTrip {
                    keptAddress = address
                    race.didTakeKeptSocket(at: time, patience: context.keptSocketPatience, roundTrip: roundTrip)
                }
                attempts.append(attempt)
                continue
            case .startQUICAnew:
                // (Beside the other, which may still be answered. A session or a token that one took is spent.)
                guard let keptAddress, let attempt = QUICAttempt(keptAddress, route, configuration, options, context, bodyWindow: bodyWindow) else {
                    last = .system(errno)
                    race.didFailQUIC(at: time)
                    continue
                }
                attempts.append(attempt)
                continue
            case .startTCP:
                isConnecting = true
                continue
            case .useTCP:
                guard let plain else { preconditionFailure("TCP won without having been asked") }
                let connection = tcp.takeConnection(for: plain, deadline: deadline)
                if hasHeard { context.blockedDatagrams.remove(route) } else { connection.witness = QUICWitness(attempts, isDoubtful: isDoubtful, route, context.blockedDatagrams) }
                return connection
            case .giveUp: throw plainFailure ?? last
            case let .wait(until): wake = until
            }

            // QUIC first: what comes at the same time as TCP's connection counts.
            var hasNews = false
            for index in attempts.indices.reversed() {
                do {
                    if try advance(attempts[index].session, route, options) {
                        if isDoubtful { context.blockedDatagrams.remove(route) }
                        return try attempts[index].win()
                    }
                } catch {
                    // A server that's there and isn't trusted isn't a reason to ask another.
                    if case .untrusted = error { throw error }
                    last = error
                    let attempt = attempts.remove(at: index)
                    if attempt.session.firstHeard != nil { hasHeard = true }
                    if attempt.keptRoundTrip != nil, attempt.session.firstHeard == nil, case .system = error { race.didFailKeptSocket(at: now()) } else {
                        if attempt.keptRoundTrip != nil { race.didHearKeptSocket() }
                        race.didFailQUIC(at: now())
                    }
                    hasNews = true
                }
            }
            if let heard = attempts.compactMap(\.session.firstHeard).min() {
                race.didHear(at: heard)
                hasHeard = true
            }
            if attempts.contains(where: { $0.keptRoundTrip != nil && $0.session.firstHeard != nil }) { race.didHearKeptSocket() }
            // (Nothing new is started while a server answers.)
            let isAnswering = race.isAnswering(at: time)
            if isConnecting, !tcp.isConnected, !isAnswering {
                do { try tcp.advance(at: time) } catch {
                    plainFailure = if case let .system(code) = error { .system(code) } else { .timedOut }
                    race.didFailTCP()
                    (isConnecting, hasNews) = (false, true)
                }
            }
            if isConnecting, tcp.isConnected || tcp.isOver {
                if tcp.isConnected {
                    race.didConnectTCP()
                } else {
                    plainFailure = .system(tcp.lastError)
                    race.didFailTCP()
                }
                (isConnecting, hasNews) = (false, true)
            }
            guard !hasNews else { continue }

            var entries: [pollfd] = [], limit = Swift.min(wake, deadline.time)
            for attempt in attempts {
                // (Something has come since it was looked at, if there's nothing to wait for.)
                if let own = attempt.session.beginWaiting() { entries += [own.0, own.1] } else { limit = 0 }
                limit = Swift.min(limit, attempt.session.isQuiet ? Swift.min(attempt.session.wakeTime, attempt.session.waitLimit) : 0)
            }
            let ownCount = entries.count
            entries += tcp.attempts.map { pollfd(fd: $0, events: Int16(POLLOUT), revents: 0) }
            // (The race knows its own.)
            if let abort { entries.append(abort.pollEntry) }
            if isConnecting, !isAnswering { limit = Swift.min(limit, tcp.wakeTime) }
            // Unsafe: `poll` reads and writes the entries. Safe: it's given their count.
            let ready = entries.withUnsafeMutableBufferPointer { unsafe poll($0.baseAddress, nfds_t($0.count), Deadline(time: limit).pollTimeout) }, error = errno
            for attempt in attempts { attempt.session.endWaiting() }
            if ready < 0, error != EINTR { throw .system(error) }
            if ready > 0 { tcp.take(entries.dropFirst(ownCount)) }
        }
    }

    enum HTTP3ConnectFailure: Error {
        case timedOut
        case system(Int32)
        case untrusted(TransferError)
        case transfer(TransferError)
    }

    /// Goes on with a handshake as far as it goes without waiting, or for a few rounds: a server that always has more to say mustn't keep
    /// the caller from its clock. (Then the session isn't quiet.)
    ///
    /// - Parameter state: What's on it already, if there's early data.
    /// - Returns: Whether it's complete.
    func advance(_ session: QUICSession, _ route: Route, _ options: TransferOptions, _ state: HTTP3State? = nil) throws(HTTP3ConnectFailure) -> Bool {
        for _ in 0..<8 {
            do { _ = try session.step(until: .none, waits: false) } catch {
                if case let .system(code) = error { throw .system(code) }
                throw .timedOut
            }
            while let event = session.quic.nextEvent() {
                switch event {
                case .certificateDecision:
                    do throws(Connection.CertificateRefusal) {
                        try verify(session.quic.certificateChain, status: session.quic.certificateStatus, host: route.securedName ?? [], route.security, for: options)
                    } catch {
                        session.quic.rejectCertificate(error.alert, now: now())
                        try? session.sendDatagrams()
                        throw .untrusted(error.reason)
                    }
                    session.quic.acceptCertificate(now: now())
                case .established: return true
                case let .streamWritable(id): state?.connection.didBecomeWritable(HTTP3StreamID(id.rawValue))
                case .closed: throw .transfer(session.quic.error?.transferError(isConnecting: true) ?? .closedQUIC)
                default: break
                }
            }
            if session.isQuiet { break }
        }
        return false
    }
}

extension QUICConnectionError {
    /// The server's words, or anyone's who can send a first packet, without what a terminal would act on.
    private static func shown(_ reason: [UInt8]) -> String {
        String(decoding: reason.prefix(200).map { (0x20..<0x7F).contains($0) ? $0 : UInt8(ascii: "?") }, as: UTF8.self)
    }

    /// - Parameter isConnecting: Whether the handshake was still under way. A server refuses a client's certificate after it, for one.
    func transferError(isConnecting: Bool = false) -> TransferError {
        switch self {
        case let .protocolError(code): TransferError(.quicConnect, "QUIC: the server broke the protocol: \(code)")
        case let .tls(error): error.connectError()
        case let .peerClosed(code, reason):
            TransferError(isConnecting ? .quicConnect : .receiveError, "QUIC: " + (code.alert?.sentence ?? "the server closed the connection: \(code)") + (reason.isEmpty ? "" : ": " + Self.shown(reason)))
        case let .peerApplicationClosed(code, _): TransferError(.http3, "HTTP/3: the server closed the connection: \(HTTP3ErrorCode(rawValue: code))")
        case .versionNegotiation: TransferError(.quicConnect, "QUIC: the server doesn't speak version 1")
        case .idleTimeout: TransferError(.receiveError, "QUIC: the server went silent")
        case .statelessReset: TransferError(.receiveError, "QUIC: the server forgot the connection")
        case .closed: .closedQUIC
        }
    }
}

extension HTTP3StreamReset {
    func transferError(_ stream: QUICStreamID) -> TransferError {
        switch cause {
        case .peer, .goingAway: TransferError(.http3, "HTTP/3 stream \(stream.rawValue) reset by server (\(code))")
        case .contentLengthMismatch: TransferError(.http3, "HTTP/3 stream \(stream.rawValue) ended with another length than announced")
        case .fieldSectionTooLarge: .headTooLarge
        default: TransferError(.http3, "Invalid HTTP/3 response: \(cause)")
        }
    }
}
