internal import Bytes
internal import BytesCrypto
internal import BytesSockets
internal import BytesTLS
internal import Darwin
internal import HTTP2
internal import HTTPBytes

/// Requests and responses on a ``ParallelClient``'s connections. Nothing here waits: each function does what can be done now, and has the queue say when
/// there's more.
extension Connection {
    /// How often in a row bytes may come without anything of use in them (TLS's own records, one after the other).
    private static let maximumFruitlessCount = 1000

    /// Receives what there is.
    ///
    /// - Parameter fruitless: Receives in a row that brought nothing, kept from one call to the next.
    /// - Returns: The bytes added to ``received``: 0 when the other end has finished sending, `nil` when nothing has come.
    func receiveReady(_ fruitless: inout Int) throws(SocketFailure) -> Int? {
        if hasEarlyAnswer {
            hasEarlyAnswer = false
            return received.unreadByteCount
        }
        while true {
            if tls != nil {
                let opened = try openRecords()
                if opened > 0 {
                    fruitless = 0
                    return opened
                }
                if tls!.session.status == .peerClosed { return 0 }
                fruitless &+= 1
                guard fruitless < Self.maximumFruitlessCount else { throw .tls(.failed(TLSFailure(.unexpectedMessage))) }
                // An answer to a key update, for instance. What the socket doesn't take now stays sealed.
                if tls!.session.hasPendingOutput, tls!.session.status == .connected, tls!.outgoing.isEmpty {
                    do { try flushSecure(until: Deadline(time: 0)) } catch { guard case .timedOut = error else { throw error } }
                }
            }
            let count = tls == nil ? receiveNow() : receiveEncryptedAvailable(MSG_DONTWAIT)
            if count > 0, tls != nil { continue }
            if count == 0, tls != nil { do { try tls!.session.receiveEnd() } catch { throw .tls(error) } }
            if count >= 0 { return count }
            switch errno {
            case EINTR: continue
            case EAGAIN: return nil
            case let error: throw .system(error)
            }
        }
    }
}

// MARK: - HTTP/1.1

extension ParallelClient {
    /// Sends the request whose head is written, or as much of it as goes.
    func sendRequest(of transfer: ParallelTransfer, _ framing: RequestFraming, on connection: ParallelConnection) {
        let body = transfer.course.writer.sentBody(framing), socket = connection.connection
        transfer.isRefused = false
        transfer.info.expectedUpload = body.byteCount ?? -1
        var small: [UInt8] = []
        var isSmall = !framing.isChunked && !framing.expectsContinue
        switch body {
        case .none:
            transfer.info.expectedUpload = 0
            isSmall = true
        case let .bytes(bytes) where bytes.count <= Client.inlineBodyByteCount: small = bytes
        default: isSmall = false
        }
        let head = client.head
        guard isSmall else {
            socket.prepareToUpload(of: body.byteCount)
            transfer.body = OutgoingBody(head: head.span.bytes, body, isChunked: framing.isChunked, transfer, observer: transfer.course.options.sentBody)
            setSending(transfer, framing.expectsContinue ? .head : .body)
            return sendBody(of: transfer, on: connection)
        }
        // All of it at once, nearly always.
        transfer.course.options.sentBody?.willSendBody(small.span.bytes)
        let count: Int
        do throws(SocketFailure) {
            count = try socket.sendAvailable(head.span.bytes, small.span.bytes)
            guard count >= 0 || errno == EAGAIN || errno == EINTR || errno == ENOBUFS else { throw .system(errno) }
        } catch { return end(transfer, .failed(.socket(error))) }
        let sent = Swift.max(count, 0), fromHead = Swift.min(sent, head.count), fromBody = sent &- fromHead
        transfer.info.uploaded = fromBody
        guard sent == head.count &+ small.count, !socket.hasUnsent else {
            transfer.body = OutgoingBody(head: head.span.bytes.extracting(droppingFirst: fromHead), fromBody == small.count ? .none : .bytes([UInt8](small[fromBody...])),
                                         isChunked: false, transfer, observer: nil)
            transfer.body!.sentBefore = fromBody
            setSending(transfer, .body)
            return watchWriting(connection, true)
        }
        didSend(transfer)
    }

    func didSend(_ transfer: ParallelTransfer) {
        transfer.info.sent = now()
        transfer.target.didSend(transfer.info)
    }

