import Bytes
import HTTP3
import HTTPBytes
import Testing

/// What a transport delivers at once: a stream's next bytes, its end, or its reset.
struct Delivery: Sendable {
    var stream: UInt64
    var bytes: [UInt8] = []
    var isEnd = false
    var resetCode: UInt64?
}

/// Events as text, adjacent `data` joined.
struct EventLog {
    var lines: [String] = []
    private var dataStream: UInt64?
    private var dataText = ""

    mutating func note(_ text: String) {
        endData()
        lines.append(text)
    }

    mutating func note(_ stream: UInt64, _ reset: HTTP3StreamReset) {
        note("\(stream) reset \(reset.cause) \(reset.code)\(reset.isUnprocessed ? " unprocessed" : "")")
    }

    mutating func data(_ stream: UInt64, _ bytes: RawSpan) {
        #expect(bytes.byteCount > 0)
        if dataStream != stream { endData() }
        dataStream = stream
        dataText += text(bytes)
    }

    mutating func endData() {
        guard let stream = dataStream else { return }
        lines.append("\(stream) data \(dataText.utf8.count > 40 ? "\(dataText.utf8.count) bytes" : dataText)")
        dataStream = nil
        dataText = ""
    }
}

/// A client connection and a transport around it, in memory: received bytes by stream, events as text (adjacent `data` joined, so
/// that logs don't depend on how the input was cut), and everything written, by stream.
struct ClientHarness: ~Copyable {
    static let control: UInt64 = 2, encoder: UInt64 = 6, decoder: UInt64 = 10

    var connection: HTTP3ClientConnection
    /// Whether memory is given back before every call that could need it.
    var releases = false
    private var events = EventLog()
    var log: [String] {
        get { events.lines }
        set { events.lines = newValue }
    }

    private var unread: [UInt64: [UInt8]] = [:]
    private var ended: Set<UInt64> = []
    /// Streams the transport was asked to stop: it delivers nothing more on them.
    private(set) var stopped: Set<UInt64> = []
    private(set) var sent: [UInt64: [UInt8]] = [:]
    private(set) var finished: Set<UInt64> = []
    /// What came on streams that became a WebTransport session's.
    private(set) var ofSessions: [UInt64: [UInt8]] = [:]
    private(set) var headerByteCounts: [UInt64: Int] = [:]
    private var nextRequest: UInt64 = 0

    init(options: HTTP3ClientOptions = HTTP3ClientOptions()) {
        connection = HTTP3ClientConnection(control: HTTP3StreamID(Self.control), encoder: HTTP3StreamID(Self.encoder),
                                           decoder: HTTP3StreamID(Self.decoder), options: options)
    }

    // MARK: Requests

    @discardableResult
    mutating func request(_ method: String = "GET", _ path: String = "/", fields: [(String, String)] = [], endStream: Bool = true)
        throws(HTTP3OpenStreamError) -> HTTP3StreamID {
        var store = HTTPFieldStore()
        for (name, value) in fields { try! store.append(name: Array(name.utf8).span.bytes, value: Array(value.utf8).span.bytes) }
        let isConnect = method == "CONNECT", stream = HTTP3StreamID(nextRequest)
        nextRequest += 4
        if releases { connection.releaseMemory() }
        try connection.openStream(
            stream, method: Array(method.utf8).span.bytes, scheme: Array((isConnect ? "" : "https").utf8).span.bytes,
            authority: Array("example.com".utf8).span.bytes, path: Array((isConnect ? "" : path).utf8).span.bytes, fields: store, endStream: endStream
        )
        return stream
    }

    /// Writes what waits, up to `room` bytes a segment, with `body` past `offset` for the caller's part: how much of that went.
    @discardableResult
    mutating func flush(_ body: [UInt8] = [], from offset: Int = 0, room: () -> Int = { .max }) -> Int {
        var bodyCount = 0
        while let written = write(body, from: offset + bodyCount, room: room()) {
            bodyCount += connection.didSend(written.count, on: HTTP3StreamID(written.stream))
        }
        return bodyCount
    }

    private mutating func write(_ body: [UInt8], from offset: Int, room: Int) -> (stream: UInt64, count: Int)? {
        if releases { connection.releaseMemory() }
        guard let segment = connection.nextSegment else { return nil }
        let id = segment.stream.rawValue
        #expect(!finished.contains(id), "written past its end")
        let bytes = [UInt8](copying: segment.bytes) + body[offset..<offset + segment.bodyByteCount]
        #expect(!bytes.isEmpty || segment.endsStream)
        let count = min(room, bytes.count)
        sent[id, default: []] += bytes[..<count]
        if count == bytes.count, segment.endsStream { finished.insert(id) }
        return (id, count)
    }

    mutating func removeSent() { sent = [:] }

    // MARK: Events

    mutating func receive(_ deliveries: [Delivery], cut: Int = .max, endsAlone: Bool = false) {
        for delivery in deliveries {
            var start = 0
            repeat {
                let count = min(cut, delivery.bytes.count - start)
                unread[delivery.stream, default: []] += delivery.bytes[start..<start + count]
                start += count
                if start == delivery.bytes.count, delivery.isEnd, !endsAlone || count == 0 { ended.insert(delivery.stream) }
                guard read(delivery.stream) else { return }
            } while start < delivery.bytes.count
            if delivery.isEnd, !ended.contains(delivery.stream) {
                ended.insert(delivery.stream)
                guard read(delivery.stream) else { return }
            }
            if let code = delivery.resetCode {
                unread[delivery.stream] = nil
                do {
                    let reset = try connection.didReset(HTTP3StreamID(delivery.stream), code: HTTP3ErrorCode(rawValue: code))
                    if let reset { events.note(delivery.stream, reset) }
                } catch {
                    events.note("failed \(Self.name(error))")
                    return
                }
            }
        }
    }

