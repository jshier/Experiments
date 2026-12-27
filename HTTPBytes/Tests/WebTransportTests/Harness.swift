import Bytes
import HTTP3
import HTTPBytes
import Testing
import WebTransport

func varint(_ value: UInt64) -> [UInt8] {
    let count = value < 0x40 ? 1 : value < 0x4000 ? 2 : value < 0x4000_0000 ? 4 : 8
    let word = value | UInt64(count.trailingZeroBitCount) << UInt64(8 * count - 2)
    return (0..<count).map { UInt8(truncatingIfNeeded: word >> UInt64(8 * (count - 1 - $0))) }
}

func h3frame(_ type: UInt64, _ payload: [UInt8]) -> [UInt8] { varint(type) + varint(UInt64(payload.count)) + payload }

/// What a server writes.
enum Server {
    /// Draft 17's settings, and more, or others for them.
    static func settings(_ pairs: [UInt64: UInt64] = [:]) -> [UInt64: UInt64] { [8: 1, 0x33: 1, 0x20B8_933B: 1].merging(pairs) { $1 } }
    /// Those of a server with limits: bytes, streams both ways, streams one way.
    static func limits(_ data: UInt64, _ bidirectional: UInt64, _ unidirectional: UInt64) -> [UInt64: UInt64] {
        settings([0x2B61: data, 0x2B65: bidirectional, 0x2B64: unidirectional])
    }

    static func head(_ status: String = "200", _ fields: KeyValuePairs<String, String> = [:]) -> [UInt8] {
        func literal(_ name: String, _ value: String) -> [UInt8] {
            precondition(name.utf8.count < 100 && value.utf8.count < 100)
            return (name.utf8.count < 7 ? [0x20 | UInt8(name.utf8.count)] : [0x27, UInt8(name.utf8.count - 7)]) + Array(name.utf8) + [UInt8(value.utf8.count)] + Array(value.utf8)
        }
        return h3frame(1, [0, 0] + literal(":status", status) + fields.flatMap { literal($0.key, $0.value) })
    }

    static func capsule(_ type: UInt64, _ value: [UInt8] = []) -> [UInt8] { h3frame(type, value) }
    static func close(_ code: UInt32, _ message: [UInt8] = []) -> [UInt8] {
        capsule(0x2843, [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) } + message)
    }

    static func data(_ bytes: [UInt8]) -> [UInt8] { h3frame(0, bytes) }
    static func limit(_ type: UInt64, _ value: UInt64) -> [UInt8] { capsule(type, varint(value)) }

    static let maxData: UInt64 = 0x190B_4D3D, maxBidirectional: UInt64 = 0x190B_4D3F, maxUnidirectional: UInt64 = 0x190B_4D40
    static let names: [UInt64: String] = [
        0x2843: "close", 0x78AE: "drain", 0x190B_4D3D: "max data", 0x190B_4D3F: "max bidi", 0x190B_4D40: "max uni",
        0x190B_4D41: "data blocked", 0x190B_4D43: "bidi blocked", 0x190B_4D44: "uni blocked",
    ]
}

/// A session on its HTTP/3 connection, and a driver around both as `WebTransportSession` describes it, in memory: what it's told as text.
struct Harness: ~Copyable {
    var connection: HTTP3ClientConnection
    var session: WebTransportSession
    var log: [String] = []
    /// The session's streams, as a driver keeps them.
    var streams: [UInt64: WebTransportStream] = [:]
    /// What the server gets on the session's stream.
    private(set) var sent: [UInt8] = []
    private(set) var isSentEnd = false
    private(set) var hasFailed = false
    /// How much of a segment the transport takes.
    var room = Int.max

