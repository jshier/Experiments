import Benchmark
import Bytes
import BytesTestSupport
import HTTP2
import HTTP3
import HTTPBytes
import WebSocket

// What a connection costs when its streams take turns, when a read holds one message, and what it holds. Counted, not only timed: these rows' limits are instructions
// (0.5%) and allocations.

/// 10,000 DATA frames of 1 KB for a connection's open responses, which never end.
enum Turns {
    static let frameByteCount = 1 << 10
    /// How many are in the buffer (HTTP/2), or the order (HTTP/3), that's received ten times.
    static let frameCount = 1_000

    /// Whose frame each is: the streams' in turn, or in no order.
    static func order(streamCount: Int, isRandom: Bool) -> [Int] {
        var random = SplitMix64(seed: 1)
        return (0..<frameCount).map { isRandom ? Int(random.next() % UInt64(streamCount)) : $0 % streamCount }
    }
}

final class HTTP2TurnsFixture: @unchecked Sendable {
    private var client = HTTP2ClientFixture()
    private var data = HTTP2ServerFrames()

    init(streamCount: Int, isRandom: Bool) {
        var streams: [HTTP2StreamID] = []
        for _ in 0..<streamCount {
            let stream = client.open("GET", endStream: true)
            streams.append(stream)
            client.head.address(to: stream)
            let head = client.head.bytes
            _ = HTTP2ClientFixture.receive(&client.connection, head.span.bytes)
        }
        _ = client.send()
        let payload = [UInt8](repeating: 0, count: Turns.frameByteCount)
        for index in Turns.order(streamCount: streamCount, isRandom: isRandom) {
            var frame = HTTP2ServerFrames()
            frame.append(.data, [], payload)
            frame.address(to: streams[index])
            data.bytes += frame.bytes
        }
    }

    func receive() -> Int {
        var total = 0
        for _ in 0..<10 {
            total &+= HTTP2ClientFixture.receive(&client.connection, data.bytes.span.bytes).byteCount
            _ = client.send()
        }
        return total == 10 * Turns.frameCount * Turns.frameByteCount ? total : -1
    }
}

final class HTTP3TurnsFixture: @unchecked Sendable {
    private var client = HTTP3ClientFixture()
    private var order: [UInt64]
    private let frame = [0, 0x44, 0] + [UInt8](repeating: 0, count: Turns.frameByteCount)

    init(streamCount: Int, isRandom: Bool) {
        var streams: [UInt64] = []
        for _ in 0..<streamCount {
            let stream = client.open("GET", endStream: true)
            streams.append(stream.rawValue)
            _ = client.send()
            _ = HTTP3ClientFixture.receive(&client.connection, client.head, on: stream.rawValue, isFinished: false)
        }
        order = Turns.order(streamCount: streamCount, isRandom: isRandom).map { streams[$0] }
    }

    func receive() -> Int {
        var total = 0
        for _ in 0..<10 {
            for stream in order { total &+= HTTP3ClientFixture.receive(&client.connection, frame, on: stream, isFinished: false).byteCount }
        }
        return total == 10 * Turns.frameCount * Turns.frameByteCount ? total : -1
    }
}

/// 10,000 reads of one 16-byte message each: after it, a connection is asked once more, and has nothing.
final class WebSocketReadsFixture: @unchecked Sendable {
    private var client: WebSocketFixture, server: WebSocketFixture

    init() {
        client = WebSocketFixture(count: 1, byteCount: 16, kind: .binary)
        server = WebSocketFixture(count: 1, byteCount: 16, kind: .binary)
    }

    func receiveAsClient() -> Int { (0..<10_000).reduce(0) { total, _ in total &+ client.receiveAsClient() } }
    func receiveAsServer() -> Int { (0..<10_000).reduce(0) { total, _ in total &+ server.receiveAsServer() } }
}

