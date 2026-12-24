internal import Bytes
internal import BytesQUIC
internal import Darwin
internal import HTTP3
internal import HTTPBytes

/// Requests over HTTP/3 on a ``ParallelClient``'s connections: a stream for each. As with HTTP/2, a turn takes the datagrams there are and gives each stream's
/// transfer its part; what's to be said (requests, bodies, acknowledgements) leaves together at the turn's end. QUIC has timers besides, which the loop's wait ends for.
extension ParallelClient {
    // MARK: Requests

    /// Opens a stream for the request whose head is written.
    func openHTTP3Stream(for transfer: ParallelTransfer, _ framing: RequestFraming, on connection: ParallelConnection) {
        let state = connection.connection.http3!, body = transfer.course.writer.sentBody(framing)
        var hasBody = true
        if case .none = body { hasBody = false }
        transfer.info.expectedUpload = body.byteCount ?? -1
        transfer.beginStream(sendsBody: hasBody)
        do throws(Client.ExchangeFailure) {
            try client.checkMethod(transfer.course.options)
            guard let stream = state.session.quic.openStream() else { throw .unprocessed(TransferError(.http3, "The HTTP/3 connection is closing")) }
            do throws(Client.ExchangeFailure) { try client.openStream(state, stream, transfer.course.current, endStream: !hasBody) } catch {
                state.session.quic.cancel(stream, code: HTTP3ErrorCode.requestCancelled.rawValue)
                throw error
            }
            transfer.quicStream = stream
        } catch {
            transfer.connection = nil
            connection.servedCount &-= 1
            return end(transfer, .failed(error))
        }
        transfer.isIdempotent = Client.isIdempotent(transfer.course.options.request.customMethod, transfer.course.writer.kind)
        connection.add(transfer)
        if hasBody {
            transfer.body = OutgoingBody(head: RawSpan(), body, isChunked: false, transfer, observer: transfer.course.options.sentBody)
            connection.bodies.append(transfer.body!)
        } else {
            connection.unsaid.append(transfer)
        }
        sendSoon(connection)
    }

    /// Takes a transfer's stream from the connection: one that isn't over both ways is given up.
    ///
    /// - Parameter isWhole: Whether the request is all out.
    func leaveHTTP3Stream(of transfer: ParallelTransfer, on connection: ParallelConnection, isWhole: Bool) {
        guard let stream = transfer.quicStream else { return }
        if !connection.isLost, !isWhole || !transfer.reader.isDone {
            // (A request that isn't all out is of no use once the response is there: RFC 9114 §4.1.)
            let state = connection.connection.http3!, code = transfer.reader.isDone ? HTTP3ErrorCode.noError : .requestCancelled
            state.connection.cancel(HTTP3StreamID(stream.rawValue))
            state.session.quic.cancel(stream, code: code.rawValue)
            sendSoon(connection)
        }
        connection.undelivered.removeAll { $0 === transfer }
        connection.remove(transfer)
        transfer.quicStream = nil
    }

    // MARK: Sending

    /// Sends what there is to send: requests, bodies in turns, and QUIC's own.
    func sendHTTP3(on connection: ParallelConnection) {
        let state = connection.connection.http3!
        var rounds = Self.sendsPerTurn, hasMore = true
        while hasMore, rounds > 0 {
            if !connection.bodies.isEmpty { frameBodies(on: connection) }
            writeSegments(state, connection)
            state.session.sendReady()
            hasMore = connection.bodies.contains { $0.mayGoOn }
            rounds &-= 1
        }
        watchWriting(connection, state.session.isBlocked)
        for transfer in connection.unsaid where transfer.connection === connection && transfer.outcome == nil {
            transfer.info.sent = now()
            transfer.target.didSend(transfer.info)
        }
        connection.unsaid.removeAll(keepingCapacity: true)
        connection.wakeTime = hasMore ? 0 : state.session.nextTime(keepsAlive: connection.isAwaited)
        if !hasMore { awaitBurst(state, connection) }
        // (A server needn't ever allow another stream. One that does says so about when it ends the last.)
        if !connection.waiting.isEmpty, connection.isIdle {
            if connection.allowanceTime == .max { connection.allowanceTime = now() &+ 2 &* state.session.quic.roundTrip &+ Self.allowanceDelay }
            connection.wakeTime = Swift.min(connection.wakeTime, connection.allowanceTime)
        } else {
            connection.allowanceTime = .max
        }
    }

