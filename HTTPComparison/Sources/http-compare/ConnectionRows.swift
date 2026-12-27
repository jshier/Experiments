import Bytes
import Comparing
import CReferences
import HTTP2
import HTTP3
import HTTPBytes
import RustReferences

// Client connections against a script, no sockets, as HTTPBytes' own benchmarks drive them: one connection for the whole run, and every client given the
// same bytes. 1,000 small exchanges one after another; a response of 1,008 DATA frames of 16,384 bytes, received 16 at a time; a request with such a body.

private let bodyByteCount = 1_008 * 16_384
private let noBytes = Fixed<UInt8>([], padding: 64)

/// Frames whose stream is filled in later, for C too.
private final class ServerFrames {
    private var building: [UInt8] = []
    private var buildingOffsets: [Int] = []
    private(set) lazy var bytes = Fixed(building, padding: 64)
    private(set) lazy var streamOffsets = Fixed(buildingOffsets)

    func append(_ type: HTTP2FrameType, _ flags: HTTP2FrameFlags, _ payload: [UInt8], hasStream: Bool = true) {
        let count = payload.count
        building += [UInt8(count >> 16), UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count), type.rawValue, flags.rawValue]
        if hasStream { buildingOffsets.append(building.count) }
        building += [0, 0, 0, 0] + payload
    }

    @inline(__always)
    func address(to stream: HTTP2StreamID) {
        for index in 0..<streamOffsets.count {
            // Each offset has the four bytes of an identifier at it.
            unsafe UnsafeMutableRawPointer(bytes.start).storeBytes(of: stream.rawValue.bigEndian, toByteOffset: streamOffsets.memory[index], as: UInt32.self)
        }
    }

    var frames: server_frames { unsafe server_frames(bytes: bytes.start, count: bytes.count, stream_offsets: streamOffsets.start, stream_count: streamOffsets.count) }
}

private struct HTTP2Client: ~Copyable {
    var connection = HTTP2ClientConnection()
    var fields = HTTPFieldStore()
    let settings = ServerFrames(), response = ServerFrames(), head = ServerFrames(), data = ServerFrames(), lastData = ServerFrames(), windows = ServerFrames()
    /// The same for C and Rust, which keep the pointer.
    let script = UnsafeMutablePointer<http2_script>.allocate(capacity: 1)

    init() {
        try! fields.append(.userAgent, value: ("benchmark/1.0" as StaticString).bytes)
        try! fields.append(.accept, value: ("*/*" as StaticString).bytes)
        // Indexed names, literal values, nothing added to the table: `:status: 200`, server, content-type, content-length, date.
        var block: [UInt8] = [0x88]
        for (index, value) in [(54, "nghttpd nghttp2/1.72.0"), (31, "text/plain; charset=utf-8"), (28, "13"), (33, "Wed, 23 Dec 2026 07:09:16 GMT")] {
            block += [0x0F, UInt8(index - 15), UInt8(value.utf8.count)] + Array(value.utf8)
        }
        settings.append(.settings, [], [], hasStream: false)
        response.append(.headers, .endHeaders, block)
        response.append(.data, .endStream, Array("Hello, world!".utf8))
        head.append(.headers, .endHeaders, [0x88])
        for _ in 0..<16 { data.append(.data, [], [UInt8](repeating: 0, count: 16_384)) }
        lastData.append(.data, .endStream, [])
        windows.append(.windowUpdate, [], [0, 4, 0, 0])
        windows.append(.windowUpdate, [], [0, 4, 0, 0], hasStream: false)
        // Never freed.
        unsafe script.initialize(to: http2_script(
            settings: settings.frames, response: response.frames, head: head.frames, data: data.frames, last_data: lastData.frames, windows: windows.frames
        ))
        _ = receive(settings)
        _ = send()
    }

