public import Bytes
internal import BytesCompression
public import WebSocket

/// One connection's compression, once it's agreed (``PerMessageDeflate``): beside its `WebSocketConnection`, it sends messages compressed, and opens those that come.
///
/// Memory is allocated when a message first needs it: at most some 92 KB for what's sent and 41 KB for what comes. ``releaseMemory()`` gives most of it back, for a connection
/// that has gone quiet. Many connections that don't keep their history can do with a few coders between them: ``WebSocketDeflateCoders``.
public struct WebSocketDeflate: ~Copyable {
    /// Those it has: its own from the first message on, or those lent while a message needs them.
    private var encoder: UniqueBox<DeflateMessageEncoder>?
    private var decoder: UniqueBox<DeflateMessageDecoder>?
    /// The most that a message may have once it's open.
    private let maximumMessageByteCount: Int
    /// How this end compresses the messages it sends.
    public let sending: Sending
    /// What's agreed for those that come.
    private let receiving: Direction
    /// Whether a message has come in part.
    private var isOpening = false

    private struct Direction {
        let windowBits: Int, keepsHistory: Bool
    }

    /// How messages are compressed: what was agreed on for this end's, and what is only its own business.
    ///
    /// Connections for which this is equal, without history, get the same bytes for the same message. So a message for all of them is compressed once: the first is
    /// given it with ``WebSocketDeflate/send(_:as:on:scratch:)``, and the others what that says.
    public struct Sending: Sendable, Hashable {
        /// 1 (fastest) through 3.
        public let level: Int
        /// Messages smaller than this are sent as they are.
        public let minimumByteCount: Int
        /// How far back a message may refer, as a power of two, 8 through 15.
        public let windowBits: Int
        /// Whether a message may refer to earlier ones: then it's this connection's alone.
        public let keepsHistory: Bool
    }

    /// - Parameters:
    ///   - agreed: What both ends agreed to.
    ///   - role: Which of them this is.
    ///   - maximumMessageByteCount: The most that a message may have once it's open. (The connection's own limit is about what's sent.)
    public init(_ agreed: PerMessageDeflate, role: WebSocketRole, maximumMessageByteCount: Int) {
        agreed.checkWindows()
        precondition(1...3 ~= agreed.level && maximumMessageByteCount >= 0, "A level is 1 to 3, and a size 0 or more")
        // (Room beyond it is asked for.)
        self.maximumMessageByteCount = min(maximumMessageByteCount, .max / 4)
        let client = Direction(windowBits: agreed.clientWindowBits, keepsHistory: agreed.clientKeepsHistory)
        let server = Direction(windowBits: agreed.serverWindowBits, keepsHistory: agreed.serverKeepsHistory)
        let own = role == .client ? client : server
        sending = Sending(level: agreed.level, minimumByteCount: agreed.minimumByteCount, windowBits: own.windowBits, keepsHistory: own.keepsHistory)
        receiving = role == .client ? server : client
    }

    /// Whether a message of this size is worth it.
    @inline(__always)
    public func compresses(byteCount: Int) -> Bool { byteCount >= sending.minimumByteCount }

    // MARK: - Sending

    /// Queues a message on its connection, compressed if that's worth it.
    ///
    /// Compressing and queueing are one, because the next message may refer to this one: the other end has to get what the encoder has seen.
    ///
    /// - Parameters:
    ///   - payload: The message: text must be UTF-8.
    ///   - socket: The connection it's the compression of.
    ///   - scratch: Room for the compressed message, replaced. One may serve many connections.
    /// - Returns: Whether it was sent compressed. Then `scratch` has what was sent, which `WebSocketConnection`'s `send(_:as:isCompressed:)` can queue on any other
    ///   connection whose compression has the same ``sending``, without history. If not, they get `payload` as it is.
    /// - Throws: ``WebSocketSendError``; then nothing was queued, and nothing remembered.
    @discardableResult
    public mutating func send(
        _ payload: RawSpan, as kind: WebSocketMessageKind, on socket: inout WebSocketConnection, scratch: inout ByteBuffer
    ) throws(WebSocketSendError) -> Bool {
        // (If it can't be sent, `send` says why, and the encoder hasn't seen it.)
        guard compresses(byteCount: payload.byteCount), socket.canSendMessage else {
            try socket.send(payload, as: kind)
            return false
        }
        if encoder == nil { encoder = makeEncoder() }
        return try queue(payload, kind, compress(payload, into: &scratch), &socket, scratch)
    }

    /// The same, with an encoder of `coders` for as long as this takes, if this end's messages don't refer to earlier ones.
    @discardableResult
    public mutating func send(
        _ payload: RawSpan, as kind: WebSocketMessageKind, on socket: inout WebSocketConnection, scratch: inout ByteBuffer, lending coders: inout WebSocketDeflateCoders
    ) throws(WebSocketSendError) -> Bool {
        guard compresses(byteCount: payload.byteCount), socket.canSendMessage else {
            try socket.send(payload, as: kind)
            return false
        }
        if encoder == nil { encoder = sending.keepsHistory ? makeEncoder() : coders.takeEncoder(level: sending.level, windowBits: sending.windowBits) }
        let isSmaller = compress(payload, into: &scratch)
        giveEncoder(to: &coders)
        return try queue(payload, kind, isSmaller, &socket, scratch)
    }

