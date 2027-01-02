import Bytes
import BytesTesting
import BytesTestSupport
import HTTP2
import HTTPBytes
import Testing

/// Events as text, adjacent `data` joined.
struct EventLog {
    var lines: [String] = []
    private var dataStream: HTTP2StreamID?
    private var dataText = ""

    mutating func note(_ text: String) {
        endData()
        lines.append(text)
    }

    mutating func data(_ stream: HTTP2StreamID, _ bytes: RawSpan) {
        #expect(bytes.byteCount > 0)
        if dataStream != stream { endData() }
        dataStream = stream
        dataText += ClientHarness.text(bytes)
    }

    mutating func endData() {
        guard let stream = dataStream else { return }
        lines.append("\(stream.rawValue) data \(dataText.utf8.count > 40 ? "\(dataText.utf8.count) bytes" : dataText)")
        dataStream = nil
        dataText = ""
    }
}

/// A client connection and what's around it, in memory: requests by path, a receive buffer, events as text (adjacent `data`
/// joined, so that logs don't depend on how the input was cut), and everything sent.
struct ClientHarness: ~Copyable {
    var connection: HTTP2ClientConnection
    var buffer: ByteBuffer
    var events = EventLog()
    var sent: [UInt8] = []
    /// Whether replies are sent as soon as there are any.
    var sendsReplies = true
    /// Whether memory is given back before every call that could need it.
    var releases = false

    var log: [String] {
        get { events.lines }
        set { events.lines = newValue }
    }

    init(options: HTTP2ClientOptions = HTTP2ClientOptions()) {
        connection = HTTP2ClientConnection(options: options)
        buffer = ByteBuffer(capacity: 2 * connection.minimumReceiveCapacity)
    }

    @discardableResult
    mutating func request(_ method: String = "GET", _ path: String = "/", fields: [(String, String)] = [], endStream: Bool = true)
        throws(HTTP2OpenStreamError) -> HTTP2StreamID {
        var store = HTTPFieldStore()
        for (name, value) in fields { try! store.append(name: Array(name.utf8).span.bytes, value: Array(value.utf8).span.bytes) }
        let isConnect = method == "CONNECT"
        if releases { connection.releaseMemory() }
        return try connection.openStream(
            method: Array(method.utf8).span.bytes, scheme: Array((isConnect ? "" : "http").utf8).span.bytes,
            authority: Array("example.com".utf8).span.bytes, path: Array((isConnect ? "" : path).utf8).span.bytes, fields: store, endStream: endStream
        )
    }

    /// Sends what's queued, with `body` for the caller's part: how much of it went.
    @discardableResult
    mutating func flush(_ body: [UInt8] = []) -> Int {
        var count = 0, bodyCount = 0
        for index in 0..<connection.segmentCount {
            if releases { connection.releaseMemory() }
            let segment = connection.segment(at: index)
            sent.append(copying: segment.bytes)
            sent += body[bodyCount..<bodyCount + segment.bodyByteCount]
            count += segment.bytes.byteCount + segment.bodyByteCount
            bodyCount += segment.bodyByteCount
        }
        #expect(connection.didSend(count) == bodyCount)
        #expect(connection.hasOutput == false)
        return bodyCount
    }

    /// Receives `bytes` in pieces of up to `cut`, noting every event.
    mutating func receive(_ bytes: [UInt8], cut: Int = .max) {
        var start = 0
        repeat {
            let count = min(cut, bytes.count - start, buffer.availableCapacity)
            buffer.append(copying: bytes.span.bytes.extracting(start..<start + count))
            start += count
            guard readEvents() else { return }
            if sendsReplies { flush() }
        } while start < bytes.count
    }

    /// - Returns: Whether the connection goes on.
    private mutating func readEvents() -> Bool {
        while true {
            var consumed = 0, needsMore = false
            if releases { connection.releaseMemory() }
            do {
                var unread = buffer.unread
                let event = try connection.next(in: &unread)
                consumed = buffer.unreadByteCount - unread.byteCount
                switch event {
                case let .head(stream, status): events.note("\(stream.rawValue) \(status.code)")
                case let .field(stream, field): events.note("\(stream.rawValue) \(Self.text(field.name)): \(Self.text(field.value))")
                case let .headEnd(stream, head):
                    events.note("\(stream.rawValue) head\(head.isInterim ? " interim" : "") \(head.contentLength.map(String.init) ?? "-")\(head.endsStream ? " ends" : "")")
                case let .data(stream, bytes): events.data(stream, bytes)
                case let .trailers(stream): events.note("\(stream.rawValue) trailers")
                case let .end(stream): events.note("\(stream.rawValue) end")
                case let .reset(stream, reset): events.note("\(stream.rawValue) reset \(reset.cause) \(reset.code)\(reset.isUnprocessed ? " unprocessed" : "")")
                case let .goingAway(last, code, debug): events.note("going away \(last.rawValue) \(code) \(Self.text(debug))")
                case .needsMore: needsMore = true
                }
            } catch {
                events.note("failed \(error.code)")
                flush()
                return false
            }
            buffer.consume(consumed)
            if needsMore { return true }
        }
    }

    mutating func endData() { events.endData() }

    static func text(_ bytes: RawSpan) -> String { String(decoding: bytes, as: UTF8.self) }

    /// The frames sent past the preface.
    func sentFrames() throws -> [String] {
        #expect(sent.starts(with: "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8))
        return try Self.frames(Array(sent.dropFirst(24)))
    }

    static func frames(_ bytes: [UInt8]) throws -> [String] {
        var parser = HTTP2FrameParser(maximumFrameSize: 1 << 20), rest = bytes, frames: [String] = []
        while !rest.isEmpty {
            let (description, count) = try describe(&parser, rest)
            try #require(count > 0, "a frame cut short: \(rest.prefix(20))")
            frames.append(description)
            rest.removeFirst(count)
        }
        return frames
    }
}

/// A server's frames, for scripts.
enum Server {
    static let settings = frame(4, [])
    static let settingsAcknowledgment = frame(4, flags: 1, [])
    /// The usual start.
    static let preface = settings + settingsAcknowledgment

    static func setting(_ id: UInt8, _ value: UInt32) -> [UInt8] { [0, id] + word(value) }
    static func word(_ value: UInt32) -> [UInt8] { big(value, 4) }
    static func literal(_ name: String, _ value: String) -> [UInt8] {
        [0x00, UInt8(name.utf8.count)] + Array(name.utf8) + [UInt8(value.utf8.count)] + Array(value.utf8)
    }

    /// Fields as HPACK literals, never indexed: blocks that don't depend on one another.
    static func block(_ fields: KeyValuePairs<String, String>) -> [UInt8] { fields.flatMap { literal($0.key, $0.value) } }

    static func headers(_ stream: UInt32, end: Bool = false, _ fields: KeyValuePairs<String, String>) -> [UInt8] {
        frame(1, flags: 4 | (end ? 1 : 0), stream: stream, block(fields))
    }

    static func headers(end: Bool = false, _ fields: KeyValuePairs<String, String>) -> [UInt8] { headers(1, end: end, fields) }

    static func data(_ stream: UInt32, end: Bool = false, _ text: String) -> [UInt8] { frame(0, flags: end ? 1 : 0, stream: stream, Array(text.utf8)) }
    static func data(end: Bool = false, _ text: String) -> [UInt8] { data(1, end: end, text) }
    /// On stream 1.
    static func padded(_ text: String, padding: Int) -> [UInt8] {
        frame(0, flags: 8, stream: 1, [UInt8(padding)] + Array(text.utf8) + [UInt8](repeating: 0, count: padding))
    }

