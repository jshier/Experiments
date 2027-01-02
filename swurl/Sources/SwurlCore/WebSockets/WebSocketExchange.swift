internal import Bytes
internal import BytesBase64
internal import BytesCrypto
internal import BytesSockets
internal import HTTPBytes
internal import WebSocket

/// A request for a WebSocket as a transfer (``TransferOptions/isWebSocket``): the messages that come are its response's body, each part as it comes, and a file or a stream that's its own body
/// goes out as messages, one for each read.
///
/// As curl has it, with three differences, which are what RFC 6455 wants of a client: what a Close says is no part of any message, a Close is answered, and the server's answer to the key
/// is looked at.
///
/// A class: the request's writer makes its key, whoever reads the response opens it, and whoever sends takes from it.
final class WebSocketExchange {
    /// What's sent once it's open.
    let messages: RequestBody
    /// `Sec-WebSocket-Key`'s value: the user's own, if they gave one.
    private(set) var key: [UInt8] = []
    /// The server has agreed: what comes from now on are frames.
    private(set) var isOpen = false
    /// The answer is one like any other: who's asking is to be said first.
    private var isOrdinary = false
    private var socket: WebSocketConnection
    /// `Sec-WebSocket-Accept`'s value, as far as the head has come.
    private var accept: [UInt8] = []
    /// The size of this end's messages so far, with their frames' headers: what curl counts as sent.
    private(set) var framedByteCount = 0
    /// Some of a frame has come, and not all.
    private var isWithinFrame = false
    /// Nothing can be sent any more, for this reason. What the server has said is still read.
    private var sendingFailure: SocketFailure?

    private static let options = {
        var options = WebSocketOptions()
        // (Nothing is gathered: a message may be of any size.)
        options.maximumMessageByteCount = .max
        return options
    }()

    /// - Parameter messages: Nothing, bytes, a file, or a stream.
    init(sending messages: RequestBody) {
        self.messages = messages
        socket = WebSocketConnection(role: .client, options: Self.options)
    }

    /// Before the request's head is written, once more too.
    ///
    /// - Parameter key: The user's own.
    func begin(key: [UInt8]?) {
        (isOpen, isOrdinary, accept, isWithinFrame, sendingFailure) = (false, false, [], false, nil)
        socket = WebSocketConnection(role: .client, options: Self.options)
        framedByteCount = 0
        if let key { return self.key = key }
        self.key = [UInt8](copying: WebSocketClientHandshake().key.span.bytes)
    }

    // MARK: Receiving

    /// Uses `buffer`'s unread bytes, as ``ResponseReader/process(_:handler:info:)`` does, which still has the response's head.
    func receive(_ reader: inout ResponseReader, _ buffer: inout ByteBuffer, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo) throws(TransferError) {
        if !isOpen {
            if !isOrdinary { try receiveHead(&reader, &buffer, handler: &handler, info: &info) }
            if isOrdinary { return try reader.process(&buffer, handler: &handler, info: &info) }
            guard isOpen else { return }
        }
        do { try receiveMessages(&reader, &buffer, handler: &handler, info: &info) } catch {
            try? handler.flush()
            throw error
        }
        try handler.flush()
    }

    private func receiveHead(_ reader: inout ResponseReader, _ buffer: inout ByteBuffer, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo) throws(TransferError) {
        var head = HandshakeHead(handler: handler, accept: accept), failure: TransferError?
        do { try reader.process(&buffer, handler: &head, info: &info) } catch { failure = error }
        let status = head.status, asksAgain = head.asksAgain
        accept = head.accept
        handler = head.takeHandler()
        if let failure { throw failure }
        guard status > 0 else { return }
        guard !asksAgain else { return isOrdinary = true }
        guard status == HTTPStatus.switchingProtocols.code else { throw TransferError(.httpError, "Refused WebSocket upgrade: \(status)") }
        guard accept == Self.answer(to: key) else { throw TransferError(.weirdServerReply, "[WS] the server's Sec-WebSocket-Accept doesn't answer the request's key") }
        // (To a request that isn't a GET, which can't be for a WebSocket.)
        guard !reader.expectations.isHead else { throw .emptyReply }
        isOpen = true
        // The reader stopped after the head. What's here is the rest of its response, which ends with the connection.
        reader.phase = .untilClose
        info.expectedDownload = -1
    }

    /// What a server answers a key with (RFC 6455 §4.2.2).
    private static func answer(to key: [UInt8]) -> [UInt8] {
        let text = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11".utf8
        return Array(Base64.encodedString(HashAlgorithm.sha1.hash(text.span.bytes).bytes).utf8)
    }