    /// Sends some more of a request, as far as its body's source, the socket, and the others' turn allow.
    func sendBody(of transfer: ParallelTransfer, on connection: ParallelConnection) {
        guard transfer.outcome == nil else { return }
        if let webSocket = transfer.course.writer.webSocket, webSocket.isOpen { return sendMessages(of: transfer, webSocket, on: connection) }
        for _ in 0..<Self.sendsPerTurn where !connection.isPaused {
            guard let body = transfer.body else {
                // Something of TLS's own.
                return watchWriting(connection, !connection.connection.pushSealed() && errno == EAGAIN)
            }
            let step: Upload.Step
            do throws(SocketFailure) {
                switch transfer.sending {
                case .head:
                    step = try body.upload.sendHead(on: connection.connection)
                    if step == .done {
                        setSending(transfer, .awaitingContinue(Deadline.limit(transfer.course.options.request.expectTimeout, from: now()).time))
                        return watchWriting(connection, false)
                    }
                case .body:
                    // An answer that isn't a success, before the body is out: it isn't wanted.
                    if transfer.reader.finalStatus >= 300 { return stopSending(transfer, on: connection) }
                    step = try body.upload.send(on: connection.connection)
                    transfer.info.uploaded = body.sentBefore &+ body.upload.bodyByteCount
                case .awaitingContinue, .done, .failed: return watchWriting(connection, false)
                }
                switch step {
                case .progress: pace(transfer, on: connection)
                case .blocked: return watchWriting(connection, true)
                case .needsSource:
                    guard isSourceReady(body) else { return watchWriting(connection, false) }
                    try body.upload.readSource()
                case .done:
                    watchWriting(connection, false)
                    transfer.reader.didSendBody()
                    transfer.dropBody()
                    setSending(transfer, .done)
                    connection.connection.finishSealingUpload()
                    didSend(transfer)
                    if transfer.reader.isDone { end(transfer, .complete) }
                    return
                }
            } catch { return didFailSending(transfer, error, on: connection) }
        }
        // The others' turn; this one's comes again at once, unless it's been too fast.
        if !connection.isPaused { watchWriting(connection, true) }
    }

    /// The server answered before it had the body, which stops there.
    private func stopSending(_ transfer: ParallelTransfer, on connection: ParallelConnection) {
        if case .awaitingContinue = transfer.sending {} else { transfer.reader.abandonConnection() }
        transfer.isRefused = transfer.reader.finalStatus == 417 && transfer.reader.expectations.dropsRefusedExpectation
        watchWriting(connection, false)
        transfer.dropBody()
        setSending(transfer, .done)
        connection.connection.finishSealingUpload()
        if !transfer.isRefused { didSend(transfer) }
        if transfer.reader.isDone { end(transfer, transfer.isRefused ? .refusedExpectation : .complete) }
    }

    /// The server may have said why before it stopped reading, so the response is read first.
    private func didFailSending(_ transfer: ParallelTransfer, _ failure: SocketFailure, on connection: ParallelConnection) {
        transfer.reader.abandonConnection()
        watchWriting(connection, false)
        transfer.dropBody()
        guard case .system = failure else { return end(transfer, .failed(.socket(failure))) }
        setSending(transfer, .failed(failure))
        if transfer.reader.isDone { return endResponse(transfer) }
        // (Not watched after an end.)
        watchReading(connection, true)
    }

    private func endResponse(_ transfer: ParallelTransfer) {
        // An error's answer explains the rest that wasn't sent. A success doesn't: the server can't have all of it.
        if case let .failed(failure) = transfer.sending, transfer.reader.finalStatus < 300 { return end(transfer, .failed(.socket(failure))) }
        end(transfer, transfer.isRefused ? .refusedExpectation : .complete)
    }