extension HTTP3ClientFixture {
    /// Fields of 12 KB, for a request.
    static func longFields() -> HTTPFieldStore {
        var fields = HTTPFieldStore()
        try! fields.append(name: ("x-long" as StaticString).bytes,
                           value: [UInt8](repeating: 0x76, count: 12_000).span.bytes)
        return fields
    }

    /// A response with a field of 12 KB, and a short body.
    static let longResponse: [UInt8] = {
        // `x-long`, a literal name; the value's length, 12,000, in a prefix of seven bits: 127, then 11,873.
        let section = [0, 0, 0xD9, 0x26] + Array("x-long".utf8) + [0x7F, 0xE1, 0x5C] + [UInt8](repeating: 0x76, count: 12_000)
        return [1, 0x40 | UInt8(section.count >> 8), UInt8(truncatingIfNeeded: section.count)] + section + [0, 13] + Array("Hello, world!".utf8)
    }()

    /// `count` requests at once, all answered then.
    mutating func burst(_ count: Int, response: [UInt8]) -> Int {
        let first = nextStream
        for _ in 0..<count { _ = open("GET", endStream: true) }
        _ = send()
        var total = 0
        for index in 0..<count {
            let (ended, byteCount) = Self.receive(&connection, response, on: first &+ 4 &* UInt64(index), isFinished: true)
            guard ended else { return -1 }
            total &+= byteCount
        }
        return total
    }
}

extension HTTP2ClientFixture {
    /// Puts a new connection, past its opening, in the place of the one there: that one.
    mutating func replaceConnection() -> HTTP2ClientConnection {
        var other = HTTP2ClientConnection()
        swap(&connection, &other)
        settle()
        return other
    }

    /// `count` requests at once, all answered then.
    mutating func burst(_ count: Int) -> Int {
        let first = open("GET", endStream: true).rawValue
        for _ in 1..<count { _ = open("GET", endStream: true) }
        _ = send()
        var total = 0
        for index in 0..<count {
            response.address(to: HTTP2StreamID(first &+ 2 &* UInt32(index)))
            let (ended, byteCount) = Self.receive(&connection, response.bytes.span.bytes)
            guard ended else { return -1 }
            total &+= byteCount
        }
        return total
    }
}

extension HTTP3ClientFixture {
    /// Puts a new connection, past its opening, in the place of the one there: that one.
    mutating func replaceConnection() -> HTTP3ClientConnection {
        var other = Self.makeConnection()
        swap(&connection, &other)
        settle()
        return other
    }
}

/// Connections whose memory is counted.
private final class HeldFixture: @unchecked Sendable {
    var http2 = HTTP2ClientFixture()
    var http3 = HTTP3ClientFixture()
    let message = [UInt8](repeating: 0x61, count: 1 << 20)
}