    static func reset(_ stream: UInt32, _ code: UInt32) -> [UInt8] { frame(3, stream: stream, word(code)) }
    static func windowUpdate(_ stream: UInt32, _ increment: UInt32) -> [UInt8] { frame(8, stream: stream, word(increment)) }
    static func goaway(_ last: UInt32, _ code: UInt32, _ debug: String = "") -> [UInt8] { frame(7, word(last) + word(code) + Array(debug.utf8)) }
    static let ping = frame(6, [1, 2, 3, 4, 5, 6, 7, 8])
}

@Suite struct ClientConnectionTests {
    // MARK: - The opening

    @Test func firstRequestGoesWithThePreface() throws {
        var harness = ClientHarness()
        try harness.request("GET", "/a?b", fields: [("X-Thing", "1"), ("Connection", "close"), ("te", "trailers")])
        #expect(harness.connection.segmentCount == 1)
        harness.flush()
        let frames = try harness.sentFrames()
        #expect(frames.count == 3)
        #expect(frames[0] == "SETTINGS false 2=0,4=\(32 << 20),6=\(300 << 10)")
        #expect(frames[1] == "WINDOW_UPDATE 0 \((64 << 20) - 65_535)")
        #expect(frames[2].hasPrefix("HEADERS 1 ") && frames[2].hasSuffix(" true true -"))
        // The block: pseudo-header fields first, names lowercase, nothing connection-specific.
        var decoder = HPACKDecoder(), store = HTTPFieldStore()
        let start = 24 + 9 + 18 + 13 + 9
        try decoder.decode(Array(harness.sent[start...]).span.bytes, into: &store)
        let fields = (0..<store.count).map { "\(ClientHarness.text(store.field(at: $0).name)): \(ClientHarness.text(store.field(at: $0).value))" }
        #expect(fields == [":method: GET", ":scheme: http", ":authority: example.com", ":path: /a?b", "x-thing: 1", "te: trailers"])
    }

