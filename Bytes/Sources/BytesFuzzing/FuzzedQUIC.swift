import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTLS
import BytesTLSTestSupport

/// A QUIC client and a server that a fuzzer writes: functions that read an input as what that server does, and say what's wrong with what the client made of it (`nil`
/// if nothing is). `Tools/fuzz` makes targets of them; a fuzzer isn't imported here. What's kept beside them are inputs to begin with.
public enum FuzzedQUIC {
    /// A link whose client is the same each time, without the post-quantum exchange, which takes most of a handshake's time.
    private static func link(_ options: QUICTestServer.Options) -> QUICTestLink {
        QUICTestLink(options, tls: QUICTestLink.tlsConfiguration(offersPostQuantumKeyExchange: false), seed: 7)
    }

    // MARK: Frames

    /// A handshake that's been through, then the input: packets of frames, sealed as the server's own, and between them what an application does. Each packet given twice
    /// is as good as once: a client that made something else of it would take a number it knows for a new one.
    ///
    /// The first byte has the server's transport parameters, and whether what arrives is read at once. Then, over and over, a byte that's the application's turn from 0xE0 on,
    /// or else says how much of what follows is a packet's frames.
    public static func frames(_ input: RawSpan) -> String? {
        let bytes = [UInt8](copying: input)
        guard bytes.count > 4 else { return nil }
        guard let once = Course(bytes, deliveries: 1), let twice = Course(bytes, deliveries: 2) else { return "no connection" }
        if once.error != twice.error { return "each packet once: \(once.error.map { "\($0)" } ?? "fine"), twice: \(twice.error.map { "\($0)" } ?? "fine")" }
        if once.events != twice.events { return "other events when each packet comes twice" }
        return once.read == twice.read ? nil : "other bytes of a stream when each packet comes twice"
    }

    /// What a client made of the frames.
    private struct Course {
        var error: QUICConnectionError?, events: [QUICEvent], read: [UInt64: [UInt8]] = [:]

        init?(_ bytes: [UInt8], deliveries: Int) {
            var options = QUICTestServer.Options()
            let flags = bytes[0]
            options.editParameters = { parameters in
                parameters.maximumDatagramFrameSize = 65535
                if flags & 1 != 0 { parameters.reliableResets = [.current] }
            }
            let link = FuzzedQUIC.link(options), body = [UInt8](repeating: 0x42, count: 3000)
            guard link.connect() else { return nil }
            link.reads = flags & 2 != 0
            let streams = (0..<3).compactMap { _ in link.client.openStream() }
            for id in streams { _ = link.client.write(body.span.bytes, to: id) }
            link.pump()
            var position = 1, parts: [UInt64: [UInt8]] = [:]
            while position < bytes.count, link.client.error == nil {
                let turn = bytes[position]
                position += 1
                switch turn {
                case 0xF0...:
                    guard Int(turn & 3) < streams.count else { continue }
                    let id = streams[Int(turn & 3)]
                    switch turn >> 2 & 3 {
                    case 0: _ = link.client.write(body.span.bytes, to: id)
                    case 1: link.client.finish(id)
                    case 2: link.client.cancel(id, code: 1)
                    default: link.client.stopReceiving(id, code: 2)
                    }
                case 0xE8..<0xF0:
                    // Part of what's there.
                    for id in [0, 4, 8, 3, 7, 1, 5] as [UInt64] {
                        _ = link.client.read(from: QUICStreamID(rawValue: id)) { piece in
                            let count = min(piece.byteCount, 1 + Int(turn & 7) * 100)
                            parts[id, default: []] += [UInt8](copying: piece.extracting(0..<count))
                            return count
                        }
                    }
                case 0xE0..<0xE8: link.pump()
                default:
                    let count = min(1 + Int(turn) * 4, bytes.count - position)
                    guard count > 0 else { break }
                    let packet = link.server.packet(Array(bytes[position..<position + count]), level: 2)
                    for _ in 0..<deliveries { link.deliver(packet) }
                    position += count
                }
            }
            link.pump()
            (error, events) = (link.client.error, link.events)
            read = link.read.merging(parts) { $0 + $1 }
        }
    }

