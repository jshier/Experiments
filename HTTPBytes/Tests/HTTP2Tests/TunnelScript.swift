import Bytes
import BytesTestSupport
import HTTP2
import HTTPBytes
import Testing

/// A server and a caller that keep the rules, at random: four tunnels, padding, windows opened and settings changed, streams cancelled and reset with frames half
/// sent, and sends of any number of bytes. What the server sees is held against its own count of every window.
struct TunnelScript {
    /// One tunnel, as the caller and the server see it.
    private struct Tunnel {
        let id: HTTP2StreamID
        /// What the server may still send.
        var serverWindow: Int
        /// What came to the caller, and what it has consumed.
        var given = 0, consumed = 0
        /// What was framed, less what was taken back; how much of it was sent; and what came to the server.
        var body: [UInt8] = [], sentByteCount = 0, received: [UInt8] = []
        var isOpen = true
    }

    private var random: SplitMix64
    private let window: Int
    private var tunnels: [Tunnel] = []
    private var wire: [UInt8] = []
    private var position = 0
    /// What the client may still send on the connection, as the server counts.
    private var connectionWindow = 65_535
    private var nextByte: UInt8 = 0

    init(seed: UInt64) {
        random = SplitMix64(seed: seed)
        window = [1, 2, 300, 1_000, 65_535][Int(seed % 5)]
    }

    static func run(seed: UInt64) throws {
        var script = Self(seed: seed)
        try script.run()
    }