    /// A request from strings is the one from their bytes.
    @Test func requestFromStrings() throws {
        var harness = ClientHarness(), other = ClientHarness(), fields = HTTPFieldStore()
        try fields.append(name: "accept", value: "*/*")
        let stream = try harness.connection.openStream(method: "GET", scheme: "http", authority: "example.com", path: "/a", fields: fields, endStream: true)
        #expect(try other.request("GET", "/a", fields: [("accept", "*/*")]) == stream)
        harness.flush()
        other.flush()
        #expect(harness.sent == other.sent)
        #expect(throws: HTTP2OpenStreamError.invalidRequest) {
            _ = try harness.connection.openStream(method: "GET", scheme: "http", authority: "example.com", path: "", fields: fields, endStream: true)
        }
    }

    @Test func settingsThatDifferFromTheDefaultsAreSent() throws {
        var options = HTTP2ClientOptions()
        options.headerTableSize = 0
        options.maximumFrameSize = 1 << 20
        options.connectionWindowSize = 65_535
        var harness = ClientHarness(options: options)
        harness.flush()
        #expect(try harness.sentFrames() == ["SETTINGS false 2=0,4=\(32 << 20),6=\(300 << 10),1=0,5=\(1 << 20)"])
    }

    /// A request with credentials is cleared once it's sent, and any other stays until something else takes its place.
    @Test(arguments: [true, false]) func sentCredentials(areFlagged: Bool) throws {
        var harness = ClientHarness(), fields = HTTPFieldStore()
        try fields.append(.authorization, value: Array("Bearer secret".utf8).span.bytes, flags: areFlagged ? HTTPFieldStore.neverIndexed : 0)
        _ = try harness.connection.openStream(
            method: Array("GET".utf8).span.bytes, scheme: Array("http".utf8).span.bytes, authority: Array("h".utf8).span.bytes,
            path: Array("/".utf8).span.bytes, fields: fields, endStream: true
        )
        // (An address that outlives its span: the connection keeps its memory.)
        let secret = harness.connection.segment(at: 0).bytes.withUnsafeBytes { $0 }
        #expect(secret.count > 10 && secret.contains { $0 != 0 })
        harness.connection.didSend(secret.count)
        #expect(secret.allSatisfy { $0 == 0 } == areFlagged)
    }

    // MARK: - Exchanges, however they arrive

    struct Exchange: Sendable, CustomTestStringConvertible {
        let name: String
        var requests = ["GET"]
        let input: [UInt8]
        let log: [String]
        var replies: [String] = []
        var testDescription: String { name }
    }

    static let exchanges: [Exchange] = [
        Exchange(name: "a response", input: Server.headers([":status": "200", "content-length": "5", "x": "y"]) + Server.data(end: true, "hello"),
                 log: ["1 200", "1 content-length: 5", "1 x: y", "1 head 5", "1 data hello", "1 end"]),
        Exchange(name: "no body", input: Server.headers(end: true, [":status": "404"]), log: ["1 404", "1 head - ends", "1 end"]),
        Exchange(name: "HEAD", requests: ["HEAD"], input: Server.headers(end: true, [":status": "200", "content-length": "5"]),
                 log: ["1 200", "1 content-length: 5", "1 head 0 ends", "1 end"]),
        Exchange(name: "304 with a length, ended by empty data", input: Server.headers([":status": "304", "content-length": "5"]) + Server.data(end: true, ""),
                 log: ["1 304", "1 content-length: 5", "1 head 0", "1 end"]),
        Exchange(name: "CONNECT ignores content-length", requests: ["CONNECT"],
                 input: Server.headers([":status": "200", "content-length": "1"]) + Server.data(end: true, "tunnel"),
                 log: ["1 200", "1 content-length: 1", "1 head -", "1 data tunnel", "1 end"]),
        Exchange(name: "CONNECT takes any success", requests: ["CONNECT"], input: Server.headers([":status": "204"]) + Server.data(end: true, "tunnel"),
                 log: ["1 204", "1 head -", "1 data tunnel", "1 end"]),
        Exchange(name: "interim, padding, trailers",
                 input: Server.headers([":status": "103", "link": "a"]) + Server.headers([":status": "100"]) + Server.headers([":status": "200"])
                     + Server.padded("hel", padding: 3) + Server.padded("", padding: 0) + Server.padded("lo", padding: 255) + Server.headers(end: true, ["checksum": "1"]),
                 log: ["1 103", "1 link: a", "1 head interim -", "1 100", "1 head interim -", "1 200", "1 head -", "1 data hello", "1 trailers",
                       "1 checksum: 1", "1 end"]),
        Exchange(name: "two streams interleaved", requests: ["GET", "GET"],
                 input: Server.headers(3, [":status": "200"]) + Server.data(3, "b") + Server.headers(1, [":status": "201"]) + Server.data(1, "a")
                     + Server.data(3, end: true, "bb") + Server.data(1, end: true, "aa"),
                 log: ["3 200", "3 head -", "3 data b", "1 201", "1 head -", "1 data a", "3 data bb", "3 end", "1 data aa", "1 end"]),
        Exchange(name: "a block over CONTINUATION, one empty",
                 input: {
                     let block = Server.block([":status": "200", "a": "bcd"])
                     return frame(1, flags: 1, stream: 1, Array(block[..<3])) + frame(9, stream: 1, []) + frame(9, stream: 1, Array(block[3..<12]))
                         + frame(9, flags: 4, stream: 1, Array(block[12...]))
                 }(), log: ["1 200", "1 a: bcd", "1 head - ends", "1 end"]),
        Exchange(name: "frames between", input: Server.ping + frame(0xBB, flags: 0xFF, stream: 7, [1, 2]) + frame(2, stream: 9, [0, 0, 0, 3, 1])
            + Server.headers([":status": "200"]) + frame(4, [0, 0x99, 0, 0, 0, 1]) + Server.windowUpdate(0, 5) + Server.windowUpdate(1, 5)
            + frame(6, flags: 1, [0, 0, 0, 0, 0, 0, 0, 0]) + Server.data(end: true, "x"),
            log: ["1 200", "1 head -", "1 data x", "1 end"], replies: ["PING true 102030405060708", "SETTINGS true "]),
        Exchange(name: "GOAWAY refuses the streams after its last", requests: ["GET", "GET", "GET"],
                 input: Server.goaway(0x7FFF_FFFF, 0, "soon") + Server.goaway(1, 0, "now") + Server.headers(end: true, [":status": "200"]),
                 log: ["going away 2147483647 NO_ERROR soon", "going away 1 NO_ERROR now", "3 reset goingAway REFUSED_STREAM unprocessed",
                       "5 reset goingAway REFUSED_STREAM unprocessed", "1 200", "1 head - ends", "1 end"]),
        Exchange(name: "resets", requests: ["GET", "GET"],
                 input: Server.reset(1, 7) + Server.headers(3, [":status": "200"]) + Server.data(3, "a") + Server.reset(3, 2),
                 log: ["1 reset peer REFUSED_STREAM unprocessed", "3 200", "3 head -", "3 data a", "3 reset peer INTERNAL_ERROR"]),
        Exchange(name: "a malformed response, its rest ignored, then another", requests: ["GET", "GET"],
                 input: Server.headers([":status": "200", "Upper": "1", "z": "1"]) + Server.data("ignored") + Server.headers(end: true, ["t": "1"])
                     + Server.headers(3, end: true, [":status": "200"]),
                 log: ["1 200", "1 reset malformedFields(HTTPBytes.HTTPFieldSectionError.invalidName) PROTOCOL_ERROR", "3 200", "3 head - ends", "3 end"],
                 replies: ["RST_STREAM 1 PROTOCOL_ERROR"]),
        Exchange(name: "a connection error", input: Server.headers([":status": "200"]) + Server.data("abc") + frame(6, [1]),
                 log: ["1 200", "1 head -", "1 data abc", "failed FRAME_SIZE_ERROR"], replies: ["GOAWAY 0 FRAME_SIZE_ERROR 0"]),
    ]

    static func run(_ exchange: Exchange, cut: Int, releases: Bool = false) throws -> (log: [String], sent: [String]) {
        var harness = ClientHarness()
        harness.releases = releases
        for method in exchange.requests { try harness.request(method) }
        harness.flush()
        harness.sent.removeAll()
        harness.receive(Server.preface, cut: cut)
        harness.receive(exchange.input, cut: cut)
        harness.endData()
        return try (harness.log, ClientHarness.frames(harness.sent))
    }

    @Test(arguments: exchanges) func exchange(_ exchange: Exchange) throws {
        for cut in [Int.max] + Array(1...20) {
            let (log, sent) = try Self.run(exchange, cut: cut)
            #expect(log == exchange.log, "cut every \(cut)")
            #expect(sent == ["SETTINGS true "] + exchange.replies, "cut every \(cut)")
        }
        // In two pieces, at every byte.
        for cut in 1..<exchange.input.count {
            var harness = ClientHarness()
            for method in exchange.requests { try harness.request(method) }
            harness.receive(Server.preface + exchange.input[..<cut])
            if harness.connection.failure == nil { harness.receive(Array(exchange.input[cut...])) }
            harness.endData()
            #expect(harness.log == exchange.log, "cut at \(cut)")
        }
    }

    /// Memory that's given back between any two events changes none of them.
    @Test(arguments: exchanges) func releasingMemory(_ exchange: Exchange) throws {
        for cut in [Int.max, 1, 7, 100] {
            let (log, sent) = try Self.run(exchange, cut: cut, releases: true)
            #expect(log == exchange.log && sent == ["SETTINGS true "] + exchange.replies, "cut every \(cut)")
        }
    }

    /// Bursts of requests with long heads, both ways, some in two frames and with strings that are compressed: each gets its own, whatever is given back meanwhile.
    @Test(arguments: [Int.max, 1_000]) func releasingMemoryAfterBursts(cut: Int) throws {
        var harness = ClientHarness(), open: [UInt32] = []
        harness.releases = true
        harness.receive(Server.preface)
        let long = String(repeating: "v", count: 6_000)
        for round in 0..<3 {
            for _ in 0..<20 { try open.append(harness.request(fields: [("x-long", long), ("x-token", "\(round)")]).rawValue) }
            harness.flush()
            harness.log = []
            // (One of each burst stays, to the last round.)
            let ending = open.suffix(from: round == 2 ? 0 : round + 1)
            open = round == 2 ? [] : Array(open[...round])
            for (index, id) in ending.enumerated() {
                // `x-id`, and `www.example.com` compressed (RFC 7541, C.4.1).
                let block = [0x88] + Server.literal("x-id", "\(id)") + [0, 6] + Array("x-host".utf8) + [0x8C, 0xF1, 0xE3, 0xC2, 0xE5, 0xF2, 0x3A, 0x6B, 0xA0, 0xAB, 0x90, 0xF4, 0xFF]
                let rest = Server.literal("x-long", String(repeating: "w", count: 120)) + (0..<50).flatMap { Server.literal("x-\($0)", String(repeating: "w", count: 120)) }
                if index % 2 == 0 {
                    harness.receive(frame(1, stream: id, block) + frame(9, flags: 4, stream: id, rest), cut: cut)
                } else { harness.receive(frame(1, flags: 4, stream: id, block + rest), cut: cut) }
                harness.receive(Server.data(id, end: true, "\(id)"), cut: cut)
            }
            harness.endData()
            for id in ending {
                #expect(["x-id: \(id)", "x-host: www.example.com", "x-49: " + String(repeating: "w", count: 120), "data \(id)", "end"].allSatisfy { harness.log.contains("\(id) \($0)") })
            }
            #expect(harness.connection.streamCount == open.count && harness.connection.failure == nil)
        }
    }

    /// Whole frames of many streams, in turn, backwards, and in no order, some of the streams ended on the way: each gets its own.
    @Test(arguments: 0..<4) func streamsTakingTurns(seed: UInt64) throws {
        var harness = ClientHarness(), random = SplitMix64(seed: seed)
        harness.receive(Server.preface)
        var open: [UInt32] = [], texts: [UInt32: String] = [:], order: [UInt32] = []
        for index in 0..<9 {
            try harness.request("GET", "/\(index)")
            let id = UInt32(2 * index + 1)
            open.append(id)
            harness.receive(Server.headers(id, [":status": "200"]))
        }
        harness.log = []
        for round in 0..<40 {
            order = switch seed {
            case 0: open
            case 1: open.reversed()
            default: open.shuffled(using: &random)
            }
            for id in order {
                texts[id, default: ""] += "\(id)-\(round),"
                harness.receive(Server.data(id, "\(id)-\(round),"))
            }
            if round % 5 == 4, let id = open.randomElement(using: &random) {
                open.removeAll { $0 == id }
                harness.receive(Server.data(id, end: true, ""))
            }
        }
        harness.endData()
        for (id, text) in texts {
            let data = "\(id) data "
            #expect(harness.log.filter { $0.hasPrefix(data) }.map { $0.dropFirst(data.count) }.joined() == text)
        }
        #expect(harness.log.count { $0.hasSuffix(" end") } == 8 && harness.connection.streamCount == 1)
    }

    // MARK: - Rules

    struct Violation: Sendable, CustomTestStringConvertible {
        let rule: String
        let input: [UInt8]
        /// The last event.
        let result: String
        var testDescription: String { rule }

        init(_ rule: String, _ input: [UInt8], _ result: String) {
            self.rule = rule
            self.input = input
            self.result = result
        }
    }

    static let ok = Server.headers([":status": "200"])
    static let malformed = "1 reset malformedMessage PROTOCOL_ERROR"
    static func malformed(_ error: HTTP2FieldError) -> String { "1 reset \(HTTP2StreamReset.Cause.malformedFields(error)) PROTOCOL_ERROR" }

    /// Each with streams 1 (GET) and 3 open, after the server's preface.
    static let violations: [Violation] = [
        // Connection errors (§5.1, §6).
        Violation("a frame past the maximum size", [0, 0x40, 1, 0, 0, 0, 0, 0, 1], "failed FRAME_SIZE_ERROR"),
        Violation("a control frame past the maximum size", [0, 0x40, 1, 6, 0, 0, 0, 0, 0], "failed FRAME_SIZE_ERROR"),
        Violation("DATA on stream 0", Server.data(0, "a"), "failed PROTOCOL_ERROR"),
        Violation("DATA on an idle stream", Server.data(5, "a"), "failed PROTOCOL_ERROR"),
        Violation("DATA on a server's stream", Server.data(2, "a"), "failed PROTOCOL_ERROR"),
        Violation("DATA padded past its end", ok + frame(0, flags: 8, stream: 1, [5, 1, 2, 3, 4]), "failed PROTOCOL_ERROR"),
        Violation("DATA padded, without a length", ok + frame(0, flags: 8, stream: 1, []), "failed FRAME_SIZE_ERROR"),
        Violation("HEADERS on an idle stream", Server.headers(5, [":status": "200"]), "failed PROTOCOL_ERROR"),
        Violation("HEADERS on a server's stream", Server.headers(2, [":status": "200"]), "failed PROTOCOL_ERROR"),
        Violation("HEADERS after the stream closed", Server.headers(end: true, [":status": "200"]) + ok, "failed STREAM_CLOSED"),
        Violation("DATA after the stream closed", Server.headers(end: true, [":status": "200"]) + Server.data("a"), "failed STREAM_CLOSED"),
        Violation("DATA after the server's reset", Server.reset(1, 8) + Server.data("a"), "failed STREAM_CLOSED"),
        Violation("RST_STREAM on an idle stream", Server.reset(5, 8), "failed PROTOCOL_ERROR"),
        Violation("RST_STREAM of another size", frame(3, stream: 1, [0, 0, 0]), "failed FRAME_SIZE_ERROR"),
        Violation("WINDOW_UPDATE on an idle stream", Server.windowUpdate(5, 1), "failed PROTOCOL_ERROR"),
        Violation("WINDOW_UPDATE of 0 for the connection", Server.windowUpdate(0, 0), "failed PROTOCOL_ERROR"),
        Violation("the connection's window past 2³¹ − 1", Server.windowUpdate(0, 0x7FFF_FFFF), "failed FLOW_CONTROL_ERROR"),
        Violation("a stream's window past 2³¹ − 1 by SETTINGS", Server.windowUpdate(1, 100_000) + frame(4, Server.setting(4, 0x7FFF_FFFF)),
                  "failed FLOW_CONTROL_ERROR"),
        Violation("another frame in a field block", frame(1, stream: 1, []) + Server.ping, "failed PROTOCOL_ERROR"),
        Violation("DATA in a field block", frame(1, stream: 1, []) + Server.data("a"), "failed PROTOCOL_ERROR"),
        Violation("CONTINUATION of another stream", frame(1, stream: 1, []) + frame(9, flags: 4, stream: 3, []), "failed PROTOCOL_ERROR"),
        Violation("CONTINUATION of nothing", ok + frame(9, flags: 4, stream: 1, []), "failed PROTOCOL_ERROR"),
        Violation("PUSH_PROMISE", frame(5, flags: 4, stream: 1, [0, 0, 0, 2]), "failed PROTOCOL_ERROR"),
        Violation("PRIORITY_UPDATE from a server", frame(0x10, [0, 0, 0, 1, 0x75]), "failed PROTOCOL_ERROR"),
        Violation("PING on a stream", frame(6, stream: 1, [0, 0, 0, 0, 0, 0, 0, 0]), "failed PROTOCOL_ERROR"),
        Violation("SETTINGS on a stream", frame(4, stream: 1, []), "failed PROTOCOL_ERROR"),
        Violation("SETTINGS of half an entry", frame(4, [0, 4, 0]), "failed FRAME_SIZE_ERROR"),
        Violation("an acknowledgment with settings", frame(4, flags: 1, Server.setting(4, 1)), "failed FRAME_SIZE_ERROR"),
        Violation("a second acknowledgment", Server.settingsAcknowledgment, "failed PROTOCOL_ERROR"),
        Violation("ENABLE_PUSH from a server", frame(4, Server.setting(2, 1)), "failed PROTOCOL_ERROR"),
        Violation("an initial window past 2³¹ − 1", frame(4, Server.setting(4, 0x8000_0000)), "failed FLOW_CONTROL_ERROR"),
        Violation("a maximum frame size under 2¹⁴", frame(4, Server.setting(5, 16_383)), "failed PROTOCOL_ERROR"),
        Violation("extended CONNECT taken back", frame(4, Server.setting(8, 1)) + frame(4, Server.setting(8, 0)), "failed PROTOCOL_ERROR"),
        Violation("GOAWAY on a stream", frame(7, stream: 1, [0, 0, 0, 0, 0, 0, 0, 0]), "failed PROTOCOL_ERROR"),
        Violation("GOAWAY with a larger last stream", Server.goaway(1, 0) + Server.goaway(3, 0), "failed PROTOCOL_ERROR"),
        Violation("GOAWAY naming a server's stream", Server.goaway(2, 0), "failed PROTOCOL_ERROR"),
        Violation("a field block that isn't HPACK", frame(1, flags: 5, stream: 1, [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]), "failed COMPRESSION_ERROR"),
        Violation("one cut short", frame(1, flags: 5, stream: 1, [0x88, 0x40]), "failed COMPRESSION_ERROR"),
        Violation("one that isn't, on a stream given up", Server.data("a") + frame(1, flags: 5, stream: 1, [0x80]), "failed COMPRESSION_ERROR"),
        // Stream errors.
        Violation("WINDOW_UPDATE of 0", Server.windowUpdate(1, 0), "1 reset frame PROTOCOL_ERROR"),
        Violation("a stream's window past 2³¹ − 1", Server.windowUpdate(1, 0x7FFF_FFFF), "1 reset frame FLOW_CONTROL_ERROR"),
        Violation("PRIORITY of another size", frame(2, stream: 1, [0, 0]), "1 reset frame FRAME_SIZE_ERROR"),
        Violation("a stream that depends on itself", frame(1, flags: 0x24, stream: 1, [0, 0, 0, 1, 0, 0x88]), "1 reset frame PROTOCOL_ERROR"),
        Violation("DATA before the head", Server.data("a"), malformed),
        Violation("DATA after an interim head", Server.headers([":status": "100"]) + Server.data("a"), malformed),
        Violation("an interim head that ends the stream", Server.headers(end: true, [":status": "100"]), malformed),
        Violation("101", Server.headers([":status": "101"]), malformed),
        Violation("trailers that don't end the stream", ok + Server.headers(["a": "b"]), malformed),
        Violation("trailers with a pseudo-header field", ok + Server.headers(end: true, [":status": "200"]), malformed(.invalidPseudoHeader)),
        Violation("no :status", Server.headers(["a": "b"]), malformed(.missingPseudoHeader)),
        Violation("an empty block", Server.headers([:]), malformed(.missingPseudoHeader)),
        Violation(":status after a field", Server.headers(["a": "b", ":status": "200"]), malformed(.missingPseudoHeader)),
        Violation("two :status", Server.headers([":status": "200", ":status": "200"]), malformed(.duplicatePseudoHeader)),
        Violation("a :status of 2 digits", Server.headers([":status": "20"]), malformed(.invalidPseudoHeaderValue)),
        Violation("a request's pseudo-header field", Server.headers([":status": "200", ":path": "/"]), malformed(.invalidPseudoHeader)),
        Violation("an unknown pseudo-header field", Server.headers([":status": "200", ":a": "/"]), malformed(.invalidPseudoHeader)),
        Violation("a capital in a name", Server.headers([":status": "200", "aB": "1"]), malformed(.invalidName)),
        Violation("a space in a name", Server.headers([":status": "200", "a b": "1"]), malformed(.invalidName)),
        Violation("an empty name", Server.headers([":status": "200", "": "1"]), malformed(.invalidName)),
        Violation("a line end in a value", Server.headers([":status": "200", "a": "1\r\nb: 2"]), malformed(.invalidValue)),
        Violation("a space before a value", Server.headers([":status": "200", "a": " 1"]), malformed(.invalidValue)),
        Violation("connection", Server.headers([":status": "200", "connection": "close"]), malformed(.connectionSpecificField)),
        Violation("transfer-encoding", Server.headers([":status": "200", "transfer-encoding": "chunked"]), malformed(.connectionSpecificField)),
        Violation("keep-alive in trailers", ok + Server.headers(end: true, ["keep-alive": "1"]), malformed(.connectionSpecificField)),
        Violation("content-length that isn't a number", Server.headers([":status": "200", "content-length": "1x"]), malformed),
        Violation("content-length twice", Server.headers([":status": "200", "content-length": "1", "content-length": "2"]), malformed),
        Violation("more than content-length", Server.headers([":status": "200", "content-length": "1"]) + Server.data("ab"),
                  "1 reset contentLengthMismatch PROTOCOL_ERROR"),
        Violation("less than content-length", Server.headers([":status": "200", "content-length": "3"]) + Server.data(end: true, "ab"),
                  "1 reset contentLengthMismatch PROTOCOL_ERROR"),
        Violation("none of content-length", Server.headers(end: true, [":status": "200", "content-length": "3"]), "1 reset contentLengthMismatch PROTOCOL_ERROR"),
        Violation("less than content-length, with trailers", Server.headers([":status": "200", "content-length": "3"]) + Server.headers(end: true, ["a": "b"]),
                  "1 reset contentLengthMismatch PROTOCOL_ERROR"),
        Violation("a body with 204", Server.headers([":status": "204"]) + Server.data("a"), "1 reset contentLengthMismatch PROTOCOL_ERROR"),
        // Allowed (§5.1, §5.5, §6.9).
        Violation("RST_STREAM and WINDOW_UPDATE after the stream closed",
                  Server.headers(end: true, [":status": "200"]) + Server.reset(1, 0) + Server.windowUpdate(1, 9) + Server.windowUpdate(1, 0), "1 end"),
        Violation("content-length twice alike", Server.headers(end: true, [":status": "200", "content-length": "0", "content-length": "0, 0"]), "1 end"),
    ]

    @Test(arguments: violations) func rule(_ violation: Violation) throws {
        for cut in [Int.max, 1, 7] {
            var harness = ClientHarness()
            try harness.request()
            try harness.request()
            harness.flush()
            harness.receive(Server.preface, cut: cut)
            harness.sent.removeAll()
            harness.receive(violation.input, cut: cut)
            harness.endData()
            #expect(harness.log.last == violation.result, "cut every \(cut)")
            let sent = try ClientHarness.frames(harness.sent).last ?? ""
            if violation.result.hasPrefix("failed ") {
                #expect(sent == "GOAWAY 0 \(violation.result.dropFirst(7)) 0")
                // For good.
                #expect(throws: HTTP2OpenStreamError.connectionClosing) { try harness.request() }
                #expect(harness.connection.sendData(byteCount: 1, endStream: false, on: HTTP2StreamID(3)) == nil)
                harness.log.removeAll()
                harness.receive(Server.ping)
                #expect(harness.log == [violation.result])
            } else if violation.result.contains("reset") {
                #expect(sent.hasPrefix("RST_STREAM 1 "))
                // The other stream goes on, HPACK's table in step.
                harness.log.removeAll()
                harness.receive(Server.headers(3, end: true, [":status": "200"]), cut: cut)
                #expect(harness.log == ["3 200", "3 head - ends", "3 end"])
            }
        }
    }

    /// The server's first frame is SETTINGS, whatever else comes (an HTTP/1 answer, most likely).
    @Test func firstFrameIsSettings() throws {
        for input in [Server.ping, Server.settingsAcknowledgment, Array("HTTP/1.1 400 Bad Request\r\n\r\n".utf8), Server.headers([":status": "200"])] {
            var harness = ClientHarness()
            try harness.request()
            harness.receive(input, cut: 3)
            #expect(harness.log == ["failed PROTOCOL_ERROR"])
        }
    }

    // MARK: - Streams given up

    @Test func framesAfterCancellingAreIgnoredUpToTheWindow() throws {
        var options = HTTP2ClientOptions()
        options.streamWindowSize = 100
        var harness = ClientHarness(options: options)
        let first = try harness.request()
        try harness.request()
        harness.receive(Server.preface + Self.ok + Server.data("abc"))
        harness.connection.cancel(first)
        harness.connection.cancel(first) // nothing more
        #expect(harness.connection.streamCount == 1)
        harness.endData()
        harness.log.removeAll()
        harness.receive(Server.data(String(repeating: "x", count: 97)) + Server.headers(end: true, ["a": "b"]) + Server.reset(1, 0) + Server.windowUpdate(1, 5))
        harness.receive(Server.headers(3, end: true, [":status": "200"]))
        harness.endData()
        #expect(harness.log == ["3 200", "3 head - ends", "3 end"])
        #expect(try harness.sentFrames().filter { $0.hasPrefix("RST_STREAM") } == ["RST_STREAM 1 CANCEL"])
        harness.receive(Server.data("y"))
        #expect(harness.log.last == "failed FLOW_CONTROL_ERROR")
    }

    /// More streams given up than are remembered: the oldest get the benefit of the doubt.
    @Test func oldStreamsGivenUp() throws {
        var harness = ClientHarness()
        for _ in 0..<40 { try harness.connection.cancel(harness.request()) }
        harness.receive(Server.preface + Server.data(1, "a") + Server.data(79, "a") + Server.headers(3, [":status": "200"]))
        harness.endData()
        #expect(harness.log == [])
        #expect(harness.connection.streamCount == 0)
    }

    /// Between any two events of a response, cancelling its stream ends it, and the next one is read as if nothing happened.
    @Test func cancellingBetweenEvents() throws {
        let block = Server.block([":status": "200", "a": "b", "content-length": "6"])
        let input = Server.preface + frame(1, stream: 1, Array(block[..<9])) + frame(9, flags: 4, stream: 1, Array(block[9...]))
            + Server.padded("abc", padding: 4) + Server.data("def") + Server.headers(end: true, ["t": "1"]) + Server.headers(3, end: true, [":status": "200"])
        for stop in 0..<9 {
            var harness = ClientHarness()
            let first = try harness.request()
            try harness.request()
            var count = 0, ended = false
            harness.buffer.append(copying: input.span.bytes)
            loop: while true {
                if count == stop { harness.connection.cancel(first) }
                count += 1
                var consumed = 0
                switch try harness.connection.next(in: harness.buffer.unread, consumed: &consumed) {
                case .needsMore:
                    #expect(count > stop, "fewer events than places to stop")
                    break loop
                case let .end(stream): ended = ended || stream.rawValue == 3
                case let .data(stream, _): #expect(stream == first && count <= stop)
                default: break
                }
                harness.buffer.consume(consumed)
            }
            #expect(ended && harness.connection.streamCount == 0, "stopped at \(stop)")
        }
    }

    // MARK: - Opening streams

    @Test func streamsPastTheServersLimit() throws {
        var harness = ClientHarness()
        try harness.request()
        harness.receive(frame(4, Server.setting(3, 1)))
        #expect(!harness.connection.canOpenStream && !harness.connection.isClosingOrFailed)
        #expect(throws: HTTP2OpenStreamError.tooManyStreams) { try harness.request() }
        harness.receive(Server.headers(end: true, [":status": "200"]))
        let next = try harness.request()
        #expect(next == HTTP2StreamID(3))
    }

    @Test func noStreamsAfterGoaway() throws {
        var harness = ClientHarness()
        try harness.request()
        harness.receive(Server.settings + Server.goaway(1, 0))
        #expect(throws: HTTP2OpenStreamError.connectionClosing) { try harness.request() }
        harness.receive(Server.headers(end: true, [":status": "200"]))
        #expect(harness.log.last == "1 end")

        var closed = ClientHarness()
        closed.connection.close()
        #expect(throws: HTTP2OpenStreamError.connectionClosing) { try closed.request() }
        closed.flush()
        #expect(try closed.sentFrames().last == "GOAWAY 0 NO_ERROR 0")
    }

    @Test func requestsThatCannotBeSent() {
        func open(_ method: String = "GET", _ scheme: String = "http", _ authority: String = "a", _ path: String = "/") -> HTTP2OpenStreamError? {
            var connection = HTTP2ClientConnection()
            let before = connection.segment(at: 0).bytes.byteCount
            do throws(HTTP2OpenStreamError) {
                _ = try connection.openStream(method: Array(method.utf8).span.bytes, scheme: Array(scheme.utf8).span.bytes,
                                              authority: Array(authority.utf8).span.bytes, path: Array(path.utf8).span.bytes, fields: HTTPFieldStore(), endStream: true)
                return nil
            } catch {
                #expect(connection.segment(at: 0).bytes.byteCount == before && connection.streamCount == 0)
                return error
            }
        }
        for error in [open(""), open("G T"), open("GET", ""), open("GET", "http", "a", ""), open("GET", "http", "a", "a"), open("GET", "http", "a", "/a b"),
                      open("GET", "http", "a", "/\r\nx"), open("GET", "http", "u@a"), open("GET", "http", "a\n"), open("GET", "http", "a", "*"),
                      open("CONNECT"), open("CONNECT", "", "", ""), open("CONNECT", "", "a", "/")] {
            #expect(error == .invalidRequest)
        }
        #expect(open("OPTIONS", "http", "a", "*") == nil)
        #expect(open("CONNECT", "", "a:1", "") == nil)
        #expect(open("GET", "http", "") == nil)
        #expect(open("AVERYLONGMETHODINDEED") == nil)
        var harness = ClientHarness()
        #expect(throws: HTTP2OpenStreamError.invalidField(at: 1)) { try harness.request(fields: [("a", "b"), ("Host", "c")]) }
    }

    /// Exactly what RFC 9113 §6.5.2 counts: one byte past the server's limit is refused, and nothing about the connection changed.
    @Test func headerListsPastTheServersLimit() throws {
        // `:method GET`, `:scheme http`, `:authority example.com`, `:path /`: 10 + 11 + 21 + 6, and `a: b`; 32 each.
        let settings = frame(4, Server.setting(6, 48 + 128 + 34))
        var harness = ClientHarness()
        harness.receive(settings)
        harness.flush()
        #expect(throws: HTTP2OpenStreamError.headerListTooLarge) { try harness.request(fields: [("a", "bc")]) }
        #expect(harness.connection.streamCount == 0 && !harness.connection.hasOutput)
        #expect(try harness.request(fields: [("a", "b")]) == HTTP2StreamID(1))
        // CONNECT has neither scheme nor path: 14 + 21 and 64.
        var tunnel = ClientHarness()
        tunnel.receive(frame(4, Server.setting(6, 98)))
        #expect(throws: HTTP2OpenStreamError.headerListTooLarge) { try tunnel.request("CONNECT") }
        tunnel.receive(frame(4, Server.setting(6, 99)))
        #expect(throws: Never.self) { try tunnel.request("CONNECT") }

        var options = HTTP2ClientOptions()
        options.checksServerHeaderListSize = false
        var unchecked = ClientHarness(options: options)
        unchecked.receive(settings)
        #expect(throws: Never.self) { try unchecked.request(fields: [("a", "bc")]) }
    }

    /// Blocks longer than the server's frame size, of characters Huffman's code makes longer.
    @Test(arguments: [0, 16_330, 16_384, 40_000, 70_000]) func longRequestHeads(byteCount: Int) throws {
        var harness = ClientHarness()
        let value = String(repeating: "\\{~^", count: byteCount / 4)
        try harness.request("GET", "/", fields: (0..<3).map { ("x-\($0)", value + "\($0)") })
        harness.flush()
        // Joined and decoded as a server would.
        var parser = HTTP2FrameParser(), block = HTTP2FieldBlockBuffer(), rest = Array(harness.sent.dropFirst(24)), ended = false
        while !rest.isEmpty {
            var consumed = 0
            switch try parser.next(in: rest.span.bytes, consumed: &consumed) {
            case let .headers(_, fragment, endStream, endHeaders, _):
                #expect(endStream)
                try block.append(fragment)
                ended = endHeaders
            case let .continuation(_, fragment, endHeaders):
                #expect(!ended && fragment.byteCount > 0)
                try block.append(fragment)
                ended = endHeaders
            default: break
            }
            rest.removeFirst(consumed)
        }
        #expect(ended)
        var decoder = HPACKDecoder(maximumHeaderListSize: 1 << 20), store = HTTPFieldStore()
        try decoder.decode(block.block, into: &store)
        #expect(store.count == 7)
        #expect(ClientHarness.text(store.field(at: 6).value) == value + "2")
        let fragmentCount = block.count, blockByteCount = block.block.byteCount
        #expect(fragmentCount == (blockByteCount + 16_383) / 16_384)
    }

    // MARK: - Sending bodies

    @Test func bodyWithinTheWindows() throws {
        var harness = ClientHarness()
        let stream = try harness.request("POST", endStream: false)
        let body = SampleBytes.random(200_000, seed: 1)
        // Before the server's settings: RFC 9113's 65,535, in frames of 16,384, along with the head.
        #expect(harness.connection.sendData(byteCount: body.count, endStream: true, on: stream) == 65_535)
        #expect(harness.connection.sendData(byteCount: body.count - 65_535, endStream: true, on: stream) == 0)
        #expect(harness.connection.segmentCount == 4)
        #expect(harness.flush(body) == 65_535)
        #expect(try harness.sentFrames().suffix(4) == ["DATA 1 16384 false 16384", "DATA 1 16384 false 16384", "DATA 1 16384 false 16384", "DATA 1 16383 false 16383"])
        // The stream's window alone isn't enough, nor is the connection's.
        harness.receive(frame(4, Server.setting(4, 1 << 20) + Server.setting(5, 100_000)))
        #expect(harness.connection.sendData(byteCount: 134_465, endStream: true, on: stream) == 0)
        harness.receive(Server.windowUpdate(0, 1 << 20))
        #expect(harness.connection.sendData(byteCount: 134_465, endStream: true, on: stream) == 134_465)
        #expect(harness.connection.sendData(byteCount: 1, endStream: true, on: stream) == nil)
        harness.sent.removeAll()
        #expect(harness.flush(Array(body[65_535...])) == 134_465)
        #expect(try ClientHarness.frames(harness.sent) == ["DATA 1 100000 false 100000", "DATA 1 34465 true 34465"])
        harness.receive(Server.headers(end: true, [":status": "200"]))
        #expect(harness.connection.streamCount == 0)
    }

    @Test func bodyEndings() throws {
        var harness = ClientHarness()
        let stream = try harness.request("POST", endStream: false)
        #expect(harness.connection.sendData(byteCount: 0, endStream: false, on: stream) == 0)
        #expect(harness.connection.sendData(byteCount: 1, endStream: false, on: stream) == 1)
        #expect(harness.connection.sendData(byteCount: 0, endStream: true, on: stream) == 0)
        #expect(harness.connection.sendData(byteCount: 0, endStream: true, on: stream) == nil)
        #expect(harness.connection.segmentCount == 2)
        harness.flush([7])
        #expect(try harness.sentFrames().suffix(2) == ["DATA 1 1 false 1", "DATA 1 0 true 0"])
        // Reset by the server after its response: the rest isn't wanted.
        let second = try harness.request("POST", endStream: false)
        harness.receive(Server.preface + Server.headers(3, end: true, [":status": "413"]) + Server.reset(3, 0))
        #expect(harness.log.suffix(2) == ["3 end", "3 reset peer NO_ERROR"])
        #expect(harness.connection.sendData(byteCount: 1, endStream: true, on: second) == nil)
    }

    /// An initial window lowered under what was sent makes a window negative (§6.9.2): nothing goes until it's above zero.
    @Test func negativeWindow() throws {
        var harness = ClientHarness()
        let stream = try harness.request("POST", endStream: false)
        #expect(harness.connection.sendData(byteCount: 60_000, endStream: false, on: stream) == 60_000)
        harness.flush([UInt8](repeating: 0, count: 60_000))
        harness.receive(frame(4, Server.setting(4, 10_000)) + Server.windowUpdate(0, 1 << 20) + Server.windowUpdate(1, 50_000))
        #expect(harness.connection.sendData(byteCount: 9, endStream: true, on: stream) == 0)
        harness.receive(Server.windowUpdate(1, 3))
        #expect(harness.connection.sendData(byteCount: 9, endStream: true, on: stream) == 3)
    }

    /// Sends that take any number of bytes, with replies queued while a frame is half sent: the frames come out whole.
    @Test func partialSends() throws {
        let body = SampleBytes.random(300_000, seed: 2)
        for seed in UInt64(0)..<20 {
            var random = SplitMix64(seed: seed)
            var harness = ClientHarness()
            harness.sendsReplies = false
            let stream = try harness.request("POST", endStream: false)
            var framed = 0, bodySent = 0, wire: [UInt8] = []
            var isWaiting = false
            while framed < body.count || harness.connection.hasOutput {
                if framed < body.count {
                    let count = Int.random(in: 1...body.count - framed, using: &random)
                    let taken = harness.connection.sendData(byteCount: count, endStream: framed + count == body.count, on: stream)
                    framed += try #require(taken)
                }
                if isWaiting || Int.random(in: 0..<4, using: &random) == 0 {
                    harness.receive((harness.connection.hasPeerSettings ? [] : Server.preface) + Server.ping + Server.windowUpdate(0, 40_000) + Server.windowUpdate(1, 40_000))
                }
                // One send: some of what's queued.
                var queued: [UInt8] = [], bodyOffset = bodySent
                for index in 0..<harness.connection.segmentCount {
                    let segment = harness.connection.segment(at: index)
                    queued.append(copying: segment.bytes)
                    queued += body[bodyOffset..<bodyOffset + segment.bodyByteCount]
                    bodyOffset += segment.bodyByteCount
                }
                isWaiting = queued.isEmpty
                let count = Int.random(in: 0...min(queued.count, 1 << Int.random(in: 0..<18, using: &random)), using: &random)
                wire += queued[..<count]
                bodySent += harness.connection.didSend(count)
            }
            #expect(bodySent == body.count)
            var parser = HTTP2FrameParser(), rest = wire.span.bytes.extracting(24...), received: [UInt8] = [], pings = 0, ended = false
            while rest.byteCount > 0 {
                var consumed = 0
                switch try parser.next(in: rest, consumed: &consumed) {
                case let .data(_, payload, endStream, _):
                    #expect(!ended)
                    received.append(copying: payload)
                    ended = endStream
                case .ping: pings += 1
                case .needsMore: Issue.record("a frame cut short"); return
                default: break
                }
                rest = rest.extracting(consumed...)
            }
            #expect(ended && received == body && pings > 0)
        }
    }

    // MARK: - Receive windows

    /// Small windows: opened again at half, on the stream only as far as the response needs it.
    @Test func windowUpdates() throws {
        var options = HTTP2ClientOptions()
        options.streamWindowSize = 10_000
        options.connectionWindowSize = 65_535
        var harness = ClientHarness(options: options)
        try harness.request()
        harness.flush()
        harness.sent.removeAll()
        harness.receive(Server.preface + Self.ok)
        for _ in 0..<14 { harness.receive(Server.padded(String(repeating: "x", count: 2_400), padding: 99)) }
        #expect(try ClientHarness.frames(harness.sent).dropFirst() == ["WINDOW_UPDATE 1 5000", "WINDOW_UPDATE 1 5000", "WINDOW_UPDATE 1 5000", "WINDOW_UPDATE 1 5000",
                                                                       "WINDOW_UPDATE 1 5000", "WINDOW_UPDATE 1 5000", "WINDOW_UPDATE 0 35000", "WINDOW_UPDATE 1 5000"])
        // A response whose length fits what's left of the window needs no more.
        try harness.request()
        harness.sent.removeAll()
        harness.receive(Server.headers(3, [":status": "200", "content-length": "9000"]))
        for _ in 0..<9 { harness.receive(Server.data(3, String(repeating: "x", count: 1_000))) }
        harness.receive(Server.data(3, end: true, ""))
        #expect(harness.log.last == "3 end")
        #expect(try ClientHarness.frames(harness.sent).count == 1) // the request
        // Past it: a stream error.
        try harness.request()
        harness.receive(Server.headers(5, [":status": "200"]) + Server.data(5, String(repeating: "x", count: 10_001)))
        #expect(harness.log.last == "5 reset frame FLOW_CONTROL_ERROR")
    }

    @Test func connectionWindowIsEnforced() throws {
        var options = HTTP2ClientOptions()
        options.connectionWindowSize = 65_535
        var harness = ClientHarness(options: options)
        harness.sendsReplies = false
        try harness.request()
        let data = Server.data(String(repeating: "x", count: 16_384))
        harness.receive(Server.preface + Self.ok + data + data + data + data)
        // The third frame opened it again.
        #expect(harness.connection.failure == nil)
        options.streamWindowSize = 1 << 20
        options.maximumFrameSize = 1 << 20
        var other = ClientHarness(options: options)
        try other.request()
        other.receive(Server.preface + Self.ok + Server.data(String(repeating: "x", count: 65_536)))
        #expect(other.log.last == "failed FLOW_CONTROL_ERROR")
    }

    // MARK: - Hostile servers

    @Test func repliesNobodyReads() {
        var harness = ClientHarness()
        harness.sendsReplies = false
        harness.flush()
        harness.receive(Server.preface)
        for _ in 0..<2_000 where harness.connection.failure == nil { harness.receive(Server.ping) }
        #expect(harness.log == ["failed ENHANCE_YOUR_CALM"])
        #expect(harness.sent.count < 20_000)
    }

    /// Frames that carry nothing, their replies read: allowed for a day of pings, not without end.
    @Test(arguments: [Server.ping, frame(4, []), Server.windowUpdate(1, 1), frame(0, stream: 1, []), frame(0xFA, []), frame(2, stream: 1, [0, 0, 0, 0, 0]),
                      Server.padded("", padding: 9)])
    func idleFrames(_ input: [UInt8]) throws {
        var options = HTTP2ClientOptions()
        options.maximumIdleFrameCount = 100
        var harness = ClientHarness(options: options)
        try harness.request()
        harness.receive(Server.preface + Self.ok)
        for _ in 0..<100 { harness.receive(input) }
        #expect(harness.connection.failure == nil)
        // Progress makes room.
        harness.receive(Server.data("x"))
        for _ in 0..<16 { harness.receive(input) }
        #expect(harness.connection.failure == nil)
        harness.receive(input)
        #expect(harness.log.last == "failed ENHANCE_YOUR_CALM")
    }

    /// A server may be asked for a sign as often as one likes: its answers aren't held against it.
    @Test func pings() throws {
        var options = HTTP2ClientOptions()
        options.maximumIdleFrameCount = 100
        var harness = ClientHarness(options: options)
        try harness.request()
        harness.receive(Server.preface + Self.ok)
        harness.flush()
        for _ in 0..<1000 {
            harness.sent = []
            harness.connection.ping()
            harness.flush()
            #expect(harness.sent == frame(6, [0, 0, 0, 0, 0, 0, 0, 0]))
            harness.receive(frame(6, flags: 1, [0, 0, 0, 0, 0, 0, 0, 0]))
        }
        #expect(harness.connection.failure == nil)
        // (Nor is one said once it's over.)
        harness.receive(frame(6, stream: 1, [0, 0, 0, 0, 0, 0, 0, 0]))
        harness.flush()
        harness.sent = []
        harness.connection.ping()
        harness.flush()
        #expect(harness.sent.isEmpty)
    }

    @Test func continuationFloods() throws {
        var harness = ClientHarness()
        try harness.request()
        harness.receive(Server.preface + frame(1, stream: 1, []))
        for _ in 0..<64 where harness.connection.failure == nil { harness.receive(frame(9, stream: 1, [])) }
        #expect(harness.log == ["failed ENHANCE_YOUR_CALM"])
    }

    @Test func interimResponsesWithoutEnd() throws {
        var harness = ClientHarness()
        try harness.request()
        harness.receive(Server.preface)
        for _ in 0..<101 { harness.receive(Server.headers([":status": "102"])) }
        #expect(harness.log.suffix(2) == ["1 102", "1 reset tooManyInterimResponses ENHANCE_YOUR_CALM"])
    }

    /// A header list past the limit resets its stream; the block's table entries still count for the next one.
    @Test func headerListTooLarge() throws {
        var options = HTTP2ClientOptions()
        options.maximumHeaderListSize = 200
        var harness = ClientHarness(options: options)
        try harness.request()
        try harness.request()
        // `:status: 200`, then literals with indexing; the last is index 62.
        var block: [UInt8] = [0x88]
        for name in "abcdefgh" { block += [0x40, 1, name.asciiValue!, 1, 0x31] }
        harness.receive(Server.preface + frame(1, flags: 4, stream: 1, block) + frame(1, flags: 5, stream: 3, [0x88, 0xBE]))
        #expect(harness.log.contains("1 reset headerListTooLarge CANCEL"))
        #expect(harness.log.suffix(4) == ["3 200", "3 h: 1", "3 head - ends", "3 end"])
    }

    /// Recorded exchanges with bytes changed, dropped, and repeated: any outcome but a trap, and never a broken frame sent.
    @Test func mutatedExchanges() throws { try Self.mutate(rounds: 4_000, seed: 3) }

    static func mutate(rounds: Int, seed: UInt64) throws {
        var random = SplitMix64(seed: seed)
        let inputs = exchanges.map(\.input) + violations.map(\.input)
        for _ in 0..<rounds {
            var input = Server.preface
            for _ in 0..<Int.random(in: 1...4, using: &random) { input += inputs.randomElement(using: &random)! }
            for _ in 0..<Int.random(in: 0...6, using: &random) {
                let index = Int.random(in: 0..<input.count, using: &random)
                switch Int.random(in: 0..<4, using: &random) {
                case 0: input[index] = UInt8.random(in: 0...255, using: &random)
                case 1: input[index] ^= 1 << UInt8.random(in: 0..<8, using: &random)
                case 2: input.remove(at: index)
                default: input.insert(input[Int.random(in: 0..<input.count, using: &random)], at: index)
                }
            }
            var options = HTTP2ClientOptions()
            if Bool.random(using: &random) {
                options.streamWindowSize = Int.random(in: 0...300, using: &random)
                options.maximumHeaderListSize = Int.random(in: 0...300, using: &random)
                options.headerTableSize = Int.random(in: 0...300, using: &random)
            }
            var harness = ClientHarness(options: options)
            for _ in 0..<Int.random(in: 1...3, using: &random) { try harness.request() }
            let upload = try harness.request("POST", endStream: false)
            let cut = Bool.random(using: &random) ? Int.max : Int.random(in: 1...30, using: &random)
            harness.flush()
            harness.receive(input, cut: cut)
            let count = harness.connection.sendData(byteCount: 100_000, endStream: true, on: upload)
            #expect(count == nil || harness.connection.failure == nil)
            harness.flush([UInt8](repeating: 0x61, count: 100_000))
            _ = try harness.sentFrames()
        }
    }
}

@Suite(.bulk) struct ClientConnectionBulkTests {
    @Test(arguments: 0..<16) func mutatedExchanges(seed: Int) throws { try ClientConnectionTests.mutate(rounds: 25_000, seed: UInt64(100 + seed)) }
}