    /// How long, besides two round trips, a server without a request left to answer may take to allow the next.
    private static let allowanceDelay: UInt64 = 50_000_000

    /// While the server sends much, a few datagrams that aren't all aren't worth waking for: waits for as many as one acknowledgement is for, or as long
    /// as QUIC may wait with it.
    private func awaitBurst(_ state: HTTP3State, _ connection: ParallelConnection) {
        var mark = 1
        // (After a wait that nothing came in, whatever comes next.)
        if state.session.isBurst, connection.burstTime == .max || state.session.takenCount > 0 {
            var expected = 0
            for transfer in running where transfer.connection === connection && transfer.outcome == nil && transfer.resumeTime == nil {
                let info = transfer.info
                if info.expectedDownload >= 0 {
                    expected &+= Swift.max(info.expectedDownload &- info.downloaded, 0)
                } else if info.downloaded > 0 {
                    // (A body that doesn't say how long it is may be any.)
                    expected = 1 << 30
                }
            }
            mark = Swift.max(state.session.burst(expecting: expected), 1)
        }
        if mark != connection.lowWaterMark {
            connection.lowWaterMark = mark
            if connection.isReadingWatched { queue.watchReading(connection.connection.descriptor, atLeast: mark) }
        }
        connection.burstTime = mark > 1 ? now() &+ state.session.burstDelay : .max
        connection.wakeTime = Swift.min(connection.wakeTime, connection.burstTime)
    }

    /// Has the next bytes of each body framed, one source's read at most: a stream takes them as its buffer has room.
    private func frameBodies(on connection: ParallelConnection) {
        let state = connection.connection.http3!
        connection.bodies.removeAll { body in
            guard let transfer = body.transfer, transfer.outcome == nil, let stream = transfer.quicStream else { return true }
            guard transfer.resumeTime == nil else { return false }
            if body.window.isEmpty, !body.isRead {
                do throws(SocketFailure) { guard try readWindow(of: body) else { return false } } catch {
                    end(transfer, .failed(.socket(error, canResend: false)))
                    return true
                }
            }
            let count = body.window.unreadByteCount &- body.framedByteCount
            guard count > 0 || body.isRead else { return false }
            guard let taken = state.connection.sendData(byteCount: count, endStream: body.isRead, on: HTTP3StreamID(stream.rawValue)) else {
                // The stream takes no more: its response says the rest.
                transfer.dropBody()
                finishIfComplete(transfer, on: connection)
                return true
            }
            body.framedByteCount &+= taken
            body.isFramed = taken == count && body.isRead
            return body.isFramed
        }
    }

    /// Gives QUIC what HTTP/3 has to say, as far as the streams' buffers take it.
    private func writeSegments(_ state: HTTP3State, _ connection: ParallelConnection) {
        while let (stream, written, isEnd) = Self.writeSegment(state.connection, connection, to: &state.session.quic) {
            let ours = state.connection.didSend(written, on: stream), id = QUICStreamID(rawValue: stream.rawValue)
            if isEnd { state.session.quic.finish(id) }
            guard ours > 0 || isEnd, let transfer = connection.transfer(on: id), let body = transfer.body else { continue }
            body.window.consume(ours)
            body.framedByteCount &-= ours
            transfer.info.uploaded &+= ours
            if isEnd, transfer.outcome == nil {
                // (QUIC's now, which sends it as the network allows.)
                transfer.dropBody()
                connection.unsaid.append(transfer)
                finishIfComplete(transfer, on: connection)
            }
            pace(transfer, on: connection)
        }
    }

