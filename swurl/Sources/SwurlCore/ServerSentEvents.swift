internal import Bytes
public import HTTPBytes
public import HTTPPayload
internal import Synchronization

public extension AsyncClient {
    /// Opens a stream of server-sent events (`text/event-stream`), which browsers' `EventSource` reads.
    ///
    /// ```swift
    /// let events = try await client.events(from: url)
    /// for try await event in events { handle(event) }
    /// ```
    ///
    /// A stream ends whenever its server or the network wants it to, by an error or without one. Whoever wants to go on asks again after ``ServerSentEvents/retry``, and says what they have:
    ///
    /// ```swift
    /// var lastEventID = ""
    /// while !Task.isCancelled {
    ///     do {
    ///         let events = try await client.events(from: url, after: lastEventID)
    ///         defer { lastEventID = events.lastEventID }
    ///         for try await event in events { handle(event) }
    ///         if events.isLast { break }
    ///     } catch let error as TransferError where [.receiveError, .gotNothing, .partialFile, .couldNotConnect, .timedOut].contains(error.code) {}
    ///     try await Task.sleep(for: .seconds(3))
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - options: How it's asked for; ``defaults`` if that isn't said. What they say of its speed and of the time for all of it (``TransferOptions/pacing``, ``ConnectionOptions/transferTimeout``) doesn't
    ///     count: a server may have nothing to tell for hours.
    ///   - lastEventID: The last ID there was, for what came after it; empty for a stream from its start.
    /// - Throws: ``TransferError``, as ``open(_:_:progress:)`` does; ``TransferErrorCode/httpError`` for a status from 400 on; ``TransferErrorCode/weirdServerReply`` for an answer that's no stream of events, a page to
    ///   log in, say.
    func events(from url: HTTPURL, _ options: TransferOptions? = nil, after lastEventID: String = "") async throws(TransferError) -> ServerSentEvents {
        var options = options ?? defaults
        options.pacing = PacingOptions()
        options.connection.transferTimeout = nil
        if !options.request.hasHeader(named: "accept") { try options.request.setHeader(.accept, "text/event-stream") }
        if !options.request.hasHeader(named: "cache-control") { try options.request.setHeader(.cacheControl, "no-store") }
        // (As browsers send it: without blanks at its ends, and not at all if it can't be a field's value. What would be another field is no server's ID.)
        let id = [UInt8](copying: lastEventID.utf8Span.span.bytes.trimmingASCIIBlanks())
        if !id.isEmpty, !id.contains(where: { $0 < 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D || $0 == 0x7F }) {
            try options.request.setHeader("Last-Event-ID", String(decoding: id.span.bytes, as: UTF8.self))
        }
        let response = try await open(url, options).checkingStatus()
        response.body.reader.events.withLock { $0 = ServerSentEventParser(lastEventID: lastEventID) }
        guard response.status != .noContent else { return ServerSentEvents(response.body, isLast: true) }
        let type = response.header(.contentType) ?? "", essence = type.prefix { $0 != ";" && $0 != " " }
        guard response.status == .ok, essence.lowercased() == "text/event-stream" else {
            throw TransferError(.weirdServerReply, "No stream of events: \(response.status.code)\(type.isEmpty ? "" : ", \(type)")")
        }
        return ServerSentEvents(response.body, isLast: false)
    }
}

public extension ResponseBody {
    /// Its server-sent events, whatever its type says: for a request that isn't made by ``AsyncClient/events(from:_:after:)``. Asked for again, they go on where they were left.
    var serverSentEvents: ServerSentEvents { ServerSentEvents(self, isLast: false) }
}

/// The events of a stream, one after the other, for one reader at a time.
///
/// Cancelling the task that reads ends the request, and so does letting go of this.
public struct ServerSentEvents: AsyncSequence, Sendable {
    private let reader: BodyReader
    /// Whether the server wants nobody to ask again: it answered with a 204, and there are no events.
    public let isLast: Bool

    init(_ body: ResponseBody, isLast: Bool) { (reader, self.isLast) = (body.reader, isLast) }

    /// The last ID that the server gave, or the one that was asked with: for who asks for what comes after it.
    public var lastEventID: String { reader.events.withLock(\.lastEventID) }
    /// How long the server wants to be left alone before it's asked again, if it has said so.
    public var retry: Duration? { reader.events.withLock(\.retry) }
    /// Ends the request, as ``ResponseBody/cancel()`` does.
    public func cancel() { reader.cancel() }

    public struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate let reader: BodyReader

        public mutating func next() async throws(TransferError) -> ServerSentEvent? { try await reader.nextEvent() }
        public mutating func next(isolation _: isolated any Actor?) async throws(TransferError) -> ServerSentEvent? { try await reader.nextEvent() }
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(reader: reader) }
}
