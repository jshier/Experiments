internal import Bytes
internal import BytesSockets
internal import Darwin
internal import HTTPBytes

// WebSockets as transfers, one at a time and with `-Z`: who waits for what. What comes and goes is ``WebSocketExchange``'s.

extension WebSocketExchange {
    /// Sends what waits, in between messages: a Close, or the answer to one. If the socket doesn't take it in time, it isn't worth waiting for.
    func sayGoodbye(on connection: Connection, until deadline: Deadline) {
        while hasOutput || connection.hasUnsent {
            guard let count = try? push(on: connection) else { return }
            if count >= 0 { continue }
            guard errno == EAGAIN || errno == EINTR || errno == ENOBUFS, connection.waitForEvents(Int16(POLLOUT), until: deadline) != 0 else { return }
        }
    }
}

extension Upload {
    /// Sends messages, and the answers between them, for as long as the socket takes them and there are some at hand.
    ///
    /// - Throws: Only what has to do with the source: a server that takes no more may still have said why.
    mutating func sendMessages(_ webSocket: WebSocketExchange, on connection: Connection) throws(SocketFailure) -> Step {
        while true {
            do throws(SocketFailure) {
                let step = try send(on: connection)
                if step != .progress { return step }
            } catch {
                if case .source = error { throw error }
                webSocket.giveUpSending(error)
                return .done
            }
        }
    }
}

extension Client {
    /// Sends the request whose head is written; then receives messages, and sends some, until the server closes.
    func runWebSocket(
        _ webSocket: WebSocketExchange, _ connection: Connection, _ options: TransferOptions, deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) {
        connection.makeNonblocking()
        connection.sendMessagesAtOnce()
        try send(connection, RawSpan(), deadline)
        info.sent = now()
        handler.didSend(info)
        if case .none = webSocket.messages { info.expectedUpload = 0 }
        var upload = Upload(head: RawSpan(), body: webSocket.messages, isChunked: false, webSocket: webSocket, observer: options.sentBody)
        defer {
            consumedStream = upload.consumedStream
            // (What's wrong with the server's frames is told, too.)
            webSocket.sayGoodbye(on: connection, until: deadline.earlier(Deadline(after: 1_000_000_000, from: now())))
        }
        while !reader.isDone {
            var step = Upload.Step.done
            if webSocket.isOpen {
                let count = webSocket.framedByteCount
                do { step = try upload.sendMessages(webSocket, on: connection) } catch { throw .socket(error) }
                info.uploaded = webSocket.framedByteCount
                if options.reportsProgress, info.uploaded > count { try watch(info, deadline, handler: &handler) }
            }
            let events = waitForUpload(connection, source: step == .needsSource ? upload.descriptorToWaitFor() : -1, Int16(POLLIN), isBlocked: step == .blocked, options, deadline)
            guard events.any else {
                if !deadline.isNone, now() >= deadline.time { throw .socket(.timedOut) }
                try watch(info, deadline, handler: &handler)
                continue
            }
            if events.source { do { try upload.readSource() } catch { throw .socket(error) } }
            if events.readable, connection.hasArrived() { try receiveMessages(webSocket, connection, options, deadline, handler: &handler, info: &info) }
        }
    }

    private func receiveMessages(
        _ webSocket: WebSocketExchange, _ connection: Connection, _ options: TransferOptions, _ deadline: Deadline,
        handler: inout some ResponseHandler & TransferObserver & ~Copyable, info: inout TransferInfo
    ) throws(ExchangeFailure) {
        let room = connection.received.availableCapacity, count = try receiveBytes(connection, options, deadline, handler: &handler, info: info)
        // An end before any answer is what a dead connection looks like.
        guard count > 0 || reader.hasBegun else { throw .socket(.system(0)) }
        do throws(TransferError) {
            if count > 0 { try webSocket.receive(&reader, &connection.received, handler: &handler, info: &info) }
            if count == 0 || webSocket.isClosed { try webSocket.finish(&reader, handler: &handler, info: info) }
        } catch { throw .transfer(error) }
        if options.reportsProgress { try watch(info, deadline, handler: &handler) }
        try prepareToReceiveMore(connection, count, of: room, deadline)
    }
}

extension ParallelClient {
    /// Sends what a WebSocket has to send, as far as its source and the socket allow.
    func sendMessages(of transfer: ParallelTransfer, _ webSocket: WebSocketExchange, on connection: ParallelConnection) {
        guard transfer.outcome == nil, !connection.isPaused, let body = transfer.body else { return }
        do throws(SocketFailure) {
            var step = try body.upload.sendMessages(webSocket, on: connection.connection)
            while step == .needsSource, isSourceReady(body) {
                try body.upload.readSource()
                step = try body.upload.sendMessages(webSocket, on: connection.connection)
            }
            transfer.info.uploaded = webSocket.framedByteCount
            watchWriting(connection, step == .blocked)
            pace(transfer, on: connection)
        } catch { end(transfer, .failed(.socket(error))) }
    }

    /// Gives a WebSocket's transfer what came: so many bytes, or 0 for the end.
    ///
    /// - Returns: Whether more may be wanted.
    func receiveMessages(_ count: Int, of transfer: ParallelTransfer, _ webSocket: WebSocketExchange, on connection: ParallelConnection) -> Bool {
        let socket = connection.connection
        guard count > 0 || transfer.reader.hasBegun else {
            end(transfer, .failed(.socket(.system(0))))
            return false
        }
        do throws(TransferError) {
            if count > 0 { try webSocket.receive(&transfer.reader, &socket.received, handler: &transfer.target, info: &transfer.info) }
            if count == 0 || webSocket.isClosed { try webSocket.finish(&transfer.reader, handler: &transfer.target, info: transfer.info) }
        } catch {
            webSocket.sayGoodbye(on: socket, until: Deadline(time: 0))
            end(transfer, .failed(.transfer(error)))
            return false
        }
        if transfer.reader.isDone {
            // (The others don't wait for this one's socket.)
            webSocket.sayGoodbye(on: socket, until: Deadline(time: 0))
            end(transfer, .complete)
            return false
        }
        if webSocket.isOpen {
            if transfer.body == nil {
                socket.sendMessagesAtOnce()
                transfer.body = OutgoingBody(head: RawSpan(), webSocket.messages, isChunked: false, transfer, observer: transfer.course.options.sentBody)
            }
            sendMessages(of: transfer, webSocket, on: connection)
            guard transfer.outcome == nil else { return false }
        }
        if isHeldBack(transfer) {
            watchReading(connection, connection.awaitsWindow)
            didHoldBack(on: connection)
            return false
        }
        pace(transfer, on: connection)
        return true
    }
}

private extension Connection {
    /// Messages leave when they're sent, not when the last is acknowledged.
    func sendMessagesAtOnce() { SocketOptions.set(descriptor, IPPROTO_TCP, TCP_NODELAY, true) }
}
