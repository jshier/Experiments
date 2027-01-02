internal import Bytes
public import HTTPBytes

/// A response in one piece, its body in memory: what ``Client/response(to:_:atMost:)`` gives.
public struct Response: Sendable {
    /// Where it came from: the last redirect's target, if there were any. Without a user name and password; with the fragment it was given, the redirect's own if there was one, as curl has it.
    public var url: HTTPURL
    public var status: HTTPStatus
    public var version: HTTPVersion
    /// The head's fields in order, their names as they came. (Those after a chunked body aren't among them.)
    public var fields: HTTPFieldStore
    public var body: [UInt8]
    /// How it went.
    public var metrics: TransferMetrics
}

public extension Client {
    /// Requests `url`, and whatever it redirects to if `options` say so, and gives the last response whole.
    ///
    /// ```swift
    /// let answer = try client.response(to: url, atMost: 1 << 20)
    ///
    /// var options = TransferOptions()
    /// options.request.method = .post
    /// options.request.body = .bytes(json)
    /// options.request.contentType = "application/json"
    /// let created = try client.response(to: url, options, atMost: 1 << 20)
    /// ```
    ///
    /// Any response with a head is one, whatever its status: 404 isn't an error here. One without (HTTP/0.9) always is.
    ///
    /// - Parameter maximumBodyByteCount: The largest body that's taken, as it's sent and as it's decoded; ``TransferOptions/maximumBodyByteCount`` holds too if
    ///   it's less.
    /// - Throws: ``TransferError``, ``TransferErrorCode/fileSizeExceeded`` for a larger body: never a part of one.
    func response(to url: HTTPURL, _ options: TransferOptions = TransferOptions(), atMost maximumBodyByteCount: Int) throws(TransferError) -> Response {
        precondition(maximumBodyByteCount >= 0, "A body can't have fewer than 0 bytes")
        try options.checkText()
        var gatherer = ResponseGatherer(), info = TransferInfo()
        let lastURL = try transfer(url, options.gathering(atMost: maximumBodyByteCount), handler: &gatherer, info: &info)
        guard let response = gatherer.takeResponse(from: lastURL, info) else { throw .emptyReply }
        return response
    }
}

extension TransferOptions {
    /// For a response in one piece.
    func gathering(atMost maximumBodyByteCount: Int) -> Self {
        var options = self
        // (Going past it throws: the reader's rule for `--max-filesize`.)
        options.maximumBodyByteCount = min(maximumBodyByteCount, self.maximumBodyByteCount)
        options.wantsHeadText = false
        options.acceptsHeadless = false
        return options
    }
}

/// Keeps the last response.
struct ResponseGatherer: ~Copyable {
    private var head: ResponseHead?
    private var fields = HTTPFieldStore(), body: [UInt8] = []
    private var hasInvalidField = false
    /// Whether `fields` has memory of its own: what it had goes with each response.
    private var hasRoomForFields = false
    /// Whether there's a response's head, of one that nothing follows.
    var hasHead: Bool { head != nil }
    /// What a body's announced size is believed for: the rest of the room is made as it comes.
    private static let maximumReservedByteCount = 1 << 20

    /// The response, once it's over, or its head, once that's there; `nil` if there was none.
    ///
    /// - Parameters:
    ///   - url: Where it's from.
    ///   - isOver: Whether that's all of it.
    mutating func takeResponse(from url: HTTPURL, _ info: borrowing TransferInfo, isOver: Bool = true) -> Response? {
        guard let head else { return nil }
        var url = url
        url.removeUserInfo()
        // The response gets their memory. (Emptied while it shares them, each would be given as much again at once, which a request that's over never fills.)
        let fields = fields, body = body
        self.fields = HTTPFieldStore()
        self.body = []
        hasRoomForFields = false
        startOver()
        return Response(url: url, status: head.status, version: head.version, fields: fields, body: body, metrics: TransferMetrics(info, isOver: isOver))
    }

    private mutating func startOver() {
        head = nil
        fields.removeAll()
        body.removeAll(keepingCapacity: true)
        hasInvalidField = false
    }
}

// (In extensions with their methods: so the compiler warns of one that's misspelt, which a default would hide.)
extension ResponseGatherer: ResponseHandler {
    mutating func receiveField(_ field: HTTPFieldView) {
        // Room for a usual response's: three allocations, where growing from nothing takes eleven.
        if !hasRoomForFields {
            fields = HTTPFieldStore(byteCapacity: 512, fieldCapacity: 16)
            hasRoomForFields = true
        }
        do { try fields.append(field) } catch { hasInvalidField = true }
    }

    mutating func receiveHead(_ head: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition {
        guard !hasInvalidField else { throw TransferError(.weirdServerReply, "A header field HTTP doesn't allow") }
        let isInterim = head.status.kind == .informational && head.status != .switchingProtocols
        guard !isInterim, !head.isFollowed else {
            startOver()
            return .discard
        }
        self.head = head
        body.reserveCapacity(min(head.contentLength ?? 0, Self.maximumReservedByteCount))
        return .deliver
    }

    mutating func receiveBody(_ bytes: RawSpan) throws(TransferError) { body.append(copying: bytes) }
}

extension ResponseGatherer: TransferObserver {
    /// Another request, maybe the same again: what came before was no answer to it.
    mutating func willSend(_: RawSpan) { startOver() }
}

// MARK: - What's most often asked of one

public extension Response {
    /// The first field of a name, as text.
    func header(_ name: HTTPFieldName) -> String? { fields.text(of: name) }
    /// The same by any name, whatever its case.
    func header(_ name: String) -> String? { fields.text(of: name) }

    /// The body as UTF-8, whatever its `charset` says; what isn't UTF-8 is replaced.
    var text: String { String(decoding: body, as: UTF8.self) }

    /// Takes a status from 400 on for a failure, as `--fail` does.
    ///
    /// ```swift
    /// let answer = try await client.response(to: url).checkingStatus()
    /// ```
    ///
    /// - Throws: ``TransferErrorCode/httpError``, with the number as its ``TransferError/status``. (Whoever wants the body of such an answer looks at ``status`` instead.)
    func checkingStatus() throws(TransferError) -> Self {
        guard status.code < 400 else { throw .httpError(status.code) }
        return self
    }
}

public extension StreamingResponse {
    /// As ``Response/header(_:)``.
    func header(_ name: HTTPFieldName) -> String? { fields.text(of: name) }
    func header(_ name: String) -> String? { fields.text(of: name) }

    /// As ``Response/checkingStatus()``. If it throws the request ends with the last who has this response: nobody reads its body then.
    func checkingStatus() throws(TransferError) -> Self {
        guard status.code < 400 else { throw .httpError(status.code) }
        return self
    }
}
