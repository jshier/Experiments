internal import Bytes
internal import BytesCrypto
internal import BytesSockets
internal import BytesSocketsAsync
internal import Darwin
internal import FileBytes
internal import HTTP1

/// A request on its way out when it can't leave in one call: its head, then a body that's too large to be sure the socket
/// takes it whole, a file, a form with files in it, or something read as it comes.
///
/// It never blocks: whoever drives it waits for the socket to be writable *or readable*, since a server may answer before it has
/// read everything (an error, or an echo of what it has read so far, which would otherwise fill both ends).
struct Upload: ~Copyable {
    enum Step {
        /// Sent something; more may go at once.
        case progress
        /// The socket is full.
        case blocked
        /// Nothing to send until ``descriptorToWaitFor()`` has more: then ``readSource()``. (Or until ``supplied`` was woken.)
        case needsSource
        case done
    }

    private let body: RequestBody
    private let isChunked: Bool
    /// Who gives the body, if a ``BodySource`` does.
    let supplied: SuppliedBody?
    /// The next part of the body: parts are a form's segments; anything else is one.
    private var part = 0
    /// The next byte of the part.
    private var position = 0
    /// The form's file being sent, or -1.
    private var partDescriptor: Int32 = -1
    /// Who says when a stream with a name has something, and whether that was looked into: of the part being sent.
    private var pipeWatch: NamedPipeWatch?, isPipeKnown = false
    /// Bytes ready to go: the head at first, then what was read from a source.
    private var staged: ByteBuffer
    /// There are credentials in the head: it's cleared once it's sent.
    private var isHeadSecret: Bool
    private var isStreamEnded = false
    /// Whether any of the body was taken from a source that can't be read again.
    private(set) var consumedStream = false
    /// Body bytes sent, or staged to be (framing aside).
    private(set) var bodyByteCount = 0

    /// What's read of a file or a stream at once. (A 100 MB file through TLS on an M1 Max took 10% more cycles 64 KB at a time, and 3%
    /// fewer 256 KB at a time.)
    private static let readByteCount = 128 << 10
    /// A chunk of a chunked body.
    private static let chunkByteCount = 64 << 10
    /// Room for a chunk's framing: 16 digits, two CR LFs.
    private static let chunkOverhead = 24

    /// Whose messages the body is, each read one, with the answers this end owes the server between them.
    private let webSocket: WebSocketExchange?

    private let observer: any SentBodyObserver?
    /// How much of a body in memory `observer` has seen.
    private var shownCount = 0

    init(head: RawSpan, body: RequestBody, isChunked: Bool, isHeadSecret: Bool = false, supplied: SuppliedBody? = nil, webSocket: WebSocketExchange? = nil, observer: any SentBodyObserver? = nil) {
        self.isHeadSecret = isHeadSecret
        self.webSocket = webSocket
        self.observer = observer
        self.body = body
        self.supplied = supplied
        self.isChunked = isChunked
        staged = ByteBuffer(capacity: head.byteCount)
        staged.append(copying: head)
    }

    deinit { if partDescriptor >= 0 { close(partDescriptor) } }

    /// What comes next of the body.
    private enum Source {
        /// Bytes in memory, from an offset.
        case bytes([UInt8], Range<Int>)
        /// A file's bytes from an offset, that many.
        case file(Int32, offset: Int, count: Int)
        /// Whatever a descriptor gives.
        case stream(Int32)
        /// Whatever this gives.
        case supplied(SuppliedBody)
        case end
    }

    /// The part being sent, less what has gone. Opens a form's files as they come.
    private mutating func source() throws(SocketFailure) -> Source {
        switch body {
        case .none: return .end
        case let .bytes(bytes): return position < bytes.count ? .bytes(bytes, position..<bytes.count) : .end
        case let .file(descriptor, offset, count):
            return position < count ? .file(descriptor, offset: offset &+ position, count: count &- position) : .end
        case let .stream(descriptor): return isStreamEnded ? .end : .stream(descriptor)
        case .source: return supplied!.isAtEnd ? .end : .supplied(supplied!)
        case let .multipart(form):
            while part < form.segments.count {
                switch form.segments[part] {
                case let .bytes(range):
                    if position < range.count { return .bytes(form.bytes, range.lowerBound &+ position..<range.upperBound) }
                case let .file(path, count):
                    if position < count { return try .file(openPart(path), offset: position, count: count &- position) }
                case let .standardInput(offset, count):
                    if position < count { return .file(STDIN_FILENO, offset: offset &+ position, count: count &- position) }
                case let .stream(path):
                    if !isStreamEnded { return try .stream(path == [UInt8(ascii: "-")] ? STDIN_FILENO : openPart(path)) }
                }
                part &+= 1
                position = 0
                isStreamEnded = false
                if partDescriptor >= 0 { close(partDescriptor) }
                partDescriptor = -1
                (pipeWatch, isPipeKnown) = (nil, false)
            }
            // A form without segments is its bytes.
            return form.segments.isEmpty && position < form.bytes.count ? .bytes(form.bytes, position..<form.bytes.count) : .end
        }
    }

