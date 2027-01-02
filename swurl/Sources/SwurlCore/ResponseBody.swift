public import Bytes
internal import FileBytes
public import HTTPBytes
internal import HTTPPayload
internal import Synchronization

/// A response whose body comes as it's read: what ``AsyncClient/open(_:_:progress:)`` gives.
public struct StreamingResponse: Sendable {
    public let status: HTTPStatus
    public let version: HTTPVersion
    /// Where it comes from: the last redirect's target, if there were any. Without a user name and password.
    public let url: HTTPURL
    /// The head's fields in order, their names as they came.
    public let fields: HTTPFieldStore
    /// How it went until the head was there. (``ResponseBody/metrics`` has the rest.)
    public let metrics: TransferMetrics
    public let body: ResponseBody
}

/// A response's body, for one reader at a time: whatever has come since the last piece, decoded if it was compressed.
///
/// ```swift
/// for try await piece in response.body { hash.update(piece) }
///
/// var buffer = ByteBuffer(capacity: 0)
/// while try await response.body.read(into: &buffer) { try file.write(buffer.unread) }
/// ```
///
/// ``lines`` are for text that comes line by line, ``collect(atMost:)`` and ``write(to:)`` for all of it. Ways of reading may follow each other: each goes on where the last one stopped.
///
/// Its server is kept waiting while nobody reads (``AsyncClientLimits/bodyBufferSize``). Cancelling the task that reads ends the request, whether or not there's something to
/// read, and so does letting go of a body that hasn't been read to its end, or ``cancel()``. It keeps the client there until then.
public struct ResponseBody: AsyncSequence, Sendable {
    let reader: BodyReader

    init(_ request: AsyncRequest, of client: AsyncClient) { reader = BodyReader(request, client) }

    /// How all of it went, once it's over: the body has come to its end, though maybe not to its reader yet, or the request has failed or was cancelled. `nil` before.
    public var metrics: TransferMetrics? { reader.metrics }

    /// The next piece, in exchange for `buffer`: what's in that is dropped, and its memory is used for what comes next.
    ///
    /// - Returns: `false` once there's nothing more.
    /// - Throws: ``TransferError``, after all that came before it; but of a body whose coding is broken, the last 256 KB before the place may be missing. ``TransferErrorCode/badArgument`` if
    ///   another task is reading, which goes on.
    public func read(into buffer: inout ByteBuffer) async throws(TransferError) -> Bool { try await reader.read(into: &buffer) }

    /// The rest of it, in one piece.
    ///
    /// - Parameter maximumByteCount: The most that's taken.
    /// - Throws: ``TransferError``; ``TransferErrorCode/fileSizeExceeded`` if there's more, and the request ends.
    public func collect(atMost maximumByteCount: Int = 16 << 20) async throws(TransferError) -> [UInt8] {
        var bytes: [UInt8] = [], buffer = ByteBuffer(capacity: 0)
        while try await read(into: &buffer) {
            guard buffer.unreadByteCount <= maximumByteCount &- bytes.count else {
                cancel()
                throw .tooLarge(maximumByteCount, after: bytes.count + buffer.unreadByteCount)
            }
            bytes.append(copying: buffer.unread)
        }
        return bytes
    }

    /// Writes the rest of it to a file, as it comes.
    ///
    /// ```swift
    /// let response = try await client.open(url).checkingStatus()
    /// try await response.body.write(to: file.fileDescriptor)
    /// ```
    ///
    /// The calls that write are made by the task itself: this is for files, not for a pipe that somebody may be slow to read.
    ///
    /// - Parameter descriptor: The file's, open for writing. It stays open.
    /// - Returns: How many bytes that were.
    /// - Throws: ``TransferError``; ``TransferErrorCode/writeError`` with the system's (``TransferError/systemError``) if they can't be written, and the request ends.
    @discardableResult
    public func write(to descriptor: Int32) async throws(TransferError) -> Int {
        var byteCount = 0, buffer = ByteBuffer(capacity: 0)
        while try await read(into: &buffer) {
            let error = FileIO.writeAll(descriptor, buffer.unread)
            guard error == 0 else {
                cancel()
                throw .unwritable(error)
            }
            byteCount += buffer.unreadByteCount
        }
        return byteCount
    }

    /// Ends the request: what hasn't been read is dropped, whoever reads is told ``TransferErrorCode/cancelled``, and so is whoever tries later. Nothing happens if it was read to its end.
    public func cancel() { reader.cancel() }

    /// Its lines, as text: each without its end (LF or CR LF), the last one whether or not it has an end. What isn't UTF-8 is replaced, as `String` does it.
    ///
    /// ```swift
    /// for try await line in response.body.lines { handle(line) }
    /// ```
    ///
    /// They're lines of at most 16 MB; ``lines(ofAtMost:)`` sets another limit.
    public var lines: Lines { lines(ofAtMost: 16 << 20) }

