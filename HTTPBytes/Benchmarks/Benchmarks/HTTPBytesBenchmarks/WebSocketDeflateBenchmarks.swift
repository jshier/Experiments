import Benchmark
import Bytes
import BytesTestSupport
import WebSocket
import WebSocketDeflate

// Compressed messages of 600 bytes, at a server: what they cost, and what its connections hold.

private let agreements: [(name: String, agreed: PerMessageDeflate, isLent: Bool)] = [
    ("", PerMessageDeflate(), false), ("_without_history", .withoutHistory, false), ("_lent", .withoutHistory, true),
]

/// A server's connection with its compression.
private struct CompressedPeer: ~Copyable {
    var socket: WebSocketConnection, deflate: WebSocketDeflate

    init(_ role: WebSocketRole, _ agreed: PerMessageDeflate) {
        var options = WebSocketOptions()
        options.allowsCompressedMessages = true
        socket = WebSocketConnection(role: role, options: options)
        deflate = WebSocketDeflate(agreed, role: role, maximumMessageByteCount: 1 << 20)
    }

    /// Sends one message, and opens what came.
    mutating func exchange(_ text: [UInt8], _ received: [UInt8], isLent: Bool, _ fixture: inout Buffers) -> Int {
        if isLent {
            try! deflate.send(text.span.bytes, as: .text, on: &socket, scratch: &fixture.scratch, lending: &fixture.coders)
        } else { try! deflate.send(text.span.bytes, as: .text, on: &socket, scratch: &fixture.scratch) }
        let sent = socket.outputByteCount
        socket.didSend(sent)
        // (Unmasking is done in place.)
        fixture.received.removeAll()
        fixture.received.append(copying: received.span.bytes)
        var isWhole = false
        fixture.received.withMutableUnread { bytes in
            while case let .message(part) = try! socket.next(in: &bytes) {
                isWhole = if isLent {
                    try! deflate.open(part, into: &fixture.message, &socket, lending: &fixture.coders)
                } else { try! deflate.open(part, into: &fixture.message, &socket) }
            }
        }
        guard isWhole else { return -1 }
        return fixture.message.unreadByteCount == text.count ? sent : -1
    }
}

private struct Buffers: ~Copyable {
    var scratch = ByteBuffer(capacity: 2 << 10), message = ByteBuffer(capacity: 8 << 10), received = ByteBuffer(capacity: 2 << 10)
    var coders = WebSocketDeflateCoders()
}

private final class DeflateFixture: @unchecked Sendable {
    let text: [UInt8]
    /// The text as a client without history sends it, which any server can open.
    let received: [UInt8]
    private let agreed: PerMessageDeflate, isLent: Bool
    private var buffers = Buffers()
    private var peers = UniqueArray<CompressedPeer>()

    init(_ agreed: PerMessageDeflate, isLent: Bool, peerCount: Int) {
        let text = Array((0..<12).map { "{\"id\":\($0 * 7919),\"name\":\"item \($0)\",\"price\":\($0 * 31).5}" }.joined(separator: ",").utf8)
        self.text = text
        self.agreed = agreed
        self.isLent = isLent
        var client = CompressedPeer(.client, .withoutHistory), scratch = ByteBuffer(capacity: 0)
        try! client.deflate.send(text.span.bytes, as: .text, on: &client.socket, scratch: &scratch)
        received = [UInt8](copying: client.socket.segment(at: 0).bytes)
        makePeers(peerCount)
    }

    func makePeers(_ count: Int) {
        for _ in 0..<count { peers.append(CompressedPeer(.server, agreed)) }
    }

    func removePeers() { peers = UniqueArray() }

    /// Each connection in turn sends a message and gets one.
    func exchange(_ count: Int) -> Int {
        var total = 0
        for index in 0..<count {
            let sent = peers[index % peers.count].exchange(text, received, isLent: isLent, &buffers)
            guard sent > 0 else { return -1 }
            total &+= sent
        }
        return total
    }
}

func registerWebSocketDeflateBenchmarks() {
    let counts = Benchmark.Configuration(
        metrics: [.instructions, .mallocCountTotal],
        warmupIterations: 2,
        maxIterations: 20,
        thresholds: [.instructions: .init(relative: [.p90: 0.5]), .mallocCountTotal: .init(absolute: [.p90: 0])]
    )
    let held = Benchmark.Configuration(
        metrics: [.memoryLeakedBytes, .mallocCountTotal],
        warmupIterations: 1,
        maxIterations: 5,
        thresholds: [.memoryLeakedBytes: .init(relative: [.p90: 1]), .mallocCountTotal: .init(absolute: [.p90: 0])]
    )
    for (name, agreed, isLent) in agreements {
        let one = Lazy { DeflateFixture(agreed, isLent: isLent, peerCount: 1) }, many = Lazy { DeflateFixture(agreed, isLent: isLent, peerCount: 0) }
        Benchmark("Counts:WebSocket_server_deflate\(name)_1000_exchanges", configuration: counts) { benchmark in
            for _ in benchmark.scaledIterations { blackHole(one.value.exchange(1_000)) }
        } setup: {
            precondition(one.value.exchange(1_000) > 0)
        }
        Benchmark("Held:WebSocket_server_deflate\(name)_100", configuration: held) { benchmark in
            for _ in benchmark.scaledIterations {
                benchmark.startMeasurement()
                many.value.makePeers(100)
                blackHole(many.value.exchange(100))
                benchmark.stopMeasurement()
                many.value.removePeers()
            }
        } setup: {
            many.value.makePeers(1)
            precondition(many.value.exchange(1) > 0)
            many.value.removePeers()
        }
    }
}
