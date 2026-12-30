public import Bytes
public import HTTPBytes
internal import HTTPPayload

/// A response whose body comes as it's read: what ``AsyncClient/open(_:_:)`` gives.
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
/// Its server is kept waiting while nobody reads (``AsyncClientLimits/bodyBufferSize``). Cancelling a task that waits for a piece ends the request, and so does letting go of a
/// body that hasn't been read to its end. It keeps the client there until then.
public struct ResponseBody: AsyncSequence, Sendable {
    private let reader: BodyReader

    init(_ request: AsyncRequest, of client: AsyncClient) { reader = BodyReader(request, client) }

    /// How all of it went, once it's over: the body has come to its end, though maybe not to its reader yet, or the request has failed or was cancelled. `nil` before.
    public var metrics: TransferMetrics? { reader.metrics }

    /// The next piece, in exchange for `buffer`: what's in that is dropped, and its memory is used for what comes next.
    ///
    /// - Precondition: Nobody else is reading.
    /// - Returns: `false` once there's nothing more.
    /// - Throws: ``TransferError``, after all that came before it; but of a body whose coding is broken, the last 256 KB before the place may be missing.
    public func read(into buffer: inout ByteBuffer) async throws(TransferError) -> Bool { try await reader.read(into: &buffer) }

    public struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate let reader: BodyReader

        public mutating func next() async throws(TransferError) -> [UInt8]? { try await reader.next() }
        public mutating func next(isolation _: isolated any Actor?) async throws(TransferError) -> [UInt8]? { try await reader.next() }
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(reader: reader) }
}

/// The reader's side of a body. Its bytes are decoded here, in the reader's task: a few of them can be any number, and would keep the client's thread from everybody else.
private final class BodyReader: @unchecked Sendable {
    private let request: AsyncRequest, client: AsyncClient
    // (`@unchecked`: these are only used by the one who reads, which `beginReading()` sees to.)
    /// What undoes its codings; `nil` until it's known that it has any.
    private var decoding: BodyDecoding?
    private var hasBegun = false
    /// For pieces that are copied out of it.
    private var spare = ByteBuffer(capacity: 0)

    init(_ request: AsyncRequest, _ client: AsyncClient) { (self.request, self.client) = (request, client) }
    var metrics: TransferMetrics? { request.metrics }
    // (Before the client goes, if it's only here any more.)
    deinit { request.abandon(client.mailbox) }

    func next() async throws(TransferError) -> [UInt8]? {
        var buffer = ByteBuffer(capacity: 0)
        request.beginReading()
        swap(&buffer, &spare)
        defer {
            buffer.removeAll()
            swap(&buffer, &spare)
            request.endReading()
        }
        return try await fill(&buffer) ? [UInt8](copying: buffer.unread) : nil
    }

    func read(into buffer: inout ByteBuffer) async throws(TransferError) -> Bool {
        request.beginReading()
        defer { request.endReading() }
        return try await fill(&buffer)
    }

    private func fill(_ buffer: inout ByteBuffer) async throws(TransferError) -> Bool {
        buffer.removeAll()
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

    /// Decodes a piece of what there is.
    ///
    /// - Returns: `false` if that takes more bytes.
    mutating func decode(into buffer: inout ByteBuffer) throws(TransferError) -> Bool {
        if decoder == nil {
            guard !encoded.isEmpty else { return false }
            do { decoder = try HTTPContentDecoder(contentEncoding: contentEncoding.span.bytes, maximumDecodedByteCount: .max) } catch { throw ResponseReader.unknownCoding }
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
                encoded.removeAll()
                return false
            }
        }
    }
}