    static func open(_ options: WebTransportOptions = WebTransportOptions(), settings: [UInt64: UInt64] = Server.settings(),
                     transport: WebTransportTransport = WebTransportTransport(takesDatagrams: true, hasReliableReset: true), stream: UInt64 = 0,
                     fields: HTTPFieldStore = HTTPFieldStore()) throws(WebTransportOpenError) -> Harness {
        var http3 = HTTP3ClientOptions()
        options.prepare(&http3)
        var connection = HTTP3ClientConnection(control: HTTP3StreamID(2), encoder: HTTP3StreamID(6), decoder: HTTP3StreamID(10), options: http3)
        let control = [0] + h3frame(4, settings.flatMap { varint($0.key) + varint($0.value) })
        var consumed = 0
        do {
            guard case .needsMore = try connection.next(in: control.span.bytes, isFinished: false, on: HTTP3StreamID(3), consumed: &consumed) else { fatalError() }
        } catch { fatalError("\(error)") }
        let session = try WebTransportSession(opening: HTTP3StreamID(stream), on: &connection, transport: transport, authority: ("example.com" as StaticString).bytes,
                                              path: ("/echo" as StaticString).bytes, fields: fields, options: options)
        return Harness(connection: connection, session: session)
    }

    private init(connection: consuming HTTP3ClientConnection, session: consuming WebTransportSession) {
        self.connection = connection
        self.session = session
    }

    mutating func fail(_ error: any Error) {
        hasFailed = true
        switch error {
        case let error as WebTransportError:
            log.append("failed \(error.code)")
            connection.cancel(session.id)
        case let HTTP3Error.connection(code): log.append("connection failed \(code)")
        default: log.append("?")
        }
    }

    // MARK: What comes

    /// Bytes of the session's stream, in pieces.
    mutating func receive(_ bytes: [UInt8], cut: Int = .max, isEnd: Bool = false) {
        receivePieces(bytes.isEmpty ? [[]] : stride(from: 0, to: bytes.count, by: min(cut, bytes.count)).map { Array(bytes[$0..<min($0 + min(cut, bytes.count), bytes.count)]) }, isEnd: isEnd)
    }

    mutating func receivePieces(_ pieces: [[UInt8]], isEnd: Bool) {
        var unread: [UInt8] = []
        for (index, piece) in pieces.enumerated() {
            unread += piece
            guard let consumed = read(unread, isEnd: isEnd && index == pieces.count - 1) else { return }
            unread.removeFirst(consumed)
        }
    }

    /// - Returns: How much was consumed; `nil` once there's nothing more to read.
    private mutating func read(_ bytes: [UInt8], isEnd: Bool) -> Int? {
        var start = 0
        while !hasFailed {
            var consumed = 0, line: String?, isDone = false, isReset = false
            do {
                switch try connection.next(in: bytes.span.bytes.extracting(droppingFirst: start), isFinished: isEnd, on: session.id, consumed: &consumed) {
                case let .field(_, field): session.receive(field)
                case let .headEnd(_, head): line = try Self.text(session.receive(head))
                case let .data(_, data): try Self.receive(data, &session, &log)
                case .end: line = try Self.text(session.receiveEnd())
                case let .reset(_, reset):
                    line = "reset \(reset.code)"
                    isReset = true
                case .needsMore: isDone = true
                default: break
                }
            } catch {
                fail(error)
                return nil
            }
            start += consumed
            note(line)
            if isReset {
                session.receiveReset()
                return nil
            }
            if isDone {
                flush()
                return start
            }
        }
        return nil
    }

    private static func receive(_ data: RawSpan, _ session: inout WebTransportSession, _ log: inout [String]) throws(WebTransportError) {
        var start = 0
        while true {
            var consumed = 0
            let line = try text(session.receive(data.extracting(droppingFirst: start), consumed: &consumed))
            start += consumed
            guard let line else { break }
            log.append(line)
        }
        #expect(start == data.byteCount)
    }

    private mutating func note(_ line: String?) {
        guard let line else { return }
        log.append(line)
        guard line == "established" else { return }
        while let stream = session.nextHeldStream() {
            streams[stream.id.rawValue] = stream
            log.append("held \(stream.id.rawValue)")
        }
        while let text = session.readHeldDatagram({ "datagram \(String(decoding: $0, as: UTF8.self))" }) { log.append(text) }
    }

    private static func text(_ event: borrowing WebTransportEvent) -> String? {
        switch event {
        case .established: "established"
        case let .refused(status): "refused \(status.code)"
        case let .streamsAllowed(bidirectional): "streams allowed \(bidirectional ? "bidi" : "uni")"
        case .dataAllowed: "data allowed"
        case .draining: "draining"
        case let .closed(code, message): "closed \(code) '\(String(decoding: message.span.bytes, as: UTF8.self))'"
        case .needsMore: nil
        }
    }

