internal import Bytes
internal import BytesSockets
internal import Darwin
internal import HTTP2
internal import HTTPBytes

/// HTTP/2's side of a connection: what streams share, and buffers kept from one to the next.
final class HTTP2State {
    var connection: HTTP2ClientConnection
    /// Whether a stream's window opens with what's consumed of it.
    let holdsWindows: Bool
    var fields = HTTPFieldStore()
    /// The request body's next bytes, which frames are sent from.
    var body = UploadWindow()

    /// The server wants no more of the current request's body (a reset without an error, after its response).
    var uploadIsUnwanted = false

    /// - Parameter bodyWindow: ``ParallelLimits/bodyWindow``, or 0: windows open as data arrives.
    init(bodyWindow: Int = 0) {
        var options = HTTP2ClientOptions.asCurl
        holdsWindows = bodyWindow > 0
        if holdsWindows { (options.opensWindowsOnArrival, options.streamWindowSize, options.windowsFollowPath) = (false, bodyWindow, true) }
        connection = HTTP2ClientConnection(options: options)
    }
}

extension HTTP2ClientOptions {
    /// A request with more fields than the server says it takes is sent, for the server to refuse.
    static var asCurl: Self {
        var options = Self()
        options.checksServerHeaderListSize = false
        return options
    }
}

extension Connection {
    /// Starts HTTP/2 on it: its preface goes with the first request.
    ///
    /// - Parameter bodyWindow: As ``HTTP2State/init(bodyWindow:)``'s, whose driver then says what's consumed.
    func startHTTP2(bodyWindow: Int = 0) {
        let state = HTTP2State(bodyWindow: bodyWindow)
        http2 = state
        received.reserveCapacity(Swift.max(state.connection.minimumReceiveCapacity &* 2, received.capacity))
    }

    /// Whether another stream can be opened, once what has come since the last one (settings, pings, a farewell) is dealt with.
    var isReadyForAnotherStream: Bool {
        guard let http2 else { return false }
        while true {
            guard let (consumed, needsMore) = try? Self.skipEvent(&http2.connection, received) else { return false }
            received.consume(consumed)
            guard needsMore else { continue }
            let count = tls == nil ? receiveNow() : receiveSecurelyNow()
            guard count != 0 else { return false }
            if count < 0 { break }
        }
        return http2.connection.canOpenStream
    }

    private static func skipEvent(_ connection: inout HTTP2ClientConnection, _ received: borrowing ByteBuffer) throws(HTTP2Error) -> (consumed: Int, needsMore: Bool) {
        var consumed = 0
        if case .needsMore = try connection.next(in: received.unread, consumed: &consumed) { return (consumed, true) }
        return (consumed, false)
    }
}

