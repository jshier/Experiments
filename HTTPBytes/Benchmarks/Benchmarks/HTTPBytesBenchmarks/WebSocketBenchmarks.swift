import Benchmark
import Bytes
import BytesTestSupport
import WebSocket

// WebSocket (RFC 6455): whole messages of one size received from one buffer, and queued to be sent, in both roles, each on one connection that has seen others. A
// client's keys are the system's. Per iteration: the number of messages in the row's name; divide for a message's cost. Beside other libraries: RESULTS.md.

/// Frames of one size, and the connections that take and make them.
final class WebSocketFixture: @unchecked Sendable {
    let count: Int, kind: WebSocketMessageKind
    let payload: [UInt8]
    /// What a server sends, and what a client does. Unmasked in place, and so masked again by every second run: with a key that leaves text ASCII either way.
    let fromServer: [UInt8]
    var fromClient: [UInt8]
    var client = WebSocketConnection(role: .client), server = WebSocketConnection(role: .server)

    init(count: Int, byteCount: Int, kind: WebSocketMessageKind) {
        self.count = count
        self.kind = kind
        let payload = kind == .text ? (0..<byteCount).map { UInt8(0x20 + $0 % 95) } : SampleBytes.random(byteCount, seed: 1)
        self.payload = payload
        var client = WebSocketConnection(role: .client, maskingKeys: { keys in
            for offset in stride(from: 0, to: keys.byteCount, by: 4) { keys.storeBytes(of: 0x3D21_7A37, toByteOffset: offset, as: UInt32.self) }
        })
        var server = WebSocketConnection(role: .server)
        for _ in 0..<count {
            try! client.send(payload.span.bytes, as: kind)
            try! server.send(payload.span.bytes, as: kind)
        }
        let masked = client.segment(at: 0), plain = server.segment(at: 0)
        fromClient = [UInt8](copying: masked.bytes)
        fromServer = [UInt8](copying: plain.bytes)
    }

    func receiveAsClient() -> Int { Self.receive(fromServer, by: &client) }
    func receiveAsServer() -> Int { Self.receive(&fromClient, by: &server) }
    func sendAsClient() -> Int { Self.send(payload, as: kind, count: count, by: &client) }
    func sendAsServer() -> Int { Self.send(payload, as: kind, count: count, by: &server) }

    // (Static, on what's held `inout` or as a parameter: a span of a class's property ends with its access.)

    private static func receive(_ received: [UInt8], by client: inout WebSocketConnection) -> Int {
        var bytes = received.span.bytes, total = 0
        while case let .message(part) = try! client.next(in: &bytes) { total &+= part.bytes.byteCount }
        return total
    }

    private static func receive(_ received: inout [UInt8], by server: inout WebSocketConnection) -> Int {
        var span = received.mutableSpan
        var bytes = span.mutableBytes
        var total = 0
        while case let .message(part) = try! server.next(in: &bytes) { total &+= part.bytes.byteCount }
        return total
    }

    private static func send(_ payload: [UInt8], as kind: WebSocketMessageKind, count: Int, by connection: inout WebSocketConnection) -> Int {
        for _ in 0..<count { try! connection.send(payload.span.bytes, as: kind) }
        let total = connection.outputByteCount
        connection.didSend(total)
        return total
    }
}

func registerWebSocketBenchmarks() {
    let sizes: [(String, String, count: Int, byteCount: Int)] = [
        ("10,000 of 16 B", "10000_of_16_B", 10_000, 16), ("10,000 of 125 B", "10000_of_125_B", 10_000, 125),
        ("1,000 of 1 KB", "1000_of_1_KB", 1_000, 1 << 10), ("4 of 1 MB", "4_of_1_MB", 4, 1 << 20),
    ]
    var rows: [(name: String, gate: String, run: () -> Int)] = []
    for (size, gate, count, byteCount) in sizes {
        let text = Lazy { WebSocketFixture(count: count, byteCount: byteCount, kind: .text) }
        let binary = Lazy { WebSocketFixture(count: count, byteCount: byteCount, kind: .binary) }
        rows += [
            ("WebSocket client: \(size) received, text", "WebSocket_client_\(gate)_received_text", { text.value.receiveAsClient() }),
            ("WebSocket client: \(size) received, binary", "WebSocket_client_\(gate)_received_binary", { binary.value.receiveAsClient() }),
            ("WebSocket client: \(size) sent", "WebSocket_client_\(gate)_sent", { binary.value.sendAsClient() }),
            ("WebSocket server: \(size) received, text", "WebSocket_server_\(gate)_received_text", { text.value.receiveAsServer() }),
            ("WebSocket server: \(size) received, binary", "WebSocket_server_\(gate)_received_binary", { binary.value.receiveAsServer() }),
            ("WebSocket server: \(size) sent", "WebSocket_server_\(gate)_sent", { binary.value.sendAsServer() }),
        ]
    }
    registerClientRows(rows)
}