    private static func writeSegment(
        _ http3: borrowing HTTP3ClientConnection, _ connection: ParallelConnection, to quic: inout QUICClientConnection
    ) -> (stream: HTTP3StreamID, written: Int, isEnd: Bool)? {
        guard let segment = http3.nextSegment else { return nil }
        let id = QUICStreamID(rawValue: segment.stream.rawValue)
        var written = segment.bytes.byteCount > 0 ? quic.write(segment.bytes, to: id) : 0
        if written == segment.bytes.byteCount, segment.bodyByteCount > 0 {
            guard let body = connection.transfer(on: id)?.body else { preconditionFailure("A body's bytes framed, and nobody's") }
            written &+= write(body.window, segment.bodyByteCount, to: id, of: &quic)
        }
        return (segment.stream, written, segment.endsStream && written == segment.byteCount)
    }

    private static func write(_ window: borrowing UploadWindow, _ byteCount: Int, to id: QUICStreamID, of quic: inout QUICClientConnection) -> Int {
        quic.write(window.unread.extracting(first: byteCount), to: id)
    }

    // MARK: Receiving

    /// Takes the datagrams there are, or sees to the timers, and gives each stream's transfer its part.
    ///
    /// - Parameter isReadable: Whether the socket has something, or may have.
    func receiveHTTP3(on connection: ParallelConnection, isReadable: Bool = true) {
        let state = connection.connection.http3!
        // (What's under the mark is there without anybody being told.)
        do { try state.session.receiveReady(isReadable: isReadable || connection.lowWaterMark > 1, keepsAlive: connection.isAwaited) } catch {
            // (What came before it has been used, but for what's held back, and what came with a handshake's end.)
            readEvents(state, connection)
            guard !connection.isLost else { return }
            settleBeforeLoss(state, connection)
            return lose(connection) { .socket(error, canResend: $0.isIdempotent) }
        }
        readEvents(state, connection)
        guard !connection.isLost else { return }
        for transfer in connection.undelivered {
            finishIfComplete(transfer, on: connection)
        }
        if connection.isIdle, state.connection.isClosingOrFailed { return close(connection) }
        // Those that wait go to a connection of their own.
        if connection.isIdle, connection.allowanceTime <= now() { return close(connection) }
        sendSoon(connection)
    }

    /// Before the connection goes: ends the transfers that need nothing more of it. The server may close it as soon as it has all of an upload, or we
    /// have all of a response; one that's held to a speed gets the rest of it at once.
    private func settleBeforeLoss(_ state: HTTP3State, _ connection: ParallelConnection) {
        for transfer in connection.undelivered { finishIfComplete(transfer, on: connection) }
        for transfer in connection.transfers where transfer.isStreamFinished && transfer.resumeTime != nil && transfer.outcome == nil {
            (transfer.resumeTime, transfer.pacing) = (nil, nil)
            // (An error of the connection's ends it in any case.)
            if let stream = transfer.quicStream { try? read(stream, isFinished: true, state, connection) }
        }
    }

    private func readEvents(_ state: HTTP3State, _ connection: ParallelConnection) {
        defer { state.noteSettings() }
        do throws(HTTP3Error) {
            while let event = state.session.quic.nextEvent() {
                switch event {
                case let .streamReadable(id): try read(id, state, connection)
                case let .streamFinished(id):
                    connection.transfer(on: id)?.isStreamFinished = true
                    try read(id, isFinished: true, state, connection)
                case let .streamReset(id, code):
                    if let reset = try state.connection.didReset(HTTP3StreamID(id.rawValue), code: HTTP3ErrorCode(rawValue: code)), let transfer = connection.transfer(on: id) {
                        didReset(transfer, reset, id)
                    }
                case let .streamStopped(id, code):
                    try state.connection.didStopSending(HTTP3StreamID(id.rawValue))
                    guard let transfer = connection.transfer(on: id) else { break }
                    // No more of the body is wanted; a response may still come.
                    transfer.stopCode = HTTP3ErrorCode(rawValue: code)
                    transfer.dropBodyKeepingOrder(on: connection)
                    finishIfComplete(transfer, on: connection)
                case let .streamWritable(id): state.connection.didBecomeWritable(HTTP3StreamID(id.rawValue))
                case .streamsAvailable: releaseWaiting(for: connection)
                case .closed: return didClose(state, connection)
                case .certificateDecision, .established, .confirmed: break
                }
            }
        } catch {
            let code = switch error { case let .connection(code), let .stream(code): code }
            settleBeforeLoss(state, connection)
            state.session.quic.close(code: code.rawValue, now: now())
            lose(connection) { transfer in
                .transfer(transfer.reader.isDone ? Self.interruptedUpload : TransferError(.http3, "HTTP/3 connection error: \(code)"))
            }
        }
    }