extension Client {
    /// Makes the request whose head is written in `head` on a stream of its own, and reads its response.
    func runHTTP2(
        _ connection: Connection, _ url: borrowing HTTPURL, _ body: RequestBody, _ options: TransferOptions, deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) {
        let state = connection.http2!
        if !deadline.isNone || options.reportsProgress { connection.makeNonblocking() }
        var isUploading = true
        if case .none = body { isUploading = false }
        let isUploadRequest = isUploading
        info.expectedUpload = body.byteCount ?? -1
        try checkMethod(options)
        let stream = try openStream(state, url, endStream: !isUploading)
        if connection.isDeferred { try secureDeferredHTTP2(state, connection, options, deadline: deadline, handler: &handler, info: &info) }
        if isUploading {
            connection.makeNonblocking()
            connection.prepareToUpload(of: body.byteCount)
        }
        var upload = Upload(head: RawSpan(), body: body, isChunked: false, supplied: supplied, observer: options.sentBody)
        defer {
            consumedStream = upload.consumedStream
            state.body.release()
            if isUploadRequest { connection.finishSealingUpload() }
        }
        /// The body bytes in `state.body` that are in frames already.
        var framed = 0
        var isBodyRead = false, isSourceReady = false, hasSaidSent = false
        state.uploadIsUnwanted = false
        while !reader.isOver(isBodyWanted: (isUploading || framed > 0) && !state.uploadIsUnwanted) {
            var waitsForSource = false, waitsForWindow = false
            // The body: read some, and frame what the windows allow.
            if isUploading {
                if state.body.isEmpty, !isBodyRead {
                    do { waitsForSource = try !upload.fill(&state.body, isReady: &isSourceReady, isRead: &isBodyRead) } catch { throw .socket(error) }
                }
                let count = state.body.unreadByteCount &- framed
                if !waitsForSource, count > 0 || isBodyRead {
                    if let taken = state.connection.sendData(byteCount: count, endStream: isBodyRead, on: stream) {
                        framed &+= taken
                        if taken == count, isBodyRead { isUploading = false }
                        waitsForWindow = taken < count && !state.connection.hasOutput
                    } else {
                        isUploading = false
                    }
                }
            }
            // Everything there is to send, or as much as the socket takes.
            let isBlocked: Bool
            do { isBlocked = try send(state, on: connection, framed: &framed, &info) } catch {
                // The server stopped listening; it may have said why first.
                while !reader.isDone, let count = try? receiveBytes(connection, options, deadline, handler: &handler, info: info), count > 0 {
                    try Self.readEvents(state, connection, stream, &reader, handler: &handler, info: &info)
                }
                // (Without a body, all that's left to send is of the connection's own.)
                if reader.isDone, reader.finalStatus >= 300 || !isUploadRequest { break }
                throw .socket(error)
            }
            if !isUploading, !isBlocked, !hasSaidSent {
                hasSaidSent = true
                info.sent = now()
                handler.didSend(info)
            }
            // More to send and nothing in its way: on with it, but for what the server has to say meanwhile.
            if isUploading, !waitsForSource, !waitsForWindow, !isBlocked {
                if options.reportsProgress { try watch(info, deadline, handler: &handler) }
                if !deadline.isNone, now() >= deadline.time { throw .socket(.timedOut) }
                guard connection.hasWholeRecord || waitUntilReady(connection.descriptor, for: Int16(POLLIN), Deadline(time: 0)) != 0 else { continue }
            } else if isBlocked || waitsForSource {
                let events = waitForUpload(connection, source: waitsForSource ? upload.descriptorToWaitFor() : -1, Int16(POLLIN), isBlocked: isBlocked, options, deadline)
                guard events.any else {
                    if !deadline.isNone, now() >= deadline.time { throw .socket(.timedOut) }
                    try watch(info, deadline, handler: &handler)
                    continue
                }
                if events.source { isSourceReady = true }
                guard events.readable else { continue }
            }
            // (What came through a tunnel may be the proxy's alone: that's no reason to wait here for the server.)
            if isBlocked || isUploading && !waitsForWindow, !connection.hasArrived() { continue }
            let room = connection.received.availableCapacity
            let count = try receiveBytes(connection, options, deadline, handler: &handler, info: info)
            guard count > 0 else {
                if reader.hasBegun { throw .transfer(.unfinishedBody) }
                throw .closed(.brokenHTTP2)
            }
            try Self.readEvents(state, connection, stream, &reader, handler: &handler, info: &info)
            // (A reset takes back the frames not begun.)
            if framed > 0 { framed = state.connection.framedByteCount(on: stream) }
            if options.reportsProgress { try watch(info, deadline, handler: &handler) }
            try prepareToReceiveMore(connection, count, of: room, deadline)
        }
        // The response is all there. A request that isn't is of no use any more (RFC 9113 §8.1).
        if isUploading || framed > 0 {
            state.connection.cancel(stream, .noError)
            framed = state.connection.framedByteCount(on: stream)
        }
        _ = try? send(state, on: connection, framed: &framed, &info)
        // A frame that's begun must be finished, or the connection is lost.
        if framed > 0 || connection.hasUnsent { reader.abandonConnection() }
    }

    /// `-X`'s word is one: the head is text here, which another could add to.
    func checkMethod(_ options: TransferOptions) throws(ExchangeFailure) {
        guard let method = options.request.customMethod else { return }
        guard !method.isEmpty, method.allSatisfy({ HTTPCharacters.token.contains($0) }) else {
            throw .transfer(TransferError(.malformedURL, "A method HTTP doesn't allow"))
        }
    }