    /// Receives once.
    ///
    /// - Returns: Whether something came, and more may be wanted.
    func receiveResponse(on connection: ParallelConnection) -> Bool {
        let socket = connection.connection
        guard let transfer = connection.transfer, transfer.outcome == nil else {
            // Between requests only TLS has something to say; an end is an end.
            if connection.transfer == nil, !socket.isQuiet { close(connection) }
            return false
        }
        let room = socket.received.availableCapacity
        let count: Int?
        do { count = try socket.receiveReady(&connection.fruitlessCount) } catch {
            failResponse(transfer, .socket(error))
            return false
        }
        if socket.hasUnsent, transfer.body == nil { watchWriting(connection, true) }
        guard let count else { return false }
        didHear(on: connection)
        if let webSocket = transfer.course.writer.webSocket { return receiveMessages(count, of: transfer, webSocket, on: connection) }
        do throws(TransferError) {
            guard count > 0 else {
                guard transfer.reader.hasBegun else {
                    // An end before any answer is what a dead connection looks like.
                    failResponse(transfer, .socket(.system(0)))
                    return false
                }
                try transfer.reader.finish(handler: &transfer.target, info: transfer.info)
                if transfer.body == nil { endResponse(transfer) } else { watchReading(connection, connection.awaitsWindow) }
                return false
            }
            try transfer.reader.process(&socket.received, handler: &transfer.target, info: &transfer.info)
        } catch {
            failResponse(transfer, .transfer(error))
            return false
        }
        let status = transfer.reader.finalStatus
        if case .awaitingContinue = transfer.sending, transfer.reader.continues || status > 0 {
            if status == 417 { stopSending(transfer, on: connection) } else {
                setSending(transfer, .body)
                sendBody(of: transfer, on: connection)
            }
        } else if case .body = transfer.sending, status >= 300 {
            stopSending(transfer, on: connection)
        }
        guard transfer.outcome == nil else { return false }
        if transfer.reader.isDone {
            // (A success before the body is all out: the rest goes on, and nothing more is read.)
            if transfer.body == nil { endResponse(transfer) } else { watchReading(connection, connection.awaitsWindow) }
            return false
        }
        if isHeldBack(transfer) {
            watchReading(connection, connection.awaitsWindow)
            didHoldBack(on: connection)
            return false
        }
        pace(transfer, on: connection)
        // A full read says there's more where that came from: fewer, larger ones. (What's read in one go isn't held to a speed.)
        if count == room, !transfer.isPaced, socket.received.capacity < Client.largeBufferByteCount { socket.received.reserveCapacity(Client.largeBufferByteCount) }
        return true
    }

    private func failResponse(_ transfer: ParallelTransfer, _ failure: Client.ExchangeFailure) {
        // Nothing said why sending failed: that is the reason.
        if case let .failed(reason) = transfer.sending, !transfer.reader.hasBegun { return end(transfer, .failed(.socket(reason))) }
        end(transfer, .failed(failure))
    }
}

// MARK: - HTTP/2

extension ParallelClient {
    /// Opens a stream for the request whose head is written. It leaves with the others' at the end of the turn.
    func openStream(for transfer: ParallelTransfer, _ framing: RequestFraming, on connection: ParallelConnection) {
        let state = connection.connection.http2!, body = transfer.course.writer.sentBody(framing)
        var hasBody = true
        if case .none = body { hasBody = false }
        transfer.info.expectedUpload = body.byteCount ?? -1
        do throws(Client.ExchangeFailure) {
            try client.checkMethod(transfer.course.options)
            transfer.stream = try client.openStream(state, transfer.course.current, endStream: !hasBody)
            // (It may have been on a QUIC stream before, which came to nothing.)
            transfer.quicStream = nil
        } catch {
            transfer.connection = nil
            connection.servedCount &-= 1
            return end(transfer, .failed(error))
        }
        connection.add(transfer)
        if hasBody {
            if connection.bodies.isEmpty { connection.connection.prepareToSealUpload(of: body.byteCount) }
            transfer.body = OutgoingBody(head: RawSpan(), body, isChunked: false, transfer, observer: transfer.course.options.sentBody)
            connection.bodies.append(transfer.body!)
        } else {
            connection.unsaid.append(transfer)
        }
        sendSoon(connection)
    }

    // MARK: Sending