    /// Reads a stream, and those it unblocks, as far as they go: whether the connection does.
    private mutating func read(_ first: UInt64) -> Bool {
        var streams = [first]
        while let stream = streams.popLast() {
            guard !stopped.contains(stream) else { continue }
            let bytes = unread[stream] ?? []
            if ofSessions[stream] != nil {
                ofSessions[stream]! += bytes
                unread[stream] = nil
                continue
            }
            var start = 0
            var callCount = 0
            loop: while true {
                var consumed = 0
                callCount += 1
                guard callCount <= 2 * bytes.count + 1_000 else {
                    events.note("spins")
                    return false
                }
                if releases { connection.releaseMemory() }
                do {
                    var rest = bytes.span.bytes.extracting(droppingFirst: start)
                    let event = try connection.next(in: &rest, isFinished: ended.contains(stream), on: HTTP3StreamID(stream))
                    consumed = bytes.count - start - rest.byteCount
                    switch event {
                    case let .head(stream, status): events.note("\(stream.rawValue) \(status.code)")
                    case let .field(stream, field): events.note("\(stream.rawValue) \(text(field.name)): \(text(field.value))")
                    case let .headEnd(stream, head):
                        events.note("\(stream.rawValue) head\(head.isInterim ? " interim" : "") \(head.contentLength.map(String.init) ?? "-")")
                    case let .data(stream, bytes):
                        events.data(stream.rawValue, bytes)
                    case let .trailers(stream): events.note("\(stream.rawValue) trailers")
                    case let .end(stream): events.note("\(stream.rawValue) end")
                    case let .reset(stream, reset):
                        events.note(stream.rawValue, reset)
                        stopped.insert(stream.rawValue)
                    case let .unblocked(stream):
                        streams.append(stream.rawValue)
                    case let .stopReceiving(stream, code):
                        events.note("\(stream.rawValue) stop \(code)")
                        stopped.insert(stream.rawValue)
                    case let .webTransportStream(opened):
                        events.note("\(opened.id.rawValue) of session \(opened.session.rawValue)\(opened.stopCode.map { " stopped \($0)" } ?? "")")
                        ofSessions[stream] = Array(bytes[(start + consumed)...])
                        headerByteCounts[stream] = opened.headerByteCount
                        start = bytes.count
                        break loop
                    case let .goingAway(first): events.note("going away \(first.rawValue)")
                    case .needsMore:
                        start += consumed
                        break loop
                    }
                } catch {
                    events.note("failed \(Self.name(error))")
                    return false
                }
                start += consumed
            }
            unread[stream] = Array(bytes[start...])
        }
        return true
    }

    func unreadByteCount(_ stream: UInt64) -> Int { unread[stream]?.count ?? 0 }

    private static func name(_ error: any Error) -> String {
        if case let .connection(code)? = error as? HTTP3Error { "\(code)" } else { "?" }
    }

    mutating func endData() { events.endData() }

    // MARK: What was sent

    /// The frames written on a request stream, `body` their DATA joined.
    func sentRequest(_ stream: HTTP3StreamID) throws -> (section: [UInt8], body: [UInt8], frameCount: Int) {
        var parser = HTTP3FrameParser(streamKind: .request, role: .server)
        let bytes = sent[stream.rawValue] ?? []
        var rest = bytes.span.bytes, section: [UInt8] = [], body: [UInt8] = [], count = 0
        while rest.byteCount > 0 {
            var consumed = 0
            switch try parser.next(in: rest, consumed: &consumed) {
            case let .headers(bytes): section = [UInt8](copying: bytes)
            case let .data(bytes): body.append(copying: bytes)
            case .needsMore: Issue.record("a frame cut short")
            default: Issue.record("a frame no request has")
            }
            guard consumed > 0 else { break }
            count += 1
            rest = rest.extracting(droppingFirst: consumed)
        }
        return (section, body, count)
    }
}

/// A server's side, for scripts.
enum Server {
    static let control: UInt64 = 3, encoder: UInt64 = 7, decoder: UInt64 = 11

    static func settings(_ pairs: KeyValuePairs<UInt64, UInt64> = [:]) -> [UInt8] { h3frame(4, pairs.flatMap { varint($0.key) + varint($0.value) }) }
    static func goaway(_ first: UInt64) -> [UInt8] { h3frame(7, varint(first)) }

    /// The control stream, from its beginning.
    static func opening(_ more: [UInt8] = [], settings pairs: KeyValuePairs<UInt64, UInt64> = [:]) -> Delivery {
        Delivery(stream: control, bytes: [0] + settings(pairs) + more)
    }

    /// Fields as literals, the table unused.
    static func section(_ fields: KeyValuePairs<String, String>) -> [UInt8] {
        [0, 0] + fields.flatMap { prefixInteger($0.key.utf8.count, bits: 3, flags: 0x20) + $0.key.utf8 + prefixInteger($0.value.utf8.count, bits: 7, flags: 0) + $0.value.utf8 }
    }

    static func headers(_ fields: KeyValuePairs<String, String>) -> [UInt8] { h3frame(1, section(fields)) }
    static func data(_ text: String) -> [UInt8] { h3frame(0, Array(text.utf8)) }
}

extension [Delivery] {
    /// On stream 0, to its end.
    static func response(_ frames: [UInt8]...) -> [Delivery] { [Delivery(stream: 0, bytes: frames.flatMap(\.self), isEnd: true)] }
    /// On stream 0, with more to come.
    static func part(_ frames: [UInt8]...) -> [Delivery] { [Delivery(stream: 0, bytes: frames.flatMap(\.self))] }
}
