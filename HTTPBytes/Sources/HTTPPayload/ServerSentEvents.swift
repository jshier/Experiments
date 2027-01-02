internal import Bytes
internal import HTTPBytes

/// An event of a stream of server-sent events (`text/event-stream`; WHATWG HTML §9.2), as ``ServerSentEventParser`` gives it.
public struct ServerSentEvent: Sendable, Hashable {
    /// What kind of event it is: `message` unless the server says another.
    public var name: String
    /// Its text: lines with LF between them. It may be empty.
    public var data: String
    /// The last ID the server has given, with this event or one before it: empty if it never gave one.
    public var id: String

    public init(name: String = "message", data: String, id: String = "") {
        self.name = name
        self.data = data
        self.id = id
    }
}

/// Reads server-sent events (`text/event-stream`) from a response's body, decoded and in pieces of any size, as WHATWG HTML §9.2.6 says: what browsers' `EventSource` gives.
///
/// ```swift
/// var parser = ServerSentEventParser()
/// for try await piece in body {
///     var bytes = piece.span.bytes
///     while let event = try parser.next(in: &bytes) { show(event) }
/// }
/// ```
///
/// A stream ends at any time, and whoever wants to go on asks again, with `Last-Event-ID: ` and ``lastEventID``, after ``retry`` (or a few seconds, if the server has said nothing).
/// What came after the last empty line isn't an event, so there's nothing to do at the end.
///
/// An event is given as soon as its empty line is there. Each byte is looked at once, however small the pieces are, and what's kept between them is an event's text at most
/// (``maximumEventByteCount``), never its comments.
public struct ServerSentEventParser: Sendable {
    /// The most bytes of an event, its data, name, and ID together, each as far as it's there.
    public let maximumEventByteCount: Int
    /// The ID to ask for what follows with: that of the last block that had one, which an empty line has ended, without data too. Empty if there's none.
    public private(set) var lastEventID: String
    /// How long the server wants a client to wait before it connects again, if it has said so.
    public private(set) var retry: Duration?

    // What's there of the event that isn't whole yet. `data` has an LF after each line.
    private var data: [UInt8] = []
    private var name = ""
    private var id: String?

    /// What's there of a line that isn't whole, unless the line ``isSkipped``: then it's a comment or a field that means nothing, and its bytes aren't kept.
    private var line: [UInt8] = []
    private var isSkipped = false
    /// The line before ended with a CR: an LF that comes next belongs to it.
    private var endedWithCarriageReturn = false
    /// How many bytes of a byte order mark the stream has begun with; `nil` once it's clear whether it has one.
    private var markCount: Int? = 0
    private var hasFailed = false

    /// A parser for the start of a stream.
    ///
    /// - Parameters:
    ///   - lastEventID: The ID that the stream was asked for with, if there was one: events that come without an ID still have this one, as in browsers.
    ///   - maximumEventByteCount: The most bytes of an event that are kept.
    public init(lastEventID: String = "", maximumEventByteCount: Int = 1 << 20) {
        precondition(maximumEventByteCount > 0, "A limit that no event fits in")
        self.lastEventID = lastEventID
        self.maximumEventByteCount = maximumEventByteCount
    }

    /// The next event, or `nil` if the bytes end before it does. What was read is taken from `bytes`: all of them if it's `nil`.
    ///
    /// - Throws: ``HTTPPayloadError/tooLarge`` for an event of more than ``maximumEventByteCount`` bytes, and then for all that follows. (Nothing else can be wrong: what has no meaning is
    ///   passed over.) The events before it have been given.
    public mutating func next(in bytes: inout RawSpan) throws(HTTPPayloadError) -> ServerSentEvent? {
        guard !hasFailed else { throw .tooLarge }
        if markCount != nil { skipMark(in: &bytes) }
        while bytes.byteCount > 0 {
            if endedWithCarriageReturn {
                endedWithCarriageReturn = false
                if bytes.byte(at: 0) == 0x0A {
                    bytes = bytes.extracting(droppingFirst: 1)
                    continue
                }
            }
            guard let end = bytes.firstByteOffset(where: { $0.matching(0x0A) | $0.matching(0x0D) }) else {
                let rest = bytes
                bytes = bytes.extracting(last: 0)
                try keep(rest)
                return nil
            }
            let rest = bytes.extracting(first: end)
            endedWithCarriageReturn = bytes.byte(at: end) == 0x0D
            bytes = bytes.extracting(droppingFirst: end &+ 1)
            if let event = try endLine(rest) { return event }
        }
        return nil
    }

    /// A byte order mark at the very start isn't part of the first line.
    private mutating func skipMark(in bytes: inout RawSpan) {
        while let count = markCount, bytes.byteCount > 0 {
            let mark: [3 of UInt8] = [0xEF, 0xBB, 0xBF]
            if bytes.byte(at: 0) == mark[count] {
                bytes = bytes.extracting(droppingFirst: 1)
                markCount = count == 2 ? nil : count + 1
            } else {
                // (With half of one, the first line is a field that nobody knows.)
                isSkipped = count > 0
                markCount = nil
            }
        }
    }