    private mutating func openPart(_ path: [UInt8]) throws(SocketFailure) -> Int32 {
        if partDescriptor < 0 {
            partDescriptor = FileIO.open(path, O_RDONLY)
            guard partDescriptor >= 0 else { throw .source(errno) }
        }
        return partDescriptor
    }

    // MARK: Sending

    /// Sends the head, or what's left of it.
    mutating func sendHead(on connection: Connection) throws(SocketFailure) -> Step {
        guard !staged.isEmpty else { return .done }
        let count = try connection.sendAvailable(staged.unread, RawSpan())
        guard count >= 0 else { return try Self.failed() }
        consumeStaged(count)
        return staged.isEmpty ? .done : .progress
    }

    /// Sends some more: what's staged, with a chunk or a stretch of the body after it.
    mutating func send(on connection: Connection) throws(SocketFailure) -> Step {
        if let webSocket { return try sendMessages(of: webSocket, on: connection) }
        let source = try source()
        if isChunked {
            // Framed, a stretch at a time.
            if staged.isEmpty {
                switch source {
                case let .bytes(bytes, range):
                    stageChunk(bytes.span.bytes.extracting(range.lowerBound..<Swift.min(range.upperBound, range.lowerBound &+ Self.chunkByteCount)))
                case .file, .stream: return .needsSource
                case let .supplied(supplied):
                    switch try stage(supplied) {
                    case .bytes: break
                    case .waits: return try Self.waiting(on: connection)
                    case .end: stageEnd()
                    }
                case .end:
                    guard !hasStagedEnd else { return try Self.finished(on: connection) }
                    stageEnd()
                }
            }
            return try sendStaged(on: connection)
        }
        switch source {
        case let .bytes(bytes, range):
            if let observer, shownCount <= bodyByteCount {
                observer.willSendBody(bytes.span.bytes.extracting(range))
                shownCount = bodyByteCount &+ range.count
            }
            let headCount = staged.unreadByteCount
            let count = try connection.sendAvailable(staged.unread, bytes.span.bytes.extracting(range))
            guard count >= 0 else { return try Self.failed() }
            let fromHead = Swift.min(count, headCount)
            consumeStaged(fromHead)
            advance(count &- fromHead)
            return .progress
        case let .file(descriptor, offset, count):
            guard staged.isEmpty else { return try sendStaged(on: connection) }
            // TLS seals what it's given: the file is read.
            guard connection.tls == nil, connection.tunnel == nil, observer == nil else { return .needsSource }
            // The length is always what's left, never 0: that means "to the file's end", which a growing file moves.
            let sent = connection.sendFile(descriptor, from: offset, count: count)
            guard sent >= 0 else { return try Self.failed() }
            // Shorter than when its size was announced: nothing can end the request properly.
            guard sent > 0 else { throw .source(0) }
            advance(sent)
            return .progress
        case .stream: return staged.isEmpty ? .needsSource : try sendStaged(on: connection)
        case let .supplied(supplied):
            guard staged.isEmpty else { return try sendStaged(on: connection) }
            return switch try stage(supplied) {
            case .bytes: try sendStaged(on: connection)
            case .waits: try Self.waiting(on: connection)
            case .end: try Self.finished(on: connection)
            }
        case .end: return staged.isEmpty ? try Self.finished(on: connection) : try sendStaged(on: connection)
        }
    }

    /// The same for a WebSocket: ``Step/done`` says that there's nothing more for now, as the server may still want answers.
    private mutating func sendMessages(of webSocket: WebSocketExchange, on connection: Connection) throws(SocketFailure) -> Step {
        if !webSocket.hasOutput, webSocket.takesMessages {
            switch try source() {
            case let .bytes(bytes, range):
                let part = range.lowerBound..<Swift.min(range.upperBound, range.lowerBound &+ Self.chunkByteCount)
                stageMessage(bytes.span.bytes.extracting(part), webSocket)
            case .file, .stream: return .needsSource
            case .supplied, .end: break
            }
        }
        guard webSocket.hasOutput else { return try Self.finished(on: connection) }
        let count = try webSocket.push(on: connection)
        guard count >= 0 else { return try Self.failed() }
        return .progress
    }