    /// - Parameter maximumByteCount: The longest line that's taken: a longer one is an error (``TransferErrorCode/fileSizeExceeded``), not memory without end.
    public func lines(ofAtMost maximumByteCount: Int) -> Lines { Lines(reader: reader, maximumByteCount: maximumByteCount) }

    /// What ``lines`` are.
    public struct Lines: AsyncSequence, Sendable {
        fileprivate let reader: BodyReader
        fileprivate let maximumByteCount: Int

        public struct AsyncIterator: AsyncIteratorProtocol {
            fileprivate let reader: BodyReader, maximumByteCount: Int

            public mutating func next() async throws(TransferError) -> String? { try await reader.nextLine(ofAtMost: maximumByteCount) }
            public mutating func next(isolation _: isolated any Actor?) async throws(TransferError) -> String? { try await reader.nextLine(ofAtMost: maximumByteCount) }
        }

        public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(reader: reader, maximumByteCount: maximumByteCount) }
    }

    public struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate let reader: BodyReader

        public mutating func next() async throws(TransferError) -> [UInt8]? { try await reader.next() }
        public mutating func next(isolation _: isolated any Actor?) async throws(TransferError) -> [UInt8]? { try await reader.next() }
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(reader: reader) }
}

/// The reader's side of a body. Its bytes are decoded here, in the reader's task: a few of them can be any number, and would keep the client's thread from everybody else.
final class BodyReader: @unchecked Sendable {
    private let request: AsyncRequest, client: AsyncClient
    // (`@unchecked`: these are only used by the one who reads, which `beginReading()` sees to.)
    /// What undoes its codings; `nil` until it's known that it has any.
    private var decoding: BodyDecoding?
    private var hasBegun = false
    /// For pieces that are copied out of it.
    private var spare = ByteBuffer(capacity: 0)
    /// What's been read past a line: whoever reads next gets it first, however they read.
    private var rest = ByteBuffer(capacity: 0)
    /// What reads its events, if anybody wants those. (With a lock: who doesn't read asks for the last ID, too.)
    let events = Mutex(ServerSentEventParser())

    init(_ request: AsyncRequest, _ client: AsyncClient) { (self.request, self.client) = (request, client) }
    var metrics: TransferMetrics? { request.metrics }
    // (Before the client goes, if it's only here any more.)
    deinit { request.abandon(client.mailbox) }

    /// Whether there's nothing left to give but the end.
    private var isAtEnd: Bool { request.isTaken && decoding?.encoded.isEmpty ?? true }

    /// (Whoever is reading has the decoder, and what's been read past a line: those go with the body.)
    func cancel() { request.drop(client.mailbox) }

    func next() async throws(TransferError) -> [UInt8]? {
        var buffer = ByteBuffer(capacity: 0)
        try request.beginReading()
        swap(&buffer, &spare)
        defer {
            buffer.removeAll()
            swap(&buffer, &spare)
            request.endReading()
        }
        return try await fill(&buffer) ? [UInt8](copying: buffer.unread) : nil
    }

    func read(into buffer: inout ByteBuffer) async throws(TransferError) -> Bool {
        try request.beginReading()
        defer { request.endReading() }
        return try await fill(&buffer)
    }

    func nextLine(ofAtMost maximumByteCount: Int) async throws(TransferError) -> String? {
        try request.beginReading()
        defer { request.endReading() }
        // (Where no end was found isn't looked at again: a line may come a byte at a time.)
        var searched = 0
        while true {
            let end = rest.unread.firstByteOffset(where: { $0.matching(0x0A) }, from: searched)
            guard end ?? rest.unreadByteCount <= maximumByteCount else {
                throw TransferError(.fileSizeExceeded, "A line of more than \(maximumByteCount) bytes")
            }
            if let end { return Self.takeLine(of: end, from: &rest) }
            searched = rest.unreadByteCount
            guard try await fillRest() else { return rest.isEmpty ? nil : Self.takeLine(of: searched, from: &rest) }
        }
    }

    /// - Parameter byteCount: Those before its LF, or all that there are.
    private static func takeLine(of byteCount: Int, from rest: inout ByteBuffer) -> String {
        let hasEnd = byteCount < rest.unreadByteCount, hasReturn = hasEnd && byteCount > 0 && rest.unread.byte(at: byteCount - 1) == UInt8(ascii: "\r")
        let line = String(decoding: rest.unread.extracting(first: hasReturn ? byteCount - 1 : byteCount), as: UTF8.self)
        rest.consume(hasEnd ? byteCount + 1 : byteCount)
        return line
    }

    /// The next server-sent event; `nil` once there's nothing more. (What's there of one that isn't whole is the parser's, and lost to another way of reading.)
    func nextEvent() async throws(TransferError) -> ServerSentEvent? {
        try request.beginReading()
        defer { request.endReading() }
        while true {
            do throws(HTTPPayloadError) {
                if let event = try events.withLock({ parser throws(HTTPPayloadError) in try Self.takeEvent(from: &rest, by: &parser) }) { return event }
            } catch {
                cancel()
                throw TransferError(.fileSizeExceeded, "An event of more than \(events.withLock(\.maximumEventByteCount)) bytes")
            }
            guard try await fillRest() else { return nil }
        }
    }