/// Rows whose limits are what a connection holds and how often it allocated, both from its making on: `body` returns once that's to be counted, with whatever
/// has to be let go of only then.
private func registerHeldRows() {
    let fixture = Lazy { HeldFixture() }
    let configuration = Benchmark.Configuration(
        metrics: [.memoryLeakedBytes, .mallocCountTotal],
        warmupIterations: 1,
        maxIterations: 5,
        thresholds: [.memoryLeakedBytes: .init(relative: [.p90: 1]), .mallocCountTotal: .init(absolute: [.p90: 0])]
    )
    Benchmark("Held:HTTP2_client_new", configuration: configuration) { benchmark in
        for _ in benchmark.scaledIterations {
            benchmark.startMeasurement()
            let connection = HTTP2ClientConnection()
            benchmark.stopMeasurement()
            blackHole(connection.streamCount)
        }
    } setup: {
        precondition(StoredByAClient.areMade())
    }
    Benchmark("Held:HTTP2_client_100_requests", configuration: configuration) { benchmark in
        for _ in benchmark.scaledIterations {
            benchmark.startMeasurement()
            let last = fixture.value.http2.replaceConnection()
            blackHole(fixture.value.http2.burst(100))
            benchmark.stopMeasurement()
            blackHole(last.streamCount)
        }
    } setup: {
        precondition(fixture.value.http2.burst(100) > 0)
    }
    Benchmark("Held:HTTP3_client_new", configuration: configuration) { benchmark in
        for _ in benchmark.scaledIterations {
            benchmark.startMeasurement()
            let connection = HTTP3ClientFixture.makeConnection()
            benchmark.stopMeasurement()
            blackHole(connection.streamCount)
        }
    }
    for (name, response, isLong) in [("100_requests", Lazy { HTTP3ClientFixture().response }, false), ("100_requests_12_KB_heads", Lazy { HTTP3ClientFixture.longResponse }, true)] {
        Benchmark("Held:HTTP3_client_\(name)", configuration: configuration) { benchmark in
            for _ in benchmark.scaledIterations {
                benchmark.startMeasurement()
                let last = fixture.value.http3.replaceConnection()
                blackHole(fixture.value.http3.burst(100, response: response.value))
                benchmark.stopMeasurement()
                blackHole(last.streamCount)
            }
        } setup: {
            if isLong { fixture.value.http3.fields = HTTP3ClientFixture.longFields() }
            precondition(fixture.value.http3.burst(100, response: response.value) > 0)
        }
    }
    // The same with heads of 12 KB, and then nothing to do.
    Benchmark("Held:HTTP2_client_100_requests_12_KB_heads_released", configuration: configuration) { benchmark in
        for _ in benchmark.scaledIterations {
            benchmark.startMeasurement()
            var last = fixture.value.http2.replaceConnection()
            blackHole(fixture.value.http2.burst(100))
            fixture.value.http2.connection.releaseMemory()
            benchmark.stopMeasurement()
            last.close()
        }
    } setup: {
        fixture.value.http2.fields = HTTP3ClientFixture.longFields()
        precondition(fixture.value.http2.burst(100) > 0)
        fixture.value.http2.connection.releaseMemory()
    }
    Benchmark("Held:HTTP3_client_100_requests_12_KB_heads_released", configuration: configuration) { benchmark in
        for _ in benchmark.scaledIterations {
            benchmark.startMeasurement()
            var last = fixture.value.http3.replaceConnection()
            blackHole(fixture.value.http3.burst(100, response: HTTP3ClientFixture.longResponse))
            fixture.value.http3.connection.releaseMemory()
            benchmark.stopMeasurement()
            last.close()
        }
    } setup: {
        fixture.value.http3.fields = HTTP3ClientFixture.longFields()
        precondition(fixture.value.http3.burst(100, response: HTTP3ClientFixture.longResponse) > 0)
        fixture.value.http3.connection.releaseMemory()
    }
    for role in [WebSocketRole.client, .server] {
        // One message of 1 MB each way.
        Benchmark("Held:WebSocket_\(role)_1_MB", configuration: configuration) { benchmark in
            for _ in benchmark.scaledIterations {
                benchmark.startMeasurement()
                let message = fixture.value.message
                var connection = WebSocketConnection(role: role)
                try! connection.send(message.span.bytes, as: .binary)
                connection.didSend(connection.outputByteCount)
                benchmark.stopMeasurement()
                blackHole(connection.outputByteCount)
            }
        } setup: {
            blackHole(fixture.value.message.count)
        }
    }
}

/// Each row timed, and its instructions and allocations counted.
private func registerCountedRows(_ rows: [(name: String, gate: String, run: () -> Int)], isTimed: Bool = true) {
    let configuration = Benchmark.Configuration(
        metrics: [.instructions, .mallocCountTotal],
        warmupIterations: 2,
        maxIterations: 20,
        thresholds: [.instructions: .init(relative: [.p90: 0.5]), .mallocCountTotal: .init(absolute: [.p90: 0])]
    )
    for (name, gate, run) in rows {
        // Unsafe: captured by a `@Sendable` setup. Safe: a benchmark's setup and body run in turn, never both at once.
        nonisolated(unsafe) let run = run
        if isTimed {
            Benchmark(name) { benchmark in
                for _ in benchmark.scaledIterations { blackHole(run()) }
            } setup: {
                precondition(run() > 0, "\(name): failed")
            }
        }
        // (Its instructions vary by a tenth: how often a stream's window opens again within an iteration does.)
        if gate == "HTTP2_client_turns_1" { continue }
        Benchmark("Counts:\(gate)", configuration: configuration) { benchmark in
            for _ in benchmark.scaledIterations { blackHole(run()) }
        } setup: {
            precondition(run() > 0, "\(gate): failed")
        }
    }
}