    /// Opens the stream for the request written in `head`: what `-v` shows is what's sent.
    func openStream(_ state: HTTP2State, _ url: borrowing HTTPURL, endStream: Bool) throws(ExchangeFailure) -> HTTP2StreamID {
        // (A copy of the reference, whose memory the spans below borrow.)
        let head = head
        defer { if state.fields.hasNeverIndexed { state.fields.clear() } }
        let text = head.span.bytes, parts = try StreamedRequestHead(text, fields: &state.fields)
        do {
            return try state.connection.openStream(method: text.extracting(parts.method), scheme: url.scheme.name.bytes, authority: text.extracting(parts.authority),
                                                   path: text.extracting(parts.path), fields: state.fields, endStream: endStream)
        } catch {
            switch error {
            case .tooManyStreams, .connectionClosing: throw .unprocessed(.brokenHTTP2)
            case .invalidRequest, .invalidField, .headerListTooLarge, .extendedConnectUnsupported: throw .transfer(TransferError(.sendError, "A request HTTP/2 doesn't allow"))
            }
        }
    }

    /// Sends what waits.
    ///
    /// - Returns: Whether some still does, the socket being full.
    private func send(_ state: HTTP2State, on connection: Connection, framed: inout Int, _ info: inout TransferInfo) throws(SocketFailure) -> Bool {
        while state.connection.hasOutput {
            let count = try Self.sendSegment(state.connection, state.body, on: connection)
            guard count >= 0 else {
                guard errno == EAGAIN || errno == EINTR || errno == ENOBUFS else { throw .system(errno) }
                // Without a body on its way the socket blocks, and a full one was waited for.
                return true
            }
            let ours = state.connection.didSend(count)
            state.body.consume(ours)
            framed &-= ours
            info.uploaded &+= ours
        }
        guard connection.pushSealed() else {
            guard errno == EAGAIN || errno == EINTR || errno == ENOBUFS else { throw .system(errno) }
            return true
        }
        return false
    }

    static func sendSegment(_ http2: borrowing HTTP2ClientConnection, _ body: borrowing UploadWindow, on connection: Connection) throws(SocketFailure) -> Int {
        let segment = http2.segment(at: 0)
        return try connection.sendGathered(segment.bytes, body.unread.extracting(first: segment.bodyByteCount))
    }

    /// Goes through what has come, giving the stream's part to the reader.
    private static func readEvents(
        _ state: HTTP2State, _ connection: Connection, _ stream: HTTP2StreamID, _ reader: inout ResponseReader,
        handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) {
        var isRefused = false
        do throws(TransferError) {
            reading: while true {
                let (consumed, outcome) = try readEvent(&state.connection, connection.received, stream, &reader, handler: &handler, info: &info)
                connection.received.consume(consumed)
                switch outcome {
                case .more: break
                case .needsMore: break reading
                case .unwantedUpload: state.uploadIsUnwanted = true
                case .refused:
                    isRefused = true
                    break reading
                }
            }
            try handler.flush()
        } catch {
            try? handler.flush()
            // What goes wrong after the whole response is the connection's affair (which isn't used again).
            if error.code == .http2, reader.isDone { return }
            throw .transfer(error)
        }
        // Nothing was done with the request: it can be made again, whatever it is.
        if isRefused { throw .unprocessed(.refused(stream)) }
    }

    /// What an event comes to for the request at hand.
    private enum EventOutcome {
        case more, needsMore
        /// The response is all there, and the rest of the request isn't wanted.
        case unwantedUpload
        /// The server says that it did nothing with the request.
        case refused
    }

    /// One event.
    private static func readEvent(
        _ http2: inout HTTP2ClientConnection, _ received: borrowing ByteBuffer, _ stream: HTTP2StreamID, _ reader: inout ResponseReader,
        handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo
    ) throws(TransferError) -> (consumed: Int, outcome: EventOutcome) {
        var consumed = 0
        let event: HTTP2ClientEvent
        do { event = try http2.next(in: received.unread, consumed: &consumed) } catch {
            throw .brokenHTTP2(error.code)
        }
        switch event {
        case let .head(id, status) where id == stream: reader.beginHead(status, version: .http2, info: &info)
        case let .field(id, field) where id == stream: try reader.addField(field, handler: &handler, info: &info)
        case let .headEnd(id, _) where id == stream: try reader.endHead(handler: &handler, info: &info)
        case let .data(id, bytes) where id == stream: try reader.addBody(bytes, handler: &handler, info: &info)
        case let .trailers(id) where id == stream: reader.isReadingTrailers = true
        case let .end(id) where id == stream: try reader.endBody(handler: &handler)
        case let .reset(id, reset) where id == stream:
            try handler.flush()
            if reset.isUnprocessed, !reader.hasBegun { return (consumed, .refused) }
            guard reader.isDone, reset.code == .noError else { throw reset.transferError(stream) }
            return (consumed, .unwantedUpload)
        case .needsMore: return (consumed, .needsMore)
        default: break
        }
        return (consumed, .more)
    }
}