    private func makeEncoder() -> UniqueBox<DeflateMessageEncoder> {
        UniqueBox(DeflateMessageEncoder(level: sending.level, windowBits: sending.windowBits, keepsHistory: sending.keepsHistory))
    }

    private func queue(
        _ payload: RawSpan, _ kind: WebSocketMessageKind, _ isSmaller: Bool, _ socket: inout WebSocketConnection, _ compressed: borrowing ByteBuffer
    ) throws(WebSocketSendError) -> Bool {
        if isSmaller { try socket.send(compressed.unread, as: kind, isCompressed: true) } else { try socket.send(payload, as: kind) }
        return isSmaller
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
            try output.fill { room throws(BytesError) in try encoder!.value.compress(payload, into: &room) }
        } catch { preconditionFailure("the bound holds") }
        // Once the encoder may refer to a message, the other end has to have seen it.
        return sending.keepsHistory || output.unreadByteCount < payload.byteCount
    }

    // MARK: - Receiving

    /// Opens what came of a message that's compressed.
    ///
    /// - Parameters:
    ///   - part: What the connection gave: of a compressed message.
    ///   - message: Where it goes: emptied for a message's first part.
    ///   - socket: The connection, which is over if this throws.
    /// - Returns: Whether the message is whole.
    /// - Throws: `WebSocketError`: ``WebSocketError/invalidCompression``, ``WebSocketError/messageTooBig``, or ``WebSocketError/invalidText``.
    public mutating func open(_ part: WebSocketMessagePart, into message: inout ByteBuffer, _ socket: inout WebSocketConnection) throws(WebSocketError) -> Bool {
        if decoder == nil, part.isFirst { decoder = makeDecoder() }
        do throws(WebSocketError) { try open(part, into: &message) } catch { throw socket.fail(error) }
        return part.isLast
    }

    /// The same, with a decoder of `coders` from a message's first part to its last, if the other end's messages don't refer to earlier ones.
    public mutating func open(
        _ part: WebSocketMessagePart, into message: inout ByteBuffer, _ socket: inout WebSocketConnection, lending coders: inout WebSocketDeflateCoders
    ) throws(WebSocketError) -> Bool {
        if decoder == nil, part.isFirst {
            decoder = receiving.keepsHistory ? makeDecoder() : coders.takeDecoder(windowBits: receiving.windowBits, maximumMessageByteCount: maximumMessageByteCount)
        }
        do throws(WebSocketError) { try open(part, into: &message) } catch {
            giveDecoder(to: &coders)
            throw socket.fail(error)
        }
        if part.isLast { giveDecoder(to: &coders) }
        return part.isLast
    }

    private func makeDecoder() -> UniqueBox<DeflateMessageDecoder> {
        UniqueBox(DeflateMessageDecoder(windowBits: receiving.windowBits, keepsHistory: receiving.keepsHistory, maximumMessageByteCount: maximumMessageByteCount))
    }

    private mutating func open(_ part: WebSocketMessagePart, into message: inout ByteBuffer) throws(WebSocketError) {
        precondition(part.isCompressed, "opening a message that isn't compressed")
        // The rest of a message whose start couldn't be opened: the connection was over then.
        guard decoder != nil else { throw .invalidCompression }
        if part.isFirst { message.removeAll() }
        isOpening = !part.isLast
        var offset = 0, isOpen = true
        // Text comes to about a third or a fourth, and the decoder likes room.
        var room = Swift.min(part.bytes.byteCount &* 4, maximumMessageByteCount) + 512
        while isOpen {
            if message.freeCapacity < room { message.reserveCapacity(Swift.max(message.unreadByteCount + room, Swift.min(message.capacity * 2, maximumMessageByteCount + 512))) }
            do throws(BytesError) {
                let progress = try message.fill { output throws(BytesError) in
                    try decoder!.value.decompress(part.bytes.extracting(droppingFirst: offset), into: &output, flush: part.isLast ? .finish : .none)
                }
                offset += progress.consumed
                isOpen = progress.status == .needsOutput
            } catch { throw error == .limitExceeded ? .messageTooBig : .invalidCompression }
            room = 512
        }
        if part.isLast, part.kind == .text, UTF8Span(validating: message.unread) == nil { throw .invalidText }
    }

    // MARK: - Memory

    /// Gives back what a quiet connection doesn't need. Between messages: a message that's half here keeps it all.
    public mutating func releaseMemory() {
        // (Without its history: the next message starts with none, which no decoder minds.)
        encoder = nil
        guard !isOpening, var box = decoder.take(), receiving.keepsHistory else { return }
        // (Taken out and put back: Swift 6.4.4 crashes on `decoder?.value.releaseMemory()`.)
        box.value.releaseMemory()
        decoder = consume box
    }

    mutating func giveCoders(to coders: inout WebSocketDeflateCoders) {
        giveEncoder(to: &coders)
        giveDecoder(to: &coders)
    }

    private mutating func giveEncoder(to coders: inout WebSocketDeflateCoders) {
        guard !sending.keepsHistory, let encoder = encoder.take() else { return }
        coders.give(encoder)
    }

    private mutating func giveDecoder(to coders: inout WebSocketDeflateCoders) {
        guard !receiving.keepsHistory, let decoder = decoder.take() else { return }
        coders.give(decoder)
        isOpening = false
    }
}