    private func didClose(_ state: HTTP3State, _ connection: ParallelConnection) {
        let reason = state.session.quic.error, error = reason?.transferError() ?? TransferError(.http3, "HTTP/3 connection closed")
        settleBeforeLoss(state, connection)
        lose(connection) { transfer in
            if transfer.reader.isDone { return .transfer(Self.interruptedUpload) }
            // As a kept TCP connection that turns out to be gone; but one that was asked, pinged, and stayed silent isn't that. The server may have
            // acted on the request, so only what can be done twice is asked again.
            return transfer.reader.hasBegun || reason == .idleTimeout || !transfer.isIdempotent ? .transfer(error) : .lost(error)
        }
    }

    /// The answer is there, and the server hasn't all of the request's body.
    private static let interruptedUpload = TransferError(.partialFile, "transfer closed with outstanding read data remaining")

    private func didReset(_ transfer: ParallelTransfer, _ reset: HTTP3StreamReset, _ id: QUICStreamID) {
        guard transfer.outcome == nil, !transfer.reader.isDone else { return }
        let error = reset.transferError(id)
        // Nothing was done with the request: it can be made again, whatever it is.
        end(transfer, .failed(reset.isUnprocessed && !transfer.reader.hasBegun ? .unprocessed(error) : .transfer(error)))
    }

    /// Ends a transfer whose response is there, once its body is too: one that's written is only in QUIC's hands, which this process moves, so it's done when
    /// the server has it. A success that comes before that doesn't mean that the rest isn't wanted, unless the server says so (RFC 9114 §4.1).
    private func finishIfComplete(_ transfer: ParallelTransfer, on connection: ParallelConnection) {
        guard transfer.outcome == nil, transfer.reader.isDone, let stream = transfer.quicStream else { return }
        if !transfer.sendsBody || transfer.reader.finalStatus >= 300 || transfer.stopCode == .noError { return end(transfer, .complete) }
        if let code = transfer.stopCode {
            return end(transfer, .failed(.transfer(TransferError(.http3, "HTTP/3 stream \(stream.rawValue) stopped by server (\(code))"))))
        }
        if transfer.body == nil, connection.connection.http3!.session.quic.isDelivered(stream) { return end(transfer, .complete) }
        if !connection.undelivered.contains(where: { $0 === transfer }) { connection.undelivered.append(transfer) }
    }

    /// Goes on with a stream that was held back.
    func resumeHTTP3(_ transfer: ParallelTransfer, on connection: ParallelConnection) {
        let state = connection.connection.http3!
        guard let stream = transfer.quicStream else { return }
        do { try read(stream, isFinished: transfer.isStreamFinished, state, connection) } catch {
            // (It's told again to whoever reads next.)
            return receiveHTTP3(on: connection)
        }
        sendSoon(connection)
    }

    /// What a transfer that's held to a speed takes before its speed is looked at.
    private static let pacedByteCount = 16 << 10

    /// Reads all there is on a stream, and on those that waited for it.
    private func read(_ id: QUICStreamID, isFinished: Bool = false, _ state: HTTP3State, _ connection: ParallelConnection) throws(HTTP3Error) {
        let transfer = connection.transfer(on: id), limit = transfer?.pacing == nil ? Int.max : Self.pacedByteCount
        while transfer?.resumeTime == nil {
            // (The bytes are in a ring: the stream ends after the last of its two pieces.)
            var consumed = 0
            let next = try readRegion(&state.connection, state.session.quic, id, isFinished: isFinished, limit: limit, transfer, connection, consumed: &consumed)
            if consumed > 0 {
                // What the handler was given is the stream's own memory, which the server may fill again once it's consumed.
                if let transfer { do { try transfer.target.flush() } catch { fail(transfer, error) } }
                state.session.quic.consume(consumed, from: id)
            }
            if let transfer { pace(transfer, on: connection) }
            switch next {
            case let .stop(code): state.session.quic.stopReceiving(id, code: code.rawValue)
            case let .needsMore(isEnd):
                if isEnd || consumed == 0 || state.session.quic.readableByteCount(of: id) == 0 { return try readUnblocked(state, connection) }
            }
        }
    }

