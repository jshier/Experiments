import Benchmark
import Bytes
import BytesTestSupport
import HTTP2
import HTTPBytes

// HTTP2ClientConnection against a script, no sockets: one connection for all iterations, as a client that keeps one alive.
// Per iteration: 1,000 small exchanges one after another; or one response of 1,000 DATA frames of 16,384 bytes, received 16 at a
// time; or one request with a body of 1,000 such frames, its windows opened every 16.

/// A connection past its opening, and a server's frames with their stream identifiers to be filled in.
struct HTTP2ClientFixture: ~Copyable {
    var connection = HTTP2ClientConnection()
    var fields = HTTPFieldStore()
    /// A usual response head and a short body.
    var response = HTTP2ServerFrames()
    var head = HTTP2ServerFrames()
    var data = HTTP2ServerFrames()
    var lastData = HTTP2ServerFrames()
    var windows = HTTP2ServerFrames()

    init() {
        try! fields.append(.userAgent, value: ("benchmark/1.0" as StaticString).bytes)
        try! fields.append(.accept, value: ("*/*" as StaticString).bytes)
        // Indexed names, literal values, nothing added to the table: `:status: 200`, server, content-type, content-length, date.
        var block: [UInt8] = [0x88]
        for (index, value) in [(54, "nghttpd nghttp2/1.72.0"), (31, "text/plain; charset=utf-8"), (28, "13"), (33, "Wed, 23 Dec 2026 07:09:16 GMT")] {
            block += [0x0F, UInt8(index - 15), UInt8(value.utf8.count)] + Array(value.utf8)
        }
        response.append(.headers, .endHeaders, block)
        response.append(.data, .endStream, Array("Hello, world!".utf8))
        head.append(.headers, .endHeaders, [0x88])
        for _ in 0..<16 { data.append(.data, [], [UInt8](repeating: 0, count: 16_384)) }
        lastData.append(.data, .endStream, [])
        windows.append(.windowUpdate, [], [0, 4, 0, 0])
        // The connection's own window, in a frame whose identifier isn't filled in.
        windows.bytes += [0, 0, 4, 8, 0, 0, 0, 0, 0, 0, 4, 0, 0]
        settle()
    }

    /// The connection's opening.
    mutating func settle() {
        var settings = HTTP2ServerFrames()
        settings.append(.settings, [], [])
        _ = Self.receive(&connection, settings.bytes.span.bytes)
        _ = send()
    }

    /// Every event in `bytes`; whether the stream ended, and how much data came.
    @inline(__always)
    static func receive(_ connection: inout HTTP2ClientConnection, _ bytes: RawSpan) -> (ended: Bool, byteCount: Int) {
        var start = 0, count = 0, ended = false
        do {
            while true {
                var consumed = 0
                switch try connection.next(in: bytes.extracting(droppingFirst: start), consumed: &consumed) {
                case let .field(_, field): count &+= field.value.byteCount
                case let .data(_, data): count &+= data.byteCount
                case .end: ended = true
                case .reset, .goingAway: return (false, -1)
                case .head, .headEnd, .trailers: break
                case .needsMore: return (ended, count)
                }
                start &+= consumed
            }
        } catch { return (false, -1) }
    }

    private func segmentByteCount() -> Int {
        let segment = connection.segment(at: 0)
        return segment.bytes.byteCount &+ segment.bodyByteCount
    }

    /// Counts everything queued as sent.
    mutating func send() -> Int {
        var body = 0
        while connection.hasOutput {
            let count = segmentByteCount()
            body &+= connection.didSend(count)
        }
        return body
    }

    mutating func open(_ method: StaticString, endStream: Bool) -> HTTP2StreamID {
        try! connection.openStream(method: method.bytes, scheme: ("https" as StaticString).bytes, authority: ("example.com" as StaticString).bytes,
                                   path: ("/index.html" as StaticString).bytes, fields: fields, endStream: endStream)
    }