    private mutating func run() throws {
        var options = HTTP2ClientOptions()
        options.tunnelWindowSize = window
        var harness = ClientHarness(options: options)
        harness.sendsReplies = false
        harness.receive(frame(4, Server.setting(8, 1) + Server.setting(4, UInt32.random(in: 0...3_000, using: &random))) + Server.settingsAcknowledgment)
        for _ in 0..<4 {
            let stream = try harness.connection.openTunnel(protocol: ("x" as StaticString).bytes, scheme: ("https" as StaticString).bytes, authority: ("a" as StaticString).bytes,
                                                           path: ("/" as StaticString).bytes, fields: HTTPFieldStore())
            tunnels.append(Tunnel(id: stream, serverWindow: window))
        }
        harness.flush()
        harness.receive(tunnels.flatMap { Server.headers($0.id.rawValue, [":status": "200"]) })
        for _ in 0..<400 {
            try step(&harness)
            try #require(harness.connection.failure == nil, "\(harness.log.suffix(2))")
        }
        // All that's left, and all of it arrives.
        while harness.connection.hasOutput { send(&harness.connection) }
        try serve()
        #expect(position == wire.count, "whole frames")
        for tunnel in tunnels { #expect(tunnel.received == tunnel.body && tunnel.sentByteCount == tunnel.body.count) }
        // Whoever is done with everything has at least half a window open.
        for index in tunnels.indices where tunnels[index].isOpen {
            harness.connection.didConsume(tunnels[index].given - tunnels[index].consumed, on: tunnels[index].id)
        }
        while harness.connection.hasOutput { send(&harness.connection) }
        try serve()
        for tunnel in tunnels where tunnel.isOpen { #expect(tunnel.serverWindow > window / 2) }
    }

    private mutating func step(_ harness: inout ClientHarness) throws {
        let index = Int.random(in: 0..<4, using: &random), stream = tunnels[index].id
        switch Int.random(in: 0..<20, using: &random) {
        case 0..<4:
            // (After a cancellation too: it's on its way.)
            guard tunnels[index].serverWindow > 0 else { return }
            let count = Int.random(in: 1...min(tunnels[index].serverWindow, 2_000), using: &random)
            let padding = Bool.random(using: &random) ? Int.random(in: 0..<min(count, 256), using: &random) : nil
            let content = [UInt8](repeating: 65, count: count - (padding.map { $0 + 1 } ?? 0))
            tunnels[index].serverWindow -= count
            let data = if let padding { frame(0, flags: 8, stream: stream.rawValue, [UInt8(padding)] + content + [UInt8](repeating: 0, count: padding)) } else {
                frame(0, stream: stream.rawValue, content)
            }
            harness.receive(data, cut: [1, 7, .max].randomElement(using: &random)!)
            if tunnels[index].isOpen { tunnels[index].given += content.count }
        case 4..<8:
            let count = Int.random(in: 0...tunnels[index].given - tunnels[index].consumed, using: &random)
            tunnels[index].consumed += count
            harness.connection.didConsume(count, on: stream)
        case 8..<12:
            guard let framed = harness.connection.sendData(byteCount: Int.random(in: 0...40_000, using: &random), endStream: false, on: stream) else {
                #expect(!tunnels[index].isOpen)
                return
            }
            #expect(tunnels[index].isOpen)
            for _ in 0..<framed {
                tunnels[index].body.append(nextByte)
                nextByte &+= 1
            }
        case 12:
            guard tunnels[index].isOpen, Int.random(in: 0..<8, using: &random) == 0 else { return }
            if Bool.random(using: &random) { harness.connection.cancel(stream) } else {
                harness.receive(Server.reset(stream.rawValue, 8))
                tunnels[index].serverWindow = 0
            }
            tunnels[index].isOpen = false
            let left = harness.connection.framedByteCount(on: stream)
            #expect(left <= 16_384)
            tunnels[index].body.removeLast(tunnels[index].body.count - tunnels[index].sentByteCount - left)
        case 13:
            let count = UInt32.random(in: 1...20_000, using: &random)
            connectionWindow += Int(count)
            harness.receive(Server.windowUpdate(stream.rawValue, count) + Server.windowUpdate(0, count))
        case 14:
            harness.receive(frame(4, Server.setting(4, UInt32.random(in: 0...30_000, using: &random))) + Server.ping)
        default:
            for _ in 0..<Int.random(in: 1...6, using: &random) where harness.connection.hasOutput { send(&harness.connection) }
            try serve()
        }
    }

    /// Sends some of what waits.
    private mutating func send(_ connection: inout HTTP2ClientConnection) {
        let (stream, bytes) = next(connection), count = Int.random(in: 1...bytes.count, using: &random)
        wire += bytes[..<count]
        var reported = 0
        let ours = connection.didSend(count) { id, count in
            #expect(id == stream)
            reported += count
        }
        #expect(ours == reported)
        if ours > 0 { tunnels[Int(stream.rawValue / 2)].sentByteCount += ours }
    }

    private func next(_ connection: borrowing HTTP2ClientConnection) -> (HTTP2StreamID, [UInt8]) {
        let segment = connection.segment(at: 0)
        guard segment.bodyByteCount > 0 else { return (segment.stream, [UInt8](copying: segment.bytes)) }
        let tunnel = tunnels[Int(segment.stream.rawValue / 2)]
        return (segment.stream, [UInt8](copying: segment.bytes) + tunnel.body[tunnel.sentByteCount..<tunnel.sentByteCount + segment.bodyByteCount])
    }

    /// The server reads the whole frames there are.
    private mutating func serve() throws {
        while wire.count - position >= 9 {
            func word(_ start: Int, _ count: Int) -> Int { wire[(position + start)...].prefix(count).reduce(0) { $0 << 8 | Int($1) } }
            let length = word(0, 3), type = word(3, 1), stream = word(5, 4)
            guard wire.count - position >= 9 + length else { return }
            if type == 0 {
                tunnels[stream / 2].received += wire[position + 9..<position + 9 + length]
                connectionWindow -= length
                #expect(connectionWindow >= 0, "past the connection's window")
            } else if type == 8, stream != 0, tunnels[stream / 2].isOpen {
                tunnels[stream / 2].serverWindow += word(9, 4)
                #expect(tunnels[stream / 2].serverWindow <= window)
            }
            position += 9 + length
        }
    }
}