    /// Every event of `frames`; whether the stream ended, and what the fields' values, status, and data come to.
    @inline(__always)
    mutating func receive(_ frames: ServerFrames) -> (ended: Bool, total: Int) {
        let bytes = frames.bytes.bytes
        var start = 0, total = 0, ended = false
        do {
            while true {
                var consumed = 0
                switch try connection.next(in: bytes.extracting(droppingFirst: start), consumed: &consumed) {
                case let .head(_, status): total &+= status.code
                case let .field(_, field): total &+= field.value.byteCount
                case let .data(_, data): total &+= data.byteCount
                case .end: ended = true
                case .reset, .goingAway: return (false, -1)
                case .headEnd, .trailers: break
                case .needsMore: return (ended, total)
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

    @inline(never)
    mutating func exchanges(_ count: Int) -> UInt64 {
        var total = 0
        for _ in 0..<count {
            let stream = open("GET", endStream: true)
            _ = send()
            response.address(to: stream)
            let (ended, one) = receive(response)
            guard ended else { return 0 }
            total &+= one
        }
        return UInt64(total)
    }

    @inline(never)
    mutating func download() -> UInt64 {
        let stream = open("GET", endStream: true)
        _ = send()
        for frames in [head, data, lastData] { frames.address(to: stream) }
        var total = receive(head).total
        for _ in 0..<63 {
            total &+= receive(data).total
            _ = send()
        }
        return receive(lastData).ended ? UInt64(total) : 0
    }

    @inline(never)
    mutating func upload() -> UInt64 {
        let stream = open("POST", endStream: false)
        response.address(to: stream)
        windows.address(to: stream)
        var framed = 0, sent = 0
        while sent < bodyByteCount {
            guard let count = connection.sendData(byteCount: bodyByteCount - framed, endStream: true, on: stream) else { return 0 }
            framed += count
            sent += send()
            if count == 0 { _ = receive(windows) }
        }
        return receive(response).ended ? UInt64(sent) : 0
    }
}

private func connected(_ client: UnsafeMutableRawPointer?, _ name: String) -> UnsafeMutableRawPointer {
    guard let client = unsafe client else { fatalError("\(name): the connection doesn't open") }
    return unsafe client
}

// (Clients are never freed, and the script is theirs.)

var http2Rows: [Row] { [
    Row("HTTP/2 client", "1,000 exchanges", per: "exchange", units: 1_000) {
        let own = Box(HTTP2Client()), script = HTTP2Client().script, nghttp2 = unsafe connected(nghttp2_client_new(script), "nghttp2")
        let cursed = unsafe connected(cursed_h2_client_new(script), "cursed-http"), h2 = unsafe connected(h2_client_new(script), "h2")
        return [
            Contestant("HTTPBytes") { own.value.exchanges(1_000) }, Contestant("nghttp2") { unsafe nghttp2_client_exchanges(nghttp2, 1_000) },
            Contestant("cursed-http") { unsafe cursed_h2_client_exchanges(cursed, 1_000) }, Contestant("h2") { unsafe h2_client_exchanges(h2, 1_000) },
        ]
    },
    Row("HTTP/2 client", "16 MB received", per: "16 KB frame", units: 1_008) {
        let own = Box(HTTP2Client()), script = HTTP2Client().script, nghttp2 = unsafe connected(nghttp2_client_new(script), "nghttp2")
        let cursed = unsafe connected(cursed_h2_client_new(script), "cursed-http"), h2 = unsafe connected(h2_client_new(script), "h2")
        return [
            Contestant("HTTPBytes") { own.value.download() }, Contestant("nghttp2") { unsafe nghttp2_client_download(nghttp2) },
            Contestant("cursed-http") { unsafe cursed_h2_client_download(cursed) }, Contestant("h2") { unsafe h2_client_download(h2) },
        ]
    },
    Row("HTTP/2 client", "16 MB sent", per: "16 KB frame", units: 1_008) {
        let own = Box(HTTP2Client()), script = HTTP2Client().script, nghttp2 = unsafe connected(nghttp2_client_new(script), "nghttp2")
        let cursed = unsafe connected(cursed_h2_client_new(script), "cursed-http"), h2 = unsafe connected(h2_client_new(script), "h2")
        return [
            Contestant("HTTPBytes") { own.value.upload() }, Contestant("nghttp2") { unsafe nghttp2_client_upload(nghttp2) },
            Contestant("cursed-http") { unsafe cursed_h2_client_upload(cursed) }, Contestant("h2") { unsafe h2_client_upload(h2) },
        ]
    },
] }

// MARK: - HTTP/3

private struct HTTP3Client: ~Copyable {
    var connection = HTTP3ClientConnection(control: HTTP3StreamID(2), encoder: HTTP3StreamID(6), decoder: HTTP3StreamID(10))
    var fields = HTTPFieldStore()
    var nextStream: UInt64 = 0
    /// The server's settings, and two insertions at a capacity of 4,096; a response with its fields literal, and with the table's; a head; 16 frames.
    let control: Fixed<UInt8>, instructions: Fixed<UInt8>, response: Fixed<UInt8>, tableResponse: Fixed<UInt8>, head: Fixed<UInt8>, data: Fixed<UInt8>
    let script = UnsafeMutablePointer<http3_script>.allocate(capacity: 1)

    init() {
        try! fields.append(.userAgent, value: ("benchmark/1.0" as StaticString).bytes)
        try! fields.append(.accept, value: ("*/*" as StaticString).bytes)
        // Static names, literal values: `:status: 200`, server, content-type, content-length, date.
        var section: [UInt8] = [0, 0, 0xD9]
        for (index, value) in [(92, "nghttpd nghttp2/1.72.0"), (53, "text/plain; charset=utf-8"), (4, "13"), (6, "Wed, 23 Dec 2026 07:09:16 GMT")] {
            section += (index < 15 ? [0x50 | UInt8(index)] : [0x5F, UInt8(index - 15)]) + [UInt8(value.utf8.count)] + Array(value.utf8)
        }
        let body = [0, 13] + Array("Hello, world!".utf8)
        // Required Insert Count 2, so 3 encoded; Base 2; `:status: 200`, both entries, `content-length: 13`.
        let short: [UInt8] = [3, 0, 0xD9, 0x80, 0x81, 0x54, 2, 0x31, 0x33]
        control = Fixed([0, 4, 0], padding: 64)
        let inserted: [UInt8] = [2, 0x3F, 0xE1, 0x1F, 0xC0 | 53, 10] + Array("text/plain".utf8) + [0xC0 | 0x3F, 29, 7] + Array("nghttpd".utf8)
        instructions = Fixed(inserted, padding: 64)
        response = Fixed([1, 0x40, UInt8(section.count)] + section + body, padding: 64)
        tableResponse = Fixed([1, UInt8(short.count)] + short + body, padding: 64)
        head = Fixed([1, 3, 0, 0, 0xD9], padding: 64)
        data = Fixed((0..<16).flatMap { _ in [0, 0x80, 0, 0x40, 0] + [UInt8](repeating: 0, count: 16_384) }, padding: 64)
        // Never freed, nor what it points to.
        unsafe script.initialize(to: http3_script(
            control: control.start, instructions: instructions.start, response: response.start, table_response: tableResponse.start, head: head.start,
            data: data.start, control_count: control.count, instructions_count: instructions.count, response_count: response.count,
            table_response_count: tableResponse.count, head_count: head.count, data_count: data.count
        ))
        _ = receive(control, on: 3, isFinished: false)
        _ = receive(instructions, on: 7, isFinished: false)
        _ = send()
    }

    @inline(__always)
    mutating func receive(_ text: Fixed<UInt8>?, on stream: UInt64, isFinished: Bool) -> (ended: Bool, total: Int) {
        let bytes = (text ?? noBytes).bytes
        var start = 0, total = 0, ended = false
        do {
            while true {
                var consumed = 0
                switch try connection.next(in: bytes.extracting(droppingFirst: start), isFinished: isFinished, on: HTTP3StreamID(stream), consumed: &consumed) {
                case let .head(_, status): total &+= status.code
                case let .field(_, field): total &+= field.value.byteCount
                case let .data(_, data): total &+= data.byteCount
                case .end: ended = true
                case .reset, .goingAway, .stopReceiving, .webTransportStream: return (false, -1)
                case .headEnd, .trailers, .unblocked: break
                case .needsMore: return (ended, total)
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

    mutating func open(_ method: StaticString, endStream: Bool) -> UInt64 {
        let stream = nextStream
        nextStream &+= 4
        try! connection.openStream(HTTP3StreamID(stream), method: method.bytes, scheme: ("https" as StaticString).bytes,
                                   authority: ("example.com" as StaticString).bytes, path: ("/index.html" as StaticString).bytes, fields: fields, endStream: endStream)
        return stream
    }

    @inline(never)
    mutating func exchanges(_ count: Int, usesTable: Bool) -> UInt64 {
        var total = 0
        for _ in 0..<count {
            let stream = open("GET", endStream: true)
            _ = send()
            let (ended, one) = receive(usesTable ? tableResponse : response, on: stream, isFinished: true)
            guard ended else { return 0 }
            total &+= one
        }
        return UInt64(total)
    }

    @inline(never)
    mutating func download() -> UInt64 {
        let stream = open("GET", endStream: true)
        _ = send()
        var total = receive(head, on: stream, isFinished: false).total
        for _ in 0..<63 { total &+= receive(data, on: stream, isFinished: false).total }
        return receive(nil, on: stream, isFinished: true).ended ? UInt64(total) : 0
    }

    @inline(never)
    mutating func upload() -> UInt64 {
        let stream = open("POST", endStream: false)
        var sent = 0
        for index in 0..<1_008 {
            guard connection.sendData(byteCount: 16_384, endStream: index == 1_007, on: HTTP3StreamID(stream)) == 16_384 else { return 0 }
            sent &+= send()
        }
        return receive(response, on: stream, isFinished: true).ended ? UInt64(sent) : 0
    }
}

private func http3Row(_ name: String, per unit: String, units: Int, _ own: @escaping (inout HTTP3Client) -> UInt64, _ other: @escaping (UnsafeMutableRawPointer) -> UInt64) -> Row {
    Row("HTTP/3 client", name, per: unit, units: units) {
        let client = Box(HTTP3Client()), nghttp3 = unsafe connected(nghttp3_client_new(HTTP3Client().script), "nghttp3")
        return [Contestant("HTTPBytes") { own(&client.value) }, Contestant("nghttp3") { unsafe other(nghttp3) }]
    }
}

var http3Rows: [Row] { [
    http3Row("1,000 exchanges", per: "exchange", units: 1_000, { $0.exchanges(1_000, usesTable: false) }, { unsafe nghttp3_client_exchanges($0, 1_000, 0) }),
    http3Row("1,000 exchanges, table", per: "exchange", units: 1_000, { $0.exchanges(1_000, usesTable: true) }, { unsafe nghttp3_client_exchanges($0, 1_000, 1) }),
    http3Row("16 MB received", per: "16 KB frame", units: 1_008, { $0.download() }, { unsafe nghttp3_client_download($0) }),
    http3Row("16 MB sent", per: "16 KB frame", units: 1_008, { $0.upload() }, { unsafe nghttp3_client_upload($0) }),
] }