extension HTTP2StreamReset {
    func transferError(_ stream: HTTP2StreamID) -> TransferError {
        switch cause {
        case .peer, .goingAway: TransferError(.http2Stream, "HTTP/2 stream \(stream.rawValue) was not closed cleanly: \(code) (err \(code.rawValue))")
        case .contentLengthMismatch: TransferError(.http2Stream, "HTTP/2 stream \(stream.rawValue) ended with another length than announced")
        case .headerListTooLarge: .headTooLarge
        default: TransferError(.http2Stream, "Invalid HTTP/2 response: \(cause)")
        }
    }
}

/// A request's head as HTTP/2 and HTTP/3 send it, found in the text `-v` shows.
struct StreamedRequestHead {
    var method: Range<Int>
    var target: Range<Int>
    /// What's asked for of the server itself: a proxy is told of the rest by the scheme and the authority.
    var path: Range<Int>
    /// `Host`'s value, which isn't among the fields.
    var authority = 0..<0

    /// - Parameter fields: Gets the other fields.
    init(_ text: RawSpan, fields: inout HTTPFieldStore) throws(Client.ExchangeFailure) {
        fields.removeAll(keepingCapacity: true)
        // The request line: method, target, version.
        let lineEnd = text.firstByteOffset(where: { $0.matching(0x0D) }) ?? text.byteCount
        let methodEnd = Swift.min(text.firstByteOffset(where: { $0.matching(0x20) }) ?? lineEnd, lineEnd)
        method = 0..<methodEnd
        target = methodEnd &+ 1..<Swift.max(methodEnd &+ 1, lineEnd &- (" HTTP/2" as StaticString).utf8CodeUnitCount)
        let places = Self.places(in: text, target)
        path = places.path
        authority = places.authority
        var position = lineEnd &+ 2
        while position < text.byteCount, let end = text.firstByteOffset(where: { $0.matching(0x0A) }, from: position) {
            let start = position
            position = end &+ 1
            guard let colon = text.firstByteOffset(where: { $0.matching(0x3A) }, from: start), colon < end else { continue }
            let name = text.extracting(start..<colon)
            // Without the blanks around it, or the carriage return.
            var first = colon &+ 1, last = end
            while first < last, Self.isBlank(text.byte(at: first)) { first &+= 1 }
            while last > first, Self.isBlank(text.byte(at: last &- 1)) { last &-= 1 }
            if name.equalsIgnoringASCIICase("host") {
                if places.authority.isEmpty { authority = first..<last }
                continue
            }
            // (Out of the tables that compress heads, where it would stay for as long as the connection does: as curl.)
            let isSecret = name.equalsIgnoringASCIICase("authorization") || name.equalsIgnoringASCIICase("proxy-authorization")
            do { try fields.append(name: name, value: text.extracting(first..<last), flags: isSecret ? HTTPFieldStore.neverIndexed : 0) } catch {
                throw .transfer(TransferError(.sendError, "A header field HTTP doesn't allow"))
            }
        }
    }

    /// `target`'s authority, empty if it has none, and what's after it.
    ///
    /// For a proxy the authority is the server the request goes to: `Host`, which may name any other, has no say in that.
    private static func places(in text: RawSpan, _ target: Range<Int>) -> (authority: Range<Int>, path: Range<Int>) {
        // (As nearly all of them do.)
        guard !target.isEmpty, text.byte(at: target.lowerBound) != UInt8(ascii: "/") else { return (0..<0, target) }
        for prefix in ["http://", "https://"] as [StaticString] {
            guard target.count > prefix.utf8CodeUnitCount, text.extracting(target).extracting(first: prefix.utf8CodeUnitCount).equalsIgnoringASCIICase(prefix) else { continue }
            let start = target.lowerBound &+ prefix.utf8CodeUnitCount
            var end = start
            while end < target.upperBound, text.byte(at: end) != UInt8(ascii: "/") { end &+= 1 }
            guard end < target.upperBound else { break }
            return (start..<end, end..<target.upperBound)
        }
        return (0..<0, target)
    }

    private static func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0D }
}