    mutating func exchanges(_ count: Int) -> Int {
        var total = 0
        for _ in 0..<count {
            let stream = open("GET", endStream: true)
            _ = send()
            response.address(to: stream)
            let (ended, byteCount) = Self.receive(&connection, response.bytes.span.bytes)
            guard ended else { return -1 }
            total &+= byteCount
        }
        return total
    }

    mutating func download() -> Int {
        let stream = open("GET", endStream: true)
        head.address(to: stream)
        data.address(to: stream)
        lastData.address(to: stream)
        _ = Self.receive(&connection, head.bytes.span.bytes)
        var total = 0
        // 1,008 frames: 63 rounds of 16.
        for _ in 0..<63 {
            total &+= Self.receive(&connection, data.bytes.span.bytes).byteCount
            _ = send()
        }
        return Self.receive(&connection, lastData.bytes.span.bytes).ended ? total : -1
    }

    mutating func upload() -> Int {
        let stream = open("POST", endStream: false)
        response.address(to: stream)
        windows.address(to: stream)
        let byteCount = 1_008 * 16_384
        var framed = 0, sent = 0
        while sent < byteCount {
            guard let count = connection.sendData(byteCount: byteCount - framed, endStream: true, on: stream) else { return -1 }
            framed += count
            sent += send()
            if count == 0 { _ = Self.receive(&connection, windows.bytes.span.bytes) }
        }
        return Self.receive(&connection, response.bytes.span.bytes).ended ? sent : -1
    }
}

/// Frames for a stream chosen later.
struct HTTP2ServerFrames {
    var bytes: [UInt8] = []
    var streamOffsets: [Int] = []

    mutating func append(_ type: HTTP2FrameType, _ flags: HTTP2FrameFlags, _ payload: [UInt8]) {
        let count = payload.count
        bytes += [UInt8(count >> 16), UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count), type.rawValue, flags.rawValue]
        streamOffsets.append(bytes.count)
        bytes += [0, 0, 0, 0] + payload
    }

    mutating func address(to stream: HTTP2StreamID) {
        for offset in streamOffsets {
            for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: stream.rawValue >> (24 - 8 * UInt32(index))) }
        }
    }
}

final class HTTP2ClientBox: @unchecked Sendable {
    var fixture = HTTP2ClientFixture()
}

let http2Client = Lazy { HTTP2ClientBox() }

func registerHTTP2ClientBenchmarks() {
    let rows: [(String, String, () -> Int)] = [
        ("HTTP/2 client: 1,000 exchanges", "HTTP2_client_exchanges", { http2Client.value.fixture.exchanges(1_000) }),
        ("HTTP/2 client: 16 MB received", "HTTP2_client_download", { http2Client.value.fixture.download() }),
        ("HTTP/2 client: 16 MB framed", "HTTP2_client_upload", { http2Client.value.fixture.upload() }),
    ]
    registerClientRows(rows)
}

/// Each row timed, and gated at no allocations.
func registerClientRows(_ rows: [(name: String, gate: String, run: () -> Int)]) {
    let zeroAllocations = Benchmark.Configuration(
        metrics: [.mallocCountTotal],
        warmupIterations: 1,
        maxIterations: 10,
        thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])]
    )
    for (name, gate, run) in rows {
        // Unsafe: captured by a `@Sendable` setup. Safe: a benchmark's setup and body run in turn, never both at once.
        nonisolated(unsafe) let run = run
        Benchmark(name) { benchmark in
            for _ in benchmark.scaledIterations { blackHole(run()) }
        } setup: {
            precondition(run() > 0, "\(name): failed")
        }
        Benchmark("Allocations:\(gate)", configuration: zeroAllocations) { benchmark in
            for _ in benchmark.scaledIterations { blackHole(run()) }
        } setup: {
            precondition(run() > 0, "\(gate): failed")
        }
    }
}