    private func receiveMessages(_ reader: inout ResponseReader, _ buffer: inout ByteBuffer, handler: inout some ResponseHandler & ~Copyable, info: inout TransferInfo) throws(TransferError) {
        // (As curl counts, for the limit too: what comes, frames' headers and all.)
        let limit = reader.expectations.maximumBodyByteCount, room = limit &- info.downloaded, isTooMuch = buffer.unreadByteCount > room
        var rest = buffer.unread.extracting(first: Swift.min(buffer.unreadByteCount, room))
        info.downloaded &+= rest.byteCount
        loop: while true {
            let hasSome = rest.byteCount > 0, event: WebSocketEvent
            do throws(WebSocketError) { event = try socket.next(in: &rest) } catch {
                // (Whatever its code: the server closes.)
                if error == .invalidClose { break loop }
                throw Self.failure(error)
            }
            switch event {
            case let .message(part): if part.bytes.byteCount > 0 { try handler.receiveBody(part.bytes) }
            // (A server that sends a ping every minute does nothing wrong, however long it does.)
            case .ping, .pong: socket.passTime(to: .now)
            case .close: break loop
            case .needsMore:
                isWithinFrame = hasSome || socket.remainingFrameByteCount > 0
                break loop
            }
        }
        buffer.removeAll()
        if isTooMuch, !isClosed { throw .tooLarge(limit, after: info.downloaded) }
    }

    /// What's wrong with what the server sends, in curl's words where it has some.
    private static func failure(_ error: WebSocketError) -> TransferError {
        let words = switch error {
        case .reservedBits: "invalid reserved bits"
        case .unknownOpcode: "invalid opcode"
        case .maskedFrame: "masked input frame"
        case .unexpectedContinuation: "no ongoing fragmented message to resume"
        case .unfinishedMessage: "fragmented message interrupted by new msg"
        case .invalidLength: "invalid frame length"
        case .invalidControlFrame: "invalid control frame"
        case .invalidText: "text that isn't UTF-8"
        case .tooManyIdleFrames: "too many frames that carry nothing"
        case .unmaskedFrame, .invalidClose, .messageTooBig, .invalidCompression: "invalid frame"
        }
        return TransferError(.receiveError, "[WS] \(words)")
    }

    // MARK: The end

    /// The server has closed, or done something wrong: once ``hasOutput`` is false there's nothing left to do.
    var isClosed: Bool { socket.isClosed }

    /// The connection has ended.
    func finish(_ reader: inout ResponseReader, handler: inout some ResponseHandler & ~Copyable, info: TransferInfo) throws(TransferError) {
        if isOpen, !isClosed {
            guard info.downloaded > 0 else { throw .emptyReply }
            guard !isWithinFrame else { throw TransferError(.receiveError, "[WS] decode ended with incomplete frame") }
            // (Messages without a Close after them: as curl, fine. But not if some of this end's didn't get there.)
            if let sendingFailure { throw Client.ExchangeFailure.socket(sendingFailure).transferError(info, reader) }
        }
        try reader.finish(handler: &handler, info: info)
    }

    // MARK: Sending

    var hasOutput: Bool { socket.hasOutput }

    /// Whether messages can still be sent.
    var takesMessages: Bool { isOpen && !isClosed && sendingFailure == nil }

    /// Has bytes sent as a message. (Binary, as curl's: nobody has looked whether they're text.)
    func send(_ message: RawSpan) {
        let count = socket.outputByteCount
        try? socket.send(message, as: .binary)
        framedByteCount &+= socket.outputByteCount &- count
    }

    /// Sends some of what waits.
    ///
    /// - Returns: As `Connection/sendAvailable(_:_:)`.
    func push(on connection: Connection) throws(SocketFailure) -> Int {
        let count = try connection.send(from: socket)
        if count > 0 { socket.didSend(count) }
        return count
    }

    /// Nothing goes out any more.
    func giveUpSending(_ failure: SocketFailure) {
        sendingFailure = sendingFailure ?? failure
        while socket.hasOutput { socket.didSend(socket.outputByteCount) }
    }
}

/// Has the reader stop at the end of the response's head, which the transfer's handler is given, and keeps what the handshake is judged by.
private struct HandshakeHead<Handler: ResponseHandler & ~Copyable>: ~Copyable, ResponseHandler {
    private var handler: Handler
    /// 0 until the head's all there.
    private(set) var status = 0
    /// The request is made again, with what the server wants to know.
    private(set) var asksAgain = false
    private(set) var accept: [UInt8]

    /// - Parameter accept: What an earlier part of the head said.
    init(handler: consuming Handler, accept: [UInt8]) {
        self.handler = handler
        self.accept = accept
    }

    consuming func takeHandler() -> Handler { handler }

    mutating func receiveField(_ field: HTTPFieldView) {
        if field.knownName == .secWebsocketAccept { accept = [UInt8](copying: field.value) }
        handler.receiveField(field)
    }

    mutating func receiveHead(_ head: ResponseHead, bytes: RawSpan) throws(TransferError) -> BodyDisposition {
        let disposition = try handler.receiveHead(head, bytes: bytes)
        guard head.status.kind != .informational || head.status == .switchingProtocols else { return disposition }
        (status, asksAgain) = (head.status.code, head.isFollowed)
        return asksAgain ? disposition : .stop
    }

    mutating func receiveBody(_ bytes: RawSpan) throws(TransferError) { try handler.receiveBody(bytes) }
    mutating func receiveTrailer(_ field: HTTPFieldView) throws(TransferError) { try handler.receiveTrailer(field) }
    mutating func flush() throws(TransferError) { try handler.flush() }
}