func registerClientTurnBenchmarks() {
    var rows: [(name: String, gate: String, run: () -> Int)] = []
    for (streamCount, isRandom) in [(1, false), (2, false), (10, false), (100, false), (100, true)] {
        let http2 = Lazy { HTTP2TurnsFixture(streamCount: streamCount, isRandom: isRandom) }
        let http3 = Lazy { HTTP3TurnsFixture(streamCount: streamCount, isRandom: isRandom) }
        let name = "10,000 frames of 1 KB, \(streamCount) streams" + (isRandom ? ", no order" : " in turn"), gate = "turns_\(streamCount)" + (isRandom ? "_random" : "")
        rows += [
            ("HTTP/2 client: \(name)", "HTTP2_client_\(gate)", { http2.value.receive() }),
            ("HTTP/3 client: \(name)", "HTTP3_client_\(gate)", { http3.value.receive() }),
        ]
    }
    let reads = Lazy { WebSocketReadsFixture() }, long = Lazy {
        let box = HTTP3ClientBox()
        box.fixture.fields = HTTP3ClientFixture.longFields()
        return box
    }
    rows += [
        ("WebSocket client: 10,000 reads of one message of 16 B", "WebSocket_client_reads_of_one_16_B", { reads.value.receiveAsClient() }),
        ("WebSocket server: 10,000 reads of one message of 16 B", "WebSocket_server_reads_of_one_16_B", { reads.value.receiveAsServer() }),
    ]
    registerCountedRows(rows)
    // Allocates: what a burst grew is given back after it (`Held:` below).
    let burst = Benchmark.Configuration(metrics: [.instructions], warmupIterations: 2, maxIterations: 20, thresholds: [.instructions: .init(relative: [.p90: 0.5])])
    for (name, configuration) in [("HTTP/3 client: 100 requests at once, heads of 12 KB", nil), ("Counts:HTTP3_client_burst_12_KB_heads", burst)] {
        Benchmark(name, configuration: configuration ?? Benchmark.defaultConfiguration) { benchmark in
            for _ in benchmark.scaledIterations { blackHole(long.value.fixture.burst(100, response: HTTP3ClientFixture.longResponse)) }
        } setup: {
            precondition(long.value.fixture.burst(100, response: HTTP3ClientFixture.longResponse) > 0)
        }
    }
    func four(_ run: () -> Int) -> Int { run() &+ run() &+ run() &+ run() }
    // Rows that are timed elsewhere, whose instructions a change here could cost.
    let small = Lazy { WebSocketFixture(count: 10_000, byteCount: 16, kind: .binary) }
    registerCountedRows([
        ("", "HTTP2_client_exchanges", { http2Client.value.fixture.exchanges(1_000) }),
        ("", "HTTP3_client_exchanges", { http3Client.value.fixture.exchanges(1_000, usesTable: false) }),
        ("", "HTTP3_client_table_exchanges", { http3Client.value.fixture.exchanges(1_000, usesTable: true) }),
        ("", "WebSocket_client_40000_of_16_B_received", { four { small.value.receiveAsClient() } }),
        ("", "WebSocket_client_40000_of_16_B_sent", { four { small.value.sendAsClient() } }),
        ("", "WebSocket_server_40000_of_16_B_received", { four { small.value.receiveAsServer() } }),
        ("", "WebSocket_server_40000_of_16_B_sent", { four { small.value.sendAsServer() } }),
    ], isTimed: false)
    registerHeldRows()
}
