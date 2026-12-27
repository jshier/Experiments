public import Bytes
internal import BytesCompression
public import WebSocket

/// One connection's compression, once it's agreed (``PerMessageDeflate``): beside its `WebSocketConnection`, it sends messages compressed, and opens those that come.
///
/// Memory is allocated when a message first needs it: at most some 92 KB for what's sent and 41 KB for what comes. ``releaseMemory()`` gives most of it back, for a connection
/// that has gone quiet.
public struct WebSocketDeflate: ~Copyable {
    private var encoder: DeflateMessageEncoder
    private var decoder: DeflateMessageDecoder
    private let minimumByteCount: Int
    /// Whether a message has come in part.
    private var isOpening = false

    /// - Parameters:
    ///   - agreed: What both ends agreed to.
    ///   - role: Which of them this is.
    ///   - maximumMessageByteCount: The most that a message may have once it's open. (The connection's own limit is about what's sent.)
    public init(_ agreed: PerMessageDeflate, role: WebSocketRole, maximumMessageByteCount: Int) {
        let isClient = role == .client
        // (Room beyond it is asked for.)
        let maximumMessageByteCount = min(maximumMessageByteCount, .max / 4)
        encoder = DeflateMessageEncoder(level: agreed.level, windowBits: isClient ? agreed.clientWindowBits : agreed.serverWindowBits,
                                        keepsHistory: isClient ? agreed.clientKeepsHistory : agreed.serverKeepsHistory)
        decoder = DeflateMessageDecoder(windowBits: isClient ? agreed.serverWindowBits : agreed.clientWindowBits,
                                        keepsHistory: isClient ? agreed.serverKeepsHistory : agreed.clientKeepsHistory,
                                        maximumMessageByteCount: maximumMessageByteCount)
        minimumByteCount = agreed.minimumByteCount
    }

    /// Whether a message of this size is worth it.
    @inline(__always)
    public func compresses(byteCount: Int) -> Bool { byteCount >= minimumByteCount }

    /// Queues a message on its connection, compressed if that's worth it.
    ///
    /// Compressing and queueing are one, because the next message may refer to this one: the other end has to get what the encoder has seen.
    ///
    /// - Parameters:
    ///   - payload: The message: text must be UTF-8.
    ///   - socket: The connection it's the compression of.
    ///   - scratch: Room for the compressed message, replaced. One may serve many connections.
    /// - Throws: ``WebSocketSendError``; then nothing was queued, and nothing remembered.
    public mutating func send(
        _ payload: RawSpan, as kind: WebSocketMessageKind, on socket: inout WebSocketConnection, scratch: inout ByteBuffer
    ) throws(WebSocketSendError) {
        // (If it can't be sent, `send` says why, and the encoder hasn't seen it.)
        guard compresses(byteCount: payload.byteCount), socket.canSendMessage, compress(payload, into: &scratch) else { return try socket.send(payload, as: kind) }
        try socket.send(scratch.unread, as: kind, isCompressed: true)
    }

    /// Compresses a whole message, which then has to be sent.
    ///
    /// - Parameter output: What it replaces with the message as it's to be sent, compressed.
    /// - Returns: `false` if the message is better sent as it is.
    private mutating func compress(_ payload: RawSpan, into output: inout ByteBuffer) -> Bool {
        output.removeAll()
        let bound = DeflateMessageEncoder.maximumCompressedByteCount(forByteCount: payload.byteCount)
        if bound > output.capacity { output.reserveCapacity(bound) }
        // (There's room for the most it can be, so nothing is thrown.)
        do throws(BytesError) {
            try output.fill { room throws(BytesError) in try encoder.compress(payload, into: &room) }
        } catch { preconditionFailure("the bound holds") }
        // Once the encoder may refer to a message, the other end has to have seen it.
        return encoder.keepsHistory || output.unreadByteCount < payload.byteCount
    }

    /// Opens what came of a message that's compressed.
    ///
    /// - Parameters:
    ///   - part: What the connection gave: of a compressed message.
    ///   - message: Where it goes: emptied for a message's first part.
    ///   - socket: The connection, which is over if this throws.
    /// - Returns: Whether the message is whole.
    /// - Throws: `WebSocketError`: ``WebSocketError/invalidCompression``, ``WebSocketError/messageTooBig``, or ``WebSocketError/invalidText``.
    public mutating func open(_ part: WebSocketMessagePart, into message: inout ByteBuffer, _ socket: inout WebSocketConnection) throws(WebSocketError) -> Bool {
        do throws(WebSocketError) { try open(part, into: &message) } catch { throw socket.fail(error) }
        return part.isLast
    }

    private mutating func open(_ part: WebSocketMessagePart, into message: inout ByteBuffer) throws(WebSocketError) {
        precondition(part.isCompressed, "opening a message that isn't compressed")
        if part.isFirst { message.removeAll() }
        isOpening = !part.isLast
        var offset = 0, isOpen = true
        // Text comes to about a third or a fourth, and the decoder likes room.
        var room = Swift.min(part.bytes.byteCount &* 4, decoder.maximumMessageByteCount) + 512
        while isOpen {
            if message.freeCapacity < room { message.reserveCapacity(Swift.max(message.unreadByteCount + room, Swift.min(message.capacity * 2, decoder.maximumMessageByteCount + 512))) }
            do throws(BytesError) {
                let progress = try message.fill { output throws(BytesError) in
                    try decoder.decompress(part.bytes.extracting(droppingFirst: offset), into: &output, flush: part.isLast ? .finish : .none)
                }
                offset += progress.consumed
                isOpen = progress.status == .needsOutput
            } catch { throw error == .limitExceeded ? .messageTooBig : .invalidCompression }
            room = 512
        }
        if part.isLast, part.kind == .text, UTF8Span(validating: message.unread) == nil { throw .invalidText }
    }

    /// Gives back what a quiet connection doesn't need. Between messages: a message that's half here keeps it all.
    public mutating func releaseMemory() {
        encoder.releaseMemory()
        if !isOpening { decoder.releaseMemory() }
    }
}