    private mutating func stageMessage(_ bytes: RawSpan, _ webSocket: WebSocketExchange) {
        webSocket.send(bytes)
        observer?.willSendBody(bytes)
        advance(bytes.byteCount)
    }

    private mutating func consumeStaged(_ count: Int) {
        staged.consume(count)
        guard isHeadSecret, staged.isEmpty else { return }
        staged.eraseFreeCapacity()
        isHeadSecret = false
    }

    private mutating func advance(_ count: Int) {
        position &+= count
        bodyByteCount &+= count
    }

    private mutating func sendStaged(on connection: Connection) throws(SocketFailure) -> Step {
        let step = try sendHead(on: connection)
        return step == .done ? .progress : step
    }

    /// Everything has been handed over; what TLS sealed may still wait for the socket.
    private static func finished(on connection: Connection) throws(SocketFailure) -> Step {
        connection.pushSealed() ? .done : try failed()
    }

    /// Nothing more for now: what TLS sealed goes out first, since who makes the body may be waiting for the answer to it.
    private static func waiting(on connection: Connection) throws(SocketFailure) -> Step {
        connection.pushSealed() ? .needsSource : try failed()
    }

    private static func failed() throws(SocketFailure) -> Step {
        guard errno == EAGAIN || errno == EINTR || errno == ENOBUFS else { throw .system(errno) }
        return .blocked
    }

    // MARK: Reading sources

    /// The descriptor to wait for after ``Step/needsSource``, or -1: each time it's waited for. (A file is always ready.)
    mutating func descriptorToWaitFor() -> Int32 {
        let stream: Int32
        switch body {
        case let .stream(descriptor): stream = descriptor
        case let .file(descriptor, _, _): return descriptor
        case .multipart: stream = partDescriptor >= 0 ? partDescriptor : STDIN_FILENO
        case .source: return supplied!.descriptor
        default: return -1
        }
        // (The end of a named pipe is nothing that `poll` or a queue would hear of.)
        if !isPipeKnown { (pipeWatch, isPipeKnown) = (NamedPipeWatch(for: stream), true) }
        guard let pipeWatch else { return stream }
        pipeWatch.arm()
        return pipeWatch.descriptor
    }

    /// Reads the source once (it has something, or has ended) and stages that, as a chunk if the body is chunked.
    mutating func readSource() throws(SocketFailure) {
        let descriptor: Int32, limit: Int, fileOffset: Int
        switch try source() {
        case let .file(file, offset, count): (descriptor, limit, fileOffset) = (file, Swift.min(count, Self.readByteCount), offset)
        case let .stream(stream):
            pipeWatch?.disarm()
            (descriptor, limit, fileOffset) = (pipeWatch?.pipe ?? stream, Self.readByteCount, -1)
        // (Read when it's sent.)
        case .bytes, .supplied, .end: return
        }
        // A chunk's size comes before it, and a message's header: those bytes are read apart. The rest go where they're sent from.
        let isApart = isChunked || webSocket != nil
        var chunk = ByteBuffer(capacity: isApart ? Self.chunkByteCount : 1)
        var count = 0
        if isApart {
            chunk.withFreeCapacity { room, written in
                count = Self.readOnce(descriptor, limit, at: fileOffset, into: &room)
                written = Swift.max(count, 0)
            }
        } else {
            staged.reserveCapacity(Self.readByteCount)
            staged.withFreeCapacity { room, written in
                count = Self.readOnce(descriptor, limit, at: fileOffset, into: &room)
                written = Swift.max(count, 0)
            }
            if let observer, count > 0 { observer.willSendBody(staged.unread.extracting(last: count)) }
        }
        // A named pipe, or a descriptor shared with a program that made it non-blocking: nothing yet.
        if count < 0, errno == EAGAIN { return }
        guard count >= 0 else { throw .source(errno) }
        if fileOffset < 0 { consumedStream = true }
        guard count > 0 else {
            // A file must have what it had.
            guard fileOffset < 0 else { throw .source(0) }
            isStreamEnded = true
            return
        }
        if let webSocket {
            stageMessage(chunk.unread, webSocket)
        } else if isChunked {
            stageChunk(chunk.unread)
        } else {
            advance(count)
        }
    }

    /// Stages what the body's source has, as a chunk if the body is chunked.
    private mutating func stage(_ supplied: SuppliedBody) throws(SocketFailure) -> Taken {
        if isChunked {
            var chunk = ByteBuffer(capacity: Self.chunkByteCount)
            let taken = try chunk.fill { room throws(SocketFailure) in try supplied.read(into: &room) }
            if !chunk.isEmpty { stageChunk(chunk.unread) }
            return taken
        }
        staged.reserveCapacity(Self.readByteCount)
        let taken = try staged.fill { room throws(SocketFailure) in try supplied.read(into: &room) }
        if !staged.isEmpty { observer?.willSendBody(staged.unread) }
        advance(staged.unreadByteCount)
        return taken
    }