    /// Sends what waits, bodies in turns.
    func sendStreams(on connection: ParallelConnection) {
        var isBlocked = false, hasMore = false
        do throws(SocketFailure) {
            isBlocked = try sendFrames(on: connection)
            var rounds = Self.sendsPerTurn &+ connection.bodies.count
            while !isBlocked, !connection.isPaused, frameBody(on: connection) {
                let transfer = connection.framedBody?.transfer
                isBlocked = try sendFrames(on: connection)
                if let transfer { pace(transfer, on: connection) }
                rounds &-= 1
                hasMore = rounds == 0
                if hasMore { break }
            }
            if !isBlocked, !connection.connection.pushSealed() {
                guard Self.isFull else { throw .system(errno) }
                isBlocked = true
            }
        } catch {
            // The server stopped listening; it may have said why first.
            while !connection.isLost, receiveStreams(on: connection) {}
            return lose(connection) { _ in .socket(error) }
        }
        watchWriting(connection, isBlocked || hasMore && !connection.isPaused)
        if connection.bodies.isEmpty, connection.framedBody == nil, !isBlocked { connection.connection.finishSealingUpload() }
        guard !isBlocked, !connection.unsaid.isEmpty else { return }
        for transfer in connection.unsaid where transfer.connection === connection && transfer.outcome == nil { didSend(transfer) }
        connection.unsaid.removeAll(keepingCapacity: true)
    }

    private static var isFull: Bool { errno == EAGAIN || errno == EINTR || errno == ENOBUFS }

    /// Gives the socket, or TLS, the frames there are.
    ///
    /// - Returns: Whether some are left, the socket being full.
    private func sendFrames(on connection: ParallelConnection) throws(SocketFailure) -> Bool {
        let state = connection.connection.http2!
        if state.connection.wantsTime { state.connection.measureRoundTrip(now: now()) }
        while state.connection.hasOutput {
            let count = if let body = connection.framedBody {
                try Client.sendSegment(state.connection, body.window, on: connection.connection)
            } else {
                try Client.sendSegment(state.connection, state.body, on: connection.connection)
            }
            guard count >= 0 else {
                guard Self.isFull else { throw .system(errno) }
                return true
            }
            let ours = state.connection.didSend(count)
            guard ours > 0, let body = connection.framedBody else { continue }
            body.window.consume(ours)
            body.framedByteCount &-= ours
            body.transfer?.info.uploaded &+= ours
        }
        guard let body = connection.framedBody else { return false }
        connection.framedBody = nil
        if body.isFramed, let transfer = body.transfer, transfer.outcome == nil {
            transfer.dropBody()
            connection.unsaid.append(transfer)
            if transfer.isStreamComplete { end(transfer, .complete) }
        }
        return false
    }

    /// Has the next body whose turn it is, and that can go on, framed as far as the windows allow.
    ///
    /// - Returns: Whether there's one.
    private func frameBody(on connection: ParallelConnection) -> Bool {
        let state = connection.connection.http2!
        for _ in 0..<connection.bodies.count {
            let body = connection.bodies.removeFirst()
            guard let transfer = body.transfer, transfer.outcome == nil else { continue }
            if body.window.isEmpty, !body.isRead {
                do throws(SocketFailure) {
                    guard try readWindow(of: body) else {
                        connection.bodies.append(body)
                        continue
                    }
                } catch {
                    end(transfer, .failed(.socket(error)))
                    continue
                }
            }
            let count = body.window.unreadByteCount
            guard let taken = state.connection.sendData(byteCount: count, endStream: body.isRead, on: transfer.stream) else {
                // The stream takes no more: its response says the rest.
                transfer.dropBody()
                if transfer.isStreamComplete { end(transfer, .complete) }
                continue
            }
            if taken == count, body.isRead { body.isFramed = true } else { connection.bodies.append(body) }
            guard taken > 0 || body.isFramed else { continue }
            body.framedByteCount = taken
            connection.framedBody = body
            return true
        }
        return false
    }

    // MARK: Receiving