    private static func takeEvent(from rest: inout ByteBuffer, by parser: inout ServerSentEventParser) throws(HTTPPayloadError) -> ServerSentEvent? {
        var unread = rest.unread
        let byteCount = unread.byteCount, event = try parser.next(in: &unread), left = unread.byteCount
        rest.consume(byteCount - left)
        return event
    }

    /// Adds the next piece to ``rest``.
    private func fillRest() async throws(TransferError) -> Bool {
        var piece = ByteBuffer(capacity: 0)
        swap(&piece, &spare)
        defer {
            piece.removeAll()
            swap(&piece, &spare)
        }
        // (What's there stays out of the way: it would be given again.)
        var before = ByteBuffer(capacity: 0)
        swap(&before, &rest)
        defer { swap(&before, &rest) }
        guard try await fill(&piece) else { return false }
        if before.isEmpty { swap(&before, &piece) } else {
            if before.availableCapacity < piece.unreadByteCount { before.reserveCapacity(max(before.unreadByteCount + piece.unreadByteCount, 2 * before.capacity)) }
            before.append(copying: piece.unread)
        }
        return true
    }

    private func fill(_ buffer: inout ByteBuffer) async throws(TransferError) -> Bool {
        buffer.removeAll()
        if !rest.isEmpty {
            swap(&buffer, &rest)
            return true
        }
        let isMore = try await takeNext(&buffer)
        if !isMore { request.didReachEnd() }
        return isMore
    }

    private func takeNext(_ buffer: inout ByteBuffer) async throws(TransferError) -> Bool {
        // (Though there may be something to read: a server that's faster than its reader always has something, and the task would never hear that it was cancelled.)
        if Task.isCancelled, !isAtEnd {
            request.abandon(client.mailbox)
            throw .cancelled
        }
        if !hasBegun {
            hasBegun = true
            let contentEncoding = request.contentEncoding
            if !contentEncoding.isEmpty { decoding = BodyDecoding(contentEncoding, limit: request.options.maximumBodyByteCount) }
        }
        guard decoding != nil else { return try await request.takeBytes(&buffer, client.mailbox) }
        while try !decoding!.decode(into: &buffer) {
            var encoded = ByteBuffer(capacity: 0)
            swap(&encoded, &decoding!.encoded)
            let isMore = try await request.takeBytes(&encoded, client.mailbox)
            swap(&encoded, &decoding!.encoded)
            guard isMore else {
                try decoding!.finish()
                return false
            }
        }
        return true
    }
}

/// A body on its way through its decoder.
private struct BodyDecoding: ~Copyable {
    private let contentEncoding: [UInt8]
    /// The most that's decoded, in all.
    private let limit: Int
    /// What isn't decoded yet.
    var encoded = ByteBuffer(capacity: 0)
    private var decoder: HTTPContentDecoder?
    private var decodedByteCount = 0

    /// Decoded at once.
    private static let pieceByteCount = 256 << 10

    init(_ contentEncoding: [UInt8], limit: Int) { (self.contentEncoding, self.limit) = (contentEncoding, limit) }

    /// The body has ended. (None at all is one that needs no decoding.)
    mutating func finish() throws(TransferError) {
        guard decoder != nil else { return }
        do { try decoder!.finish() } catch { throw ResponseReader.unfinishedCoding(contentEncoding) }
        decoder = nil
    }

    private var hasBytesAfterEnd: Bool {
        // (Borrowed: `!` would take it.)
        switch decoder {
        case let .some(decoder): decoder.hasBytesAfterEnd
        case .none: false
        }
    }

    /// Decodes a piece of what there is.
    ///
    /// - Returns: `false` if that takes more bytes.
    mutating func decode(into buffer: inout ByteBuffer) throws(TransferError) -> Bool {
        if decoder == nil {
            guard !encoded.isEmpty else { return false }
            do { decoder = try HTTPContentDecoder(contentEncoding: contentEncoding.span.bytes, maximumDecodedByteCount: .max) } catch { throw ResponseReader.unusableCoding(error) }
        }
        buffer.reserveCapacity(Self.pieceByteCount)
        while true {
            let progress: TransformProgress
            do { progress = try ResponseReader.decode(encoded.unread, &decoder!, into: &buffer) } catch { throw ResponseReader.invalidCoding }
            encoded.consume(progress.consumed)
            if !buffer.isEmpty {
                decodedByteCount &+= buffer.unreadByteCount
                // (The limit is on what's decoded, too.)
                guard decodedByteCount <= limit else { throw .tooLarge(limit, after: limit) }
                return true
            }
            if progress.status == .needsOutput { continue }
            guard !encoded.isEmpty, progress.status != .finished, progress.consumed > 0 else {
                // (Nothing follows what's finished.)
                if progress.status == .finished, !encoded.isEmpty || hasBytesAfterEnd { throw ResponseReader.invalidCoding }
                encoded.removeAll()
                return false
            }
        }
    }
}