    /// Responses that waited for the fields that just came. (They don't wait twice for the same: this goes one deep.)
    private func readUnblocked(_ state: HTTP3State, _ connection: ParallelConnection) throws(HTTP3Error) {
        while let id = connection.unblocked.popLast() {
            try read(id, isFinished: connection.transfer(on: id)?.isStreamFinished ?? false, state, connection)
        }
        while let (id, code) = connection.refused.popLast() { state.session.quic.cancel(id, code: code.rawValue) }
    }

    /// The transfer fails, though its response may have seemed complete a moment ago. (The first failure is the one to tell.)
    private func fail(_ transfer: ParallelTransfer, _ error: TransferError) {
        switch transfer.outcome {
        case .failed: break
        case nil: end(transfer, .failed(.transfer(error)))
        default: transfer.outcome = .failed(.transfer(error))
        }
    }

    private enum Next {
        case needsMore(isEnd: Bool)
        case stop(HTTP3ErrorCode)
    }

    /// Goes through the events of a stream's next bytes, as far as they're in one piece. What goes wrong with a transfer ends that one only.
    private func readRegion(
        _ http3: inout HTTP3ClientConnection, _ quic: borrowing QUICClientConnection, _ id: QUICStreamID, isFinished: Bool, limit: Int, _ transfer: ParallelTransfer?,
        _ connection: ParallelConnection, consumed: inout Int
    ) throws(HTTP3Error) -> Next {
        let regionEnd = Swift.min(quic.readableBytes(of: id).byteCount, limit), isEnd = isFinished && regionEnd == quic.readableByteCount(of: id), stream = HTTP3StreamID(id.rawValue)
        while true {
            var count = 0
            defer { consumed &+= count }
            let event = try http3.next(in: quic.readableBytes(of: id).extracting(consumed..<regionEnd), isFinished: isEnd, on: stream, consumed: &count)
            // Those about the connection, or other streams.
            switch event {
            case .needsMore: return .needsMore(isEnd: isEnd)
            case let .stopReceiving(_, code): return .stop(code)
            case let .unblocked(id):
                connection.unblocked.append(QUICStreamID(rawValue: id.rawValue))
                continue
            case let .reset(id, reset):
                let id = QUICStreamID(rawValue: id.rawValue)
                if reset.cause != .peer { connection.refused.append((id, reset.code)) }
                if let transfer = connection.transfer(on: id) { didReset(transfer, reset, id) }
                continue
            case .goingAway:
                releaseWaiting(for: connection)
                continue
            default: break
            }
            guard let transfer, transfer.outcome == nil else { continue }
            do throws(TransferError) {
                switch event {
                case let .head(_, status): transfer.reader.beginHead(status, version: .http3, info: &transfer.info)
                case let .field(_, field):
                    if transfer.reader.isReadingTrailers {
                        try transfer.target.receiveTrailer(field)
                    } else {
                        try transfer.reader.addField(field, handler: &transfer.target, info: &transfer.info)
                    }
                case .headEnd: try transfer.reader.endHead(handler: &transfer.target, info: &transfer.info)
                case let .data(_, bytes): try transfer.reader.addBody(bytes, handler: &transfer.target, info: &transfer.info)
                case .trailers: transfer.reader.isReadingTrailers = true
                case .end:
                    try transfer.reader.endBody(handler: &transfer.target)
                    finishIfComplete(transfer, on: connection)
                default: break
                }
            } catch { end(transfer, .failed(.transfer(error))) }
        }
    }
}