    /// Receives once, and gives each stream's transfer its part.
    ///
    /// - Returns: Whether something came, and more may be wanted.
    func receiveStreams(on connection: ParallelConnection) -> Bool {
        let socket = connection.connection, state = socket.http2!
        let room = socket.received.availableCapacity
        let count: Int?
        do { count = try socket.receiveReady(&connection.fruitlessCount) } catch {
            lose(connection) { _ in .socket(error) }
            return false
        }
        if socket.hasUnsent { watchWriting(connection, true) }
        guard let count else { return false }
        didHear(on: connection)
        guard count > 0 else {
            lose(connection) { transfer in
                if transfer.reader.hasBegun { return .transfer(.unfinishedBody) }
                return .closed(.brokenHTTP2)
            }
            return false
        }
        var failure: HTTP2Error?
        do throws(HTTP2Error) {
            while true {
                let (consumed, needsMore) = try readEvent(&state.connection, socket.received, connection)
                socket.received.consume(consumed)
                if needsMore { break }
            }
        } catch { failure = error }
        if state.connection.wantsTime { state.connection.measureRoundTrip(now: now()) }
        // The buffer is what they were given: they're done with it before it's used again.
        for transfer in touched {
            transfer.isTouched = false
            do { try transfer.target.flush() } catch { end(transfer, .failed(.transfer(error))) }
            if state.holdsWindows, !transfer.isHeldBack { tellConsumed(transfer, state) }
        }
        touched.removeAll(keepingCapacity: true)
        if let failure {
            lose(connection) { _ in .transfer(.brokenHTTP2(failure.code)) }
            return false
        }
        if connection.isIdle, state.connection.isClosingOrFailed {
            close(connection)
            return false
        }
        if hasPacing { for transfer in connection.transfers where transfer.isPaced { pace(transfer, on: connection) } }
        if state.connection.hasOutput || !connection.bodies.isEmpty { sendSoon(connection) }
        if count == room, socket.received.capacity < Client.largeBufferByteCount { socket.received.reserveCapacity(Client.largeBufferByteCount) }
        return true
    }

    /// Has the server know that a transfer is done with what it was given. (Of what nobody's given, a followed redirect's body, that's all of it at once.)
    func tellConsumed(_ transfer: ParallelTransfer, _ state: HTTP2State) {
        guard state.holdsWindows, transfer.untoldByteCount > 0 else { return }
        state.connection.didConsume(transfer.untoldByteCount, on: transfer.stream, now: now())
        transfer.untoldByteCount = 0
    }

    /// One event. What goes wrong with a transfer ends that one only.
    private func readEvent(
        _ http2: inout HTTP2ClientConnection, _ received: borrowing ByteBuffer, _ connection: ParallelConnection
    ) throws(HTTP2Error) -> (consumed: Int, needsMore: Bool) {
        var consumed = 0
        switch try http2.next(in: received.unread, consumed: &consumed) {
        case .needsMore: return (consumed, true)
        case let .head(id, status):
            guard let transfer = touch(id, connection) else { break }
            transfer.reader.beginHead(status, version: .http2, info: &transfer.info)
        case let .field(id, field):
            guard let transfer = touch(id, connection) else { break }
            do throws(TransferError) {
                try transfer.reader.addField(field, handler: &transfer.target, info: &transfer.info)
            } catch { end(transfer, .failed(.transfer(error))) }
        case let .headEnd(id, _):
            guard let transfer = touch(id, connection) else { break }
            do {
                try transfer.reader.endHead(handler: &transfer.target, info: &transfer.info)
                if transfer.isStreamComplete { end(transfer, .complete) }
            } catch { end(transfer, .failed(.transfer(error))) }
        case let .data(id, bytes):
            guard let transfer = touch(id, connection) else { break }
            if limits.bodyWindow > 0 { transfer.untoldByteCount &+= bytes.byteCount }
            do { try transfer.reader.addBody(bytes, handler: &transfer.target, info: &transfer.info) } catch { end(transfer, .failed(.transfer(error))) }
        case let .trailers(id): touch(id, connection)?.reader.isReadingTrailers = true
        case let .end(id):
            guard let transfer = touch(id, connection) else { break }
            do {
                try transfer.reader.endBody(handler: &transfer.target)
                if transfer.isStreamComplete { end(transfer, .complete) }
            } catch { end(transfer, .failed(.transfer(error))) }
        case let .reset(id, reset):
            guard let transfer = touch(id, connection) else { break }
            if reset.isUnprocessed, !transfer.reader.hasBegun {
                // Nothing was done with the request: it can be made again, whatever it is.
                end(transfer, .failed(.unprocessed(.refused(id))))
            } else if transfer.reader.isDone, reset.code == .noError {
                transfer.isBodyUnwanted = true
                end(transfer, .complete)
            } else {
                end(transfer, .failed(.transfer(reset.transferError(id))))
            }
        default: break
        }
        return (consumed, false)
    }

    /// Whose stream it is, unless that's over; it's to be flushed.
    private func touch(_ stream: HTTP2StreamID, _ connection: ParallelConnection) -> ParallelTransfer? {
        guard let transfer = connection.transfer(on: stream), transfer.outcome == nil else { return nil }
        if !transfer.isTouched {
            transfer.isTouched = true
            touched.append(transfer)
        }
        return transfer
    }
}