    /// Keeps what's there of a line.
    private mutating func keep(_ piece: RawSpan) throws(HTTPPayloadError) {
        guard !isSkipped else { return }
        // (Before it's copied: a long comment never is.)
        if line.isEmpty, case .meaningless = Line(piece, isWhole: false) {
            isSkipped = true
            return
        }
        line.append(copying: piece)
        switch Line(line.span.bytes, isWhole: false) {
        case .meaningless:
            isSkipped = true
            line.removeAll(keepingCapacity: true)
        case .beginning: break
        case let .field(_, start): try checkRoom(for: line.count &- start)
        }
    }

    /// Takes a line whose last bytes are `rest`, and gives the event that ends with it, if it's empty.
    private mutating func endLine(_ rest: RawSpan) throws(HTTPPayloadError) -> ServerSentEvent? {
        if isSkipped {
            isSkipped = false
            return nil
        }
        if line.isEmpty {
            if rest.byteCount == 0 { return endEvent() }
            try take(rest)
        } else {
            line.append(copying: rest)
            var whole: [UInt8] = []
            swap(&whole, &line)
            try take(whole.span.bytes)
            // (Its memory for the next one, unless it's much.)
            whole.removeAll(keepingCapacity: whole.capacity <= Self.keptCapacity)
            swap(&whole, &line)
        }
        return nil
    }

    /// Takes a whole line.
    private mutating func take(_ line: RawSpan) throws(HTTPPayloadError) {
        guard case let .field(field, start) = Line(line, isWhole: true) else { return }
        let value = line.extracting(droppingFirst: start)
        try checkRoom(for: value.byteCount)
        switch field {
        case .data:
            data.append(copying: value)
            data.append(0x0A)
        case .event: name = String(decoding: value, as: UTF8.self)
        case .id:
            if !value.containsByte(where: { $0.matching(0x00) }) { id = String(decoding: value, as: UTF8.self) }
        case .retry:
            // Digits only; a number that no `Int` holds is as good as none.
            if value.byteCount > 0, let milliseconds = HTTPToken.decimal(value) { retry = .milliseconds(milliseconds) }
        }
    }

    /// An empty line: the event, if it has data.
    private mutating func endEvent() -> ServerSentEvent? {
        if let id { lastEventID = id }
        id = nil
        defer {
            data.removeAll(keepingCapacity: data.capacity <= Self.keptCapacity)
            name = ""
        }
        guard !data.isEmpty else { return nil }
        return ServerSentEvent(name: name.isEmpty ? "message" : name, data: String(decoding: data.span.bytes.extracting(droppingLast: 1), as: UTF8.self), id: lastEventID)
    }

    /// Whether an event may have `count` bytes more. (They count as soon as they're there, so that it doesn't matter how a stream is cut up.)
    private mutating func checkRoom(for count: Int) throws(HTTPPayloadError) {
        guard count <= maximumEventByteCount &- data.count &- name.utf8.count &- (id?.utf8.count ?? 0) else {
            hasFailed = true
            (data, line, name, id) = ([], [], "", nil)
            throw .tooLarge
        }
    }

    /// The most memory that's kept for the next event.
    private static var keptCapacity: Int { 64 << 10 }
}

private extension ServerSentEventParser {
    enum Field { case data, event, id, retry }

    /// What a line, or the start of one, is.
    enum Line {
        /// A comment, or a field without a meaning.
        case meaningless
        /// The start of a field's name: what comes next decides.
        case beginning
        /// A field, and where its value starts: after the colon, and one space after that.
        case field(Field, valueStart: Int)

        /// - Precondition: `bytes` isn't empty.
        init(_ bytes: RawSpan, isWhole: Bool) {
            let field: Field, name: StaticString
            switch bytes.byte(at: 0) {
            case UInt8(ascii: "d"): (field, name) = (.data, "data")
            case UInt8(ascii: "e"): (field, name) = (.event, "event")
            case UInt8(ascii: "i"): (field, name) = (.id, "id")
            case UInt8(ascii: "r"): (field, name) = (.retry, "retry")
            default: self = .meaningless; return
            }
            let count = bytes.byteCount, nameCount = name.utf8CodeUnitCount
            guard bytes.extracting(first: min(count, nameCount)).bytesEqual(name.bytes.extracting(first: min(count, nameCount))) else { self = .meaningless; return }
            guard count > nameCount else {
                // (A field's name alone is the field with nothing in it.)
                self = !isWhole ? .beginning : count == nameCount ? .field(field, valueStart: count) : .meaningless
                return
            }
            guard bytes.byte(at: nameCount) == UInt8(ascii: ":") else { self = .meaningless; return }
            let start = nameCount &+ 1
            self = .field(field, valueStart: start < count && bytes.byte(at: start) == 0x20 ? start &+ 1 : start)
        }
    }
}