    /// One read of at most `limit` bytes into `room`, from `offset` or, if that's negative, from where the descriptor is; -1 with
    /// `errno`.
    private static func readOnce(_ descriptor: Int32, _ limit: Int, at offset: Int, into room: inout MutableRawSpan) -> Int {
        room.withUnsafeMutableBytes { room in
            let size = Swift.min(room.count, limit)
            var count = 0
            // Unsafe: reads into the span. Safe: at most its size, and only what was read is counted.
            repeat {
                count = unsafe offset >= 0 ? pread(descriptor, room.baseAddress!, size, off_t(offset)) : read(descriptor, room.baseAddress!, size)
            } while count < 0 && errno == EINTR
            return count
        }
    }

    private var hasStagedEnd = false

    private mutating func stageEnd() {
        hasStagedEnd = true
        frame(RawSpan(), .finish)
    }

    private mutating func stageChunk(_ bytes: RawSpan) {
        frame(bytes, .none)
        advance(bytes.byteCount)
    }

    private mutating func frame(_ bytes: RawSpan, _ flush: TransformFlush) {
        let earlierCount = staged.unreadByteCount
        defer { observer?.willSendBody(staged.unread.extracting(droppingFirst: earlierCount)) }
        staged.reserveCapacity(bytes.byteCount &+ Self.chunkOverhead)
        var chunker = HTTP1Chunker()
        staged.fill { output in _ = chunker.transform(bytes, into: &output, flush: flush) }
    }
}

extension ByteBuffer {
    /// Clears all of the buffer but its unread bytes: what was sent is still there.
    mutating func eraseFreeCapacity() {
        // (All that's free is at the end then.)
        compact()
        withFreeCapacity { span, written in
            secureZero(&span)
            written = 0
        }
    }
}

// MARK: - For protocols that frame it themselves

extension Upload {
    enum Taken { case bytes, waits, end }

    /// Whether the whole body has been taken. (A stream says so only when it has been read to its end.)
    var isAtEnd: Bool {
        mutating get throws(SocketFailure) { if case .end = try source() { true } else { false } }
    }

    /// Puts the body's next bytes into `window`, which is empty, for frames to be made of.
    ///
    /// - Parameters:
    ///   - isReady: Whether a stream has something to read, or has ended: said once for each time that it has.
    ///   - isRead: Set when what's in the window is the last of the body.
    /// - Returns: Whether that's done; if not, the source is to be waited for.
    mutating func fill(_ window: inout UploadWindow, isReady: inout Bool, isRead: inout Bool) throws(SocketFailure) -> Bool {
        let taken = try take(into: &window, isReady: isReady)
        isReady = false
        switch taken {
        case .bytes: isRead = try isAtEnd
        case .end: isRead = true
        case .waits: return false
        }
        return true
    }

    /// Puts the body's next bytes into `window`: all that's in memory, as it is, or what one read gives.
    ///
    /// - Parameter isReady: Whether a stream has something to read, or has ended; if not, it's to be waited for.
    private mutating func take(into window: inout UploadWindow, isReady: Bool) throws(SocketFailure) -> Taken {
        let descriptor: Int32, limit: Int, fileOffset: Int
        switch try source() {
        case let .bytes(bytes, range):
            window.lend(bytes, range)
            observer?.willSendBody(bytes.span.bytes.extracting(range))
            advance(range.count)
            return .bytes
        case let .file(file, offset, count): (descriptor, limit, fileOffset) = (file, count, offset)
        case let .stream(stream):
            guard isReady else { return .waits }
            pipeWatch?.disarm()
            (descriptor, limit, fileOffset) = (pipeWatch?.pipe ?? stream, .max, -1)
        case let .supplied(supplied):
            let taken = try window.fill { room throws(SocketFailure) in try supplied.read(into: &room) }
            if !window.isEmpty { observer?.willSendBody(window.unread) }
            advance(window.unreadByteCount)
            return taken
        case .end: return .end
        }
        var count = 0
        window.read { room, written in
            count = Self.readOnce(descriptor, limit, at: fileOffset, into: &room)
            written = Swift.max(count, 0)
        }
        if count < 0, errno == EAGAIN { return .waits }
        guard count >= 0 else { throw .source(errno) }
        if fileOffset < 0 { consumedStream = true }
        guard count > 0 else {
            guard fileOffset < 0 else { throw .source(0) }
            isStreamEnded = true
            return try take(into: &window, isReady: false)
        }
        observer?.willSendBody(window.unread)
        advance(count)
        return .bytes
    }
}