    /// The first bytes of a stream the server opened, in pieces.
    mutating func openPeerStream(_ id: UInt64, session: UInt64 = 0, _ header: [UInt8]? = nil, cut: Int = .max) {
        let header = header ?? varint(id & 2 == 0 ? 0x41 : 0x54) + varint(session)
        var start = 0
        while start < header.count {
            let end = min(header.count, start + min(cut, header.count))
            var consumed = 0
            do {
                switch try connection.next(in: header.span.bytes.extracting(start..<end), isFinished: false, on: HTTP3StreamID(id), consumed: &consumed) {
                case .needsMore: #expect(consumed == end - start)
                case let .webTransportStream(opened):
                    #expect(start + consumed == header.count && opened.headerByteCount == header.count)
                    switch try self.session.accept(opened) {
                    case let .accepted(stream):
                        streams[id] = stream
                        log.append("accepted \(id)")
                    case .held: log.append("holds \(id)")
                    case let .refused(code): log.append("refused \(id) \(code)")
                    }
                default: log.append("?")
                }
            } catch { return fail(error) }
            start += consumed
        }
    }

    mutating func receiveDatagram(_ bytes: [UInt8]) {
        do throws(HTTP3Error) {
            if let payload = try session.receiveDatagram(bytes.span.bytes) { log.append("datagram \(String(decoding: payload, as: UTF8.self))") }
        } catch { fail(error) }
    }

    // MARK: What goes

    /// The first bytes of a stream this end opens.
    mutating func openStream(_ id: UInt64) -> [UInt8] {
        var stream: WebTransportStream?
        let header = Self.bytes { stream = session.openStream(HTTP3StreamID(id), to: &$0) }
        streams[id] = stream
        return header
    }

    static func bytes(_ body: (inout OutputRawSpan) -> Void) -> [UInt8] {
        var buffer = ByteBuffer(capacity: WebTransportSession.maximumStreamHeaderByteCount)
        buffer.fill { body(&$0) }
        return [UInt8](copying: buffer.unread)
    }

    /// Everything that waits, as far as there's room.
    mutating func flush() {
        while true {
            session.frameOutput(on: &connection)
            guard let (stream, count) = write() else { break }
            let ours = connection.didSend(count, on: stream)
            if stream == session.id { session.didSend(ours) }
            connection.didBecomeWritable(stream)
        }
    }

    private mutating func write() -> (HTTP3StreamID, Int)? {
        guard let segment = connection.nextSegment else { return nil }
        guard segment.stream == session.id else { return (segment.stream, segment.byteCount) }
        let bytes = [UInt8](copying: segment.bytes) + [UInt8](copying: session.output.extracting(first: segment.bodyByteCount)), count = min(room, bytes.count)
        sent += bytes[..<count]
        if segment.endsStream, count == bytes.count { isSentEnd = true }
        return (segment.stream, count)
    }

    mutating func takeSent() -> [String] {
        defer { sent = [] }
        return Self.capsules(sent)
    }

    /// What's in a stream's DATA frames, read without the code under test.
    static func capsules(_ stream: [UInt8]) -> [String] {
        func integer(_ bytes: [UInt8], _ position: inout Int) -> UInt64 {
            let count = 1 << Int(bytes[position] >> 6)
            defer { position += count }
            return bytes[position..<position + count].reduce(0) { $0 << 8 | UInt64($1) } & (UInt64.max >> UInt64(66 - 8 * count))
        }
        var position = 0, body: [UInt8] = [], lines: [String] = []
        while position < stream.count {
            let type = integer(stream, &position), count = Int(integer(stream, &position))
            if type == 0 { body += stream[position..<position + count] }
            position += count
        }
        position = 0
        while position < body.count {
            let type = integer(body, &position), count = Int(integer(body, &position)), value = Array(body[position..<position + count])
            position += count
            let name = Server.names[type] ?? "0x\(String(type, radix: 16))"
            if type == 0x2843 { lines.append("\(name) \(value[..<4].reduce(0) { $0 << 8 | Int($1) }) '\(String(decoding: value[4...], as: UTF8.self))'") } else {
                var start = 0
                lines.append(value.isEmpty ? name : "\(name) \(integer(value, &start))")
                #expect(start == value.count)
            }
        }
        return lines
    }
}
