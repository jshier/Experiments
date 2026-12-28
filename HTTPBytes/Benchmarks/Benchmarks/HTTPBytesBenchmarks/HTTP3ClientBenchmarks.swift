import Benchmark
import Bytes
import BytesTestSupport
import HTTP3
import HTTPBytes

// HTTP3ClientConnection against a script, no QUIC: one connection for all iterations, as a client that keeps one alive. Per iteration:
// 1,000 small exchanges one after another, without and with QPACK's table; or one response of 1,008 DATA frames of 16,384 bytes,
// received 16 at a time; or one request with a body in 1,008 such frames.

struct HTTP3ClientFixture: ~Copyable {
    var connection = Self.makeConnection()
    var fields = HTTPFieldStore()
    var nextStream: UInt64 = 0
    /// A usual response head and a short body, their fields literal; and with fields of the table's.
    var response: [UInt8], tableResponse: [UInt8]
    var head: [UInt8] = [1, 3, 0, 0, 0xD9]
    var data: [UInt8] = []

    init() {
        try! fields.append(.userAgent, value: ("benchmark/1.0" as StaticString).bytes)
        try! fields.append(.accept, value: ("*/*" as StaticString).bytes)
        // Static names, literal values: `:status: 200`, server, content-type, content-length, date.
        var section: [UInt8] = [0, 0, 0xD9]
        for (index, value) in [(92, "nghttpd nghttp2/1.72.0"), (53, "text/plain; charset=utf-8"), (4, "13"), (6, "Wed, 23 Dec 2026 07:09:16 GMT")] {
            section += (index < 15 ? [0x50 | UInt8(index)] : [0x5F, UInt8(index - 15)]) + [UInt8(value.utf8.count)] + Array(value.utf8)
        }
        let body = [0, 13] + Array("Hello, world!".utf8)
        response = [1, 0x40, UInt8(section.count)] + section + body
        // Required Insert Count 2, so 3 encoded; Base 2; `:status: 200`, both entries, `content-length: 13`.
        let short: [UInt8] = [3, 0, 0xD9, 0x80, 0x81, 0x54, 2, 0x31, 0x33]
        tableResponse = [1, UInt8(short.count)] + short + body
        for _ in 0..<16 { data += [0, 0x80, 0, 0x40, 0] + [UInt8](repeating: 0, count: 16_384) }
        settle()
    }

    static func makeConnection() -> HTTP3ClientConnection {
        HTTP3ClientConnection(control: HTTP3StreamID(2), encoder: HTTP3StreamID(6), decoder: HTTP3StreamID(10))
    }

    /// The connection's opening.
    mutating func settle() {
        // The server's streams: its settings, and two insertions at a capacity of 4,096.
        let inserted = [2, 0x3F, 0xE1, 0x1F] + [0xC0 | 53, 10] + Array("text/plain".utf8) + [0xC0 | 0x3F, 29, 7] + Array("nghttpd".utf8)
        _ = Self.receive(&connection, [0, 4, 0], on: 3, isFinished: false)
        _ = Self.receive(&connection, inserted, on: 7, isFinished: false)
        _ = send()
    }

    /// Every event in `bytes`; whether the stream ended, and how much data came.
    @inline(__always)
    static func receive(_ connection: inout HTTP3ClientConnection, _ bytes: [UInt8], on stream: UInt64, isFinished: Bool) -> (ended: Bool, byteCount: Int) {
        var start = 0, count = 0, ended = false
        let bytes = bytes.span.bytes
        do {
            while true {
                var consumed = 0
                switch try connection.next(in: bytes.extracting(droppingFirst: start), isFinished: isFinished, on: HTTP3StreamID(stream), consumed: &consumed) {
                case let .field(_, field): count &+= field.value.byteCount
                case let .data(_, data): count &+= data.byteCount
                case .end: ended = true
                case .reset, .goingAway, .stopReceiving, .webTransportStream: return (false, -1)
                case .head, .headEnd, .trailers, .unblocked: break
                case .needsMore: return (ended, count)
                }
                start &+= consumed
            }
        } catch { return (false, -1) }
    }

    private func nextOutput() -> (stream: HTTP3StreamID, byteCount: Int)? {
        guard let segment = connection.nextSegment else { return nil }
        return (segment.stream, segment.byteCount)
    }

    /// Counts everything queued as written.
    mutating func send() -> Int {
        var body = 0
        while let output = nextOutput() { body &+= connection.didSend(output.byteCount, on: output.stream) }
        return body
    }

    mutating func open(_ method: StaticString, endStream: Bool) -> HTTP3StreamID {
        let stream = HTTP3StreamID(nextStream)
        nextStream &+= 4
        try! connection.openStream(stream, method: method.bytes, scheme: ("https" as StaticString).bytes, authority: ("example.com" as StaticString).bytes,
                                   path: ("/index.html" as StaticString).bytes, fields: fields, endStream: endStream)
        return stream
    }

    mutating func exchanges(_ count: Int, usesTable: Bool) -> Int {
        var total = 0
        for _ in 0..<count {
            let stream = open("GET", endStream: true)
            _ = send()
            let (ended, byteCount) = Self.receive(&connection, usesTable ? tableResponse : response, on: stream.rawValue, isFinished: true)
            guard ended else { return -1 }
            total &+= byteCount
        }
        return total
    }

    mutating func download() -> Int {
        let stream = open("GET", endStream: true)
        _ = send()
        _ = Self.receive(&connection, head, on: stream.rawValue, isFinished: false)
        var total = 0
        for _ in 0..<63 { total &+= Self.receive(&connection, data, on: stream.rawValue, isFinished: false).byteCount }
        return Self.receive(&connection, [], on: stream.rawValue, isFinished: true).ended ? total : -1
    }

    mutating func upload() -> Int {
        let stream = open("POST", endStream: false)
        var sent = 0
        for index in 0..<1_008 {
            guard connection.sendData(byteCount: 16_384, endStream: index == 1_007, on: stream) == 16_384 else { return -1 }
            sent &+= send()
        }
        return Self.receive(&connection, response, on: stream.rawValue, isFinished: true).ended ? sent : -1
    }
}

final class HTTP3ClientBox: @unchecked Sendable {
    var fixture = HTTP3ClientFixture()
}

let http3Client = Lazy { HTTP3ClientBox() }

func registerHTTP3ClientBenchmarks() {
    let rows: [(String, String, () -> Int)] = [
        ("HTTP/3 client: 1,000 exchanges", "HTTP3_client_exchanges", { http3Client.value.fixture.exchanges(1_000, usesTable: false) }),
        ("HTTP/3 client: 1,000 exchanges, table", "HTTP3_client_table_exchanges", { http3Client.value.fixture.exchanges(1_000, usesTable: true) }),
        ("HTTP/3 client: 16 MB received", "HTTP3_client_download", { http3Client.value.fixture.download() }),
        ("HTTP/3 client: 16 MB framed", "HTTP3_client_upload", { http3Client.value.fixture.upload() }),
    ]
    registerClientRows(rows)
}