    public static var frameSeeds: [[UInt8]] {
        func stream(_ id: UInt8, _ offset: UInt8, _ count: Int, isFinal: Bool = false) -> [UInt8] { [0x0E | (isFinal ? 1 : 0), id, offset, UInt8(count)] + [UInt8](repeating: 0x61, count: count) }
        func packets(_ flags: UInt8, _ parts: [[UInt8]]) -> [UInt8] {
            [flags] + parts.flatMap { part -> [UInt8] in
                if part.count == 1, part[0] >= 0xE0 { return part }
                let padded = part + [UInt8](repeating: 0, count: (4 - (part.count - 1) % 4) % 4)
                return [UInt8((padded.count - 1) / 4)] + padded
            }
        }
        return [
            packets(3, [stream(0, 0, 50), stream(0, 50, 20, isFinal: true), [0xE0]]),
            packets(1, [stream(0, 100, 50), [0xE8], stream(0, 0, 100), [0xE9], stream(3, 0, 10), [0xE8], [0xE0]]),
            packets(1, [[0x04, 0, 1, 50], [0x05, 4, 1], [0x10, 0x80, 0xFF, 0xFF, 0xFF], [0x11, 0, 0x80, 0xFF, 0xFF, 0xFF], [0x12, 0x10], [0x13, 0x10]]),
            packets(1, [[0x18, 1, 0, 8] + [UInt8](repeating: 9, count: 8) + Array(1...16), [0x19, 0], [0x1A, 1, 2, 3, 4, 5, 6, 7, 8], [0x1B, 1, 2, 3, 4, 5, 6, 7, 8]]),
            packets(1, [[0x02, 5, 0, 1, 1, 0, 0], [0x03, 5, 0, 0, 2, 1, 1, 1], [0x07, 4, 1, 2, 3, 4], [0x30, 1, 2, 3], [0x31, 3, 1, 2, 3]]),
            packets(1, [[0x24, 0, 1, 20, 10], [0x06, 0, 5, 4, 0, 0, 1, 9], [0xF0], [0xF4], [0xE0], [0xF8], [0xFD], [0xE0], [0x1E], [0x1C, 1, 2, 3, 65, 66, 67]]),
        ]
    }

    // MARK: Datagrams

    /// Datagrams as they are, before, during, and after the handshake, and the server's own packets with other frames and a changed first byte. What nobody sealed changes
    /// nothing: the client still makes its connection, or keeps it (but for an answer that says which versions the server speaks, which nothing protects).
    ///
    /// The first byte says whether the handshake comes first, and whether the server asks for another with a token. Each datagram has its length and what's done to it in two.
    public static func datagrams(_ input: RawSpan) -> String? {
        let bytes = [UInt8](copying: input)
        guard bytes.count > 2 else { return nil }
        var options = QUICTestServer.Options()
        if bytes[0] & 2 != 0 { options.retryToken = [1, 2, 3] }
        let link = link(options), isConnected = bytes[0] & 1 != 0
        if isConnected { guard link.connect() else { return "no connection" } } else { link.pump() }
        var position = 1, isSealed = false
        while position + 2 < bytes.count {
            let count = min(Int(bytes[position]) << 3 | Int(bytes[position + 1] & 7), bytes.count - position - 2), change = bytes[position + 1] >> 3
            position += 2
            var datagram = Array(bytes[position..<position + count])
            if change & 1 != 0, link.server.isHandshakeComplete {
                isSealed = true
                datagram = link.server.packet([1] + datagram.prefix(900), level: 2) { $0 ^ (change & 2 != 0 ? 0x18 : 0) }
                if change & 4 != 0, datagram.count > 8 { datagram.removeLast(Int(change) % 8) }
                if change & 8 != 0 { datagram += datagram }
            }
            link.deliver(datagram)
            position += count
        }
        link.pump()
        guard !isSealed else { return nil }
        if case .versionNegotiation = link.client.error, !isConnected { return nil }
        if let error = link.client.error { return "what nobody sealed ended the connection: \(error)" }
        return link.connect() ? nil : "what nobody sealed kept the handshake from its end"
    }

    public static var datagramSeeds: [[UInt8]] {
        [
            [1, 4, 8, 1, 2, 3], [0, 8, 0, 0xC0, 0, 0, 0, 0, 8, 1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 0, 0, 1],
            [0, 8, 0, 0xF0, 0, 0, 0, 1, 0, 5, 1, 2, 3, 4, 5] + [UInt8](repeating: 7, count: 49), [1, 8, 0x0B] + [UInt8](repeating: 1, count: 30), [2, 4, 0, 1, 2],
        ]
    }

    // MARK: Handshakes

    /// The server's messages, one of them the input's (``FuzzedMessage``), transport parameters among them: in CRYPTO frames of the usual size, and in small ones.
    public static func handshake(_ input: RawSpan) -> String? {
        guard let message = FuzzedMessage(input) else { return nil }
        var ends: [String] = []
        for byteCount in [1000, 1 + Int(message.step)] {
            var options = QUICTestServer.Options()
            options.tls.requestsCertificate = message.kind == .certificateRequest
            options.asksAgain = message.asksAgain
            options.cryptoFrameByteCount = byteCount
            options.tls.edit = { message.edit($0, &$1) }
            let link = link(options)
            link.run(limit: 4000) { $0.client.isConfirmed || $0.client.error != nil }
            // (Keys that differ leave both waiting, until the time is out or this is.)
            let end = switch link.client.error {
            case nil where link.client.isConfirmed: "a connection"
            case nil, .idleTimeout: "nothing"
            case let error?: "\(error)"
            }
            ends.append(end)
        }
        // (Of a ServerHello a part is changed, which may be one of the server's key: that's another for each connection, and the same bytes may be right for one of them.)
        return message.kind == .serverHello || ends[0] == ends[1] ? nil : "in large frames: \(ends[0]), in small ones: \(ends[1])"
    }

    public static var handshakeSeeds: [[UInt8]] { FuzzedMessage.seeds + [[4, 15, 40, 4, 4, 0x80, 1, 0, 0, 5, 4, 0x80, 1, 0, 0, 0x0E, 1, 2], [0, 0, 1, 0, 9, 0, 16, 0, 5, 0, 3, 2, 104, 51]] }
}
