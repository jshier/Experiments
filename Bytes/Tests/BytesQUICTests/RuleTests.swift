import Bytes
import BytesCrypto
import BytesQUIC
import BytesQUICTestSupport
import BytesTesting
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

/// Every rule about frames and packets broken once, and the error it closes the connection with.
struct RuleTests {
    struct Rule: Sendable, CustomTestStringConvertible {
        var name: String
        var frames: [UInt8]
        var error: QUICTransportErrorCode?
        var level = 2

        init(_ name: String, _ frames: [UInt8], _ error: QUICTransportErrorCode?, level: Int = 2) {
            (self.name, self.frames, self.error, self.level) = (name, frames, error, level)
        }

        var testDescription: String { name }
    }

    /// A NEW_CONNECTION_ID frame.
    static func newID(_ sequence: UInt64, retire: UInt64, _ id: [UInt8], token: UInt8 = 0) -> [UInt8] {
        [0x18] + varint(sequence) + varint(retire) + [UInt8(id.count)] + id + [UInt8](repeating: token, count: 16)
    }

    private static let farther = varint((1 << 62) - 1)

    static let rules: [Rule] = [
        // Encodings.
        Rule("no frames", [], .protocolViolation),
        Rule("padding only", [0, 0, 0], nil),
        Rule("an unknown frame", [0x21], .frameEncodingError),
        Rule("an unknown long type", varint(0x4000), .frameEncodingError),
        Rule("a type in more bytes than it needs", [0x40, 0x01], .protocolViolation),
        Rule("a cut integer", [0x10, 0x40], .frameEncodingError),
        Rule("a cut STREAM", [0x0A, 0x00, 0x05, 1, 2], .frameEncodingError),
        Rule("a cut CRYPTO", [0x06, 0x00, 0x05, 1, 2], .frameEncodingError),
        Rule("an empty NEW_TOKEN", [0x07, 0x00], .frameEncodingError),
        Rule("a NEW_TOKEN", [0x07, 0x01, 0x05], nil),
        Rule("a cut PATH_CHALLENGE", [0x1A, 1, 2, 3], .frameEncodingError),
        Rule("a cut CONNECTION_CLOSE", [0x1C, 0x00, 0x00, 0x05, 1], .frameEncodingError),
        // Acknowledgements.
        Rule("an ACK of a packet never sent", [0x02] + varint(5000) + [0, 0, 0], .protocolViolation),
        Rule("an ACK range below 0", [0x02, 0, 0, 0, 1], .frameEncodingError),
        Rule("an ACK gap below 0", [0x02, 0, 0, 1, 0, 0, 0], .frameEncodingError),
        Rule("an ACK with fewer ranges than it says", [0x02, 0, 0, 1, 0], .frameEncodingError),
        Rule("an ACK with marks", [0x03, 0, 0, 0, 0, 1, 2, 3], nil),
        Rule("an ACK with marks cut", [0x03, 0, 0, 0, 0, 1, 2], .frameEncodingError),
        // Streams.
        Rule("data on the client's own one-way stream", [0x0A, 0x02, 1, 1], .streamStateError),
        Rule("data on a stream the client never opened", [0x0A, 0x08, 1, 1], .streamStateError),
        Rule("a server's two-way stream", [0x0A, 0x01, 1, 1], .streamLimitError),
        Rule("a stream past the limit", [0x0A] + varint(16 * 4 + 3) + [1, 1], .streamLimitError),
        Rule("the last stream allowed", [0x0A] + varint(15 * 4 + 3) + [1, 1], nil),
        Rule("data past the stream's window", [0x0E, 0x00] + varint(UInt64(QUICConfiguration().streamReceiveWindow)) + [1, 1], .flowControlError),
        Rule("data to the window's end", [0x0E, 0x00] + varint(UInt64(QUICConfiguration().streamReceiveWindow) - 1) + [1, 1], nil),
        Rule("an offset past any stream's end", [0x0E, 0x00] + farther + [1, 1], .frameEncodingError),
        Rule("data past the end", [0x0B, 0x00, 1, 1, 0x0E, 0x00, 1, 1, 1], .finalSizeError),
        Rule("another end", [0x0B, 0x00, 1, 1, 0x0B, 0x00, 2, 1, 2], .finalSizeError),
        Rule("an end before the data", [0x0A, 0x00, 3, 1, 2, 3, 0x0B, 0x00, 1, 1], .finalSizeError),
        Rule("the same end again", [0x0B, 0x00, 1, 1, 0x0B, 0x00, 1, 1], nil),
        Rule("other data at the same place", [0x0E, 0x00, 5, 2, 1, 2, 0x0E, 0x00, 5, 2, 1, 3], .protocolViolation),
        Rule("RESET_STREAM on the client's one-way stream", [0x04, 0x02, 0, 0], .streamStateError),
        Rule("RESET_STREAM before the data's end", [0x0A, 0x00, 3, 1, 2, 3, 0x04, 0x00, 0, 2], .finalSizeError),
        Rule("RESET_STREAM past the window", [0x04, 0x00, 0] + varint(1 << 40), .flowControlError),
        Rule("RESET_STREAM of an unopened stream", [0x04, 0x08, 0, 0], .streamStateError),
        Rule("RESET_STREAM twice", [0x04, 0x00, 0, 5, 0x04, 0x00, 0, 5], nil),
        Rule("RESET_STREAM twice, another size", [0x04, 0x00, 0, 5, 0x04, 0x00, 0, 6], .finalSizeError),
        Rule("STOP_SENDING on the server's one-way stream", [0x05, 0x03, 0], .streamStateError),
        Rule("STOP_SENDING on an unopened stream", [0x05, 0x08, 0], .streamStateError),
        Rule("STOP_SENDING", [0x05, 0x00, 0], nil),
        Rule("MAX_STREAM_DATA on the server's one-way stream", [0x11, 0x03, 1], .streamStateError),
        Rule("MAX_STREAM_DATA on an unopened stream", [0x11, 0x08, 1], .streamStateError),
        Rule("STREAM_DATA_BLOCKED on the client's one-way stream", [0x15, 0x02, 1], .streamStateError),
        Rule("MAX_STREAMS past 2^60", [0x12] + varint(1 << 60 + 1), .frameEncodingError),
        Rule("STREAMS_BLOCKED past 2^60", [0x16] + varint(1 << 60 + 1), .frameEncodingError),
        Rule("STREAMS_BLOCKED, DATA_BLOCKED", [0x16, 1, 0x17, 1, 0x14, 1], nil),
        // Connection IDs.
        Rule("a connection ID of no bytes", newID(1, retire: 0, []), .frameEncodingError),
        Rule("a connection ID of 21 bytes", newID(1, retire: 0, [UInt8](repeating: 1, count: 21)), .frameEncodingError),
        Rule("a connection ID retiring later ones", newID(1, retire: 2, [1]), .frameEncodingError),
        Rule("a connection ID twice", newID(1, retire: 0, [1]) + newID(2, retire: 0, [1]), .protocolViolation),
        Rule("a sequence number twice", newID(1, retire: 0, [1]) + newID(1, retire: 0, [2]), .protocolViolation),
        Rule("another reset token", newID(1, retire: 0, [1]) + newID(1, retire: 0, [1], token: 1), .protocolViolation),
        Rule("too many connection IDs", newID(1, retire: 0, [1]) + newID(2, retire: 0, [2]), .connectionIDLimitError),
        Rule("connection IDs replaced", newID(1, retire: 0, [1]) + newID(2, retire: 1, [2]) + newID(3, retire: 2, [3]), nil),
        Rule("a connection ID retired already", newID(5, retire: 5, [1]) + newID(3, retire: 0, [2]), nil),
        Rule("connection IDs without end", (1..<50).flatMap { newID($0, retire: $0, [UInt8](repeating: UInt8($0), count: 8)) }, .connectionIDLimitError),
        Rule("RETIRE_CONNECTION_ID", [0x19, 0], .protocolViolation),
        // The rest.
        Rule("PATH_RESPONSE", [0x1B, 1, 2, 3, 4, 5, 6, 7, 8], .protocolViolation),
        Rule("HANDSHAKE_DONE again", [0x1E], nil),
        Rule("CRYPTO far ahead", [0x06] + varint(1 << 17) + [1, 1], .cryptoBufferExceeded),
        Rule("a TLS KeyUpdate", [0x06, 0, 5, 24, 0, 0, 1, 0], .crypto(.unexpectedMessage)),
    ]

    @Test(arguments: rules) func rule(_ rule: Rule) {
        let link = QUICTestLink()
        #expect(link.connect())
        #expect(link.client.openStream()?.rawValue == 0 && link.client.openStream(bidirectional: false)?.rawValue == 2)
        link.client.ping()
        #expect(link.run { $0.isQuiet }) // There's a packet to acknowledge.
        let error = link.deliver(frames: rule.frames)
        guard let expected = rule.error else {
            #expect(error == nil)
            link.server.inject([0x01])
            #expect(link.run { $0.isQuiet })
            #expect(link.client.error == nil)
            return
        }
        let isTLS = expected.tlsAlertNumber != nil
        #expect(isTLS ? error == .tls(.failed(.unexpectedMessage)) : error == .protocolError(expected))
        // And the server is told.
        link.run { $0.server.closed != nil }
        #expect(link.server.closed?.code == expected.rawValue && link.server.closed?.type == 0x1C)
    }

    /// Frames that belong in 1-RTT packets only, in the handshake's.
    @Test(arguments: 0...1) func handshakeFrames(level: Int) {
        for (frames, error) in [
            ([0x0A, 0, 1, 1], QUICTransportErrorCode.protocolViolation), ([0x1E], .protocolViolation), ([0x10, 1], .protocolViolation),
            ([0x1D, 0, 0], .protocolViolation), ([0x18], .protocolViolation), ([0x21], .frameEncodingError), ([], .protocolViolation),
            ([0x02, 9, 0, 0, 0], .protocolViolation),
        ] as [([UInt8], QUICTransportErrorCode)] {
            let link = QUICTestLink()
            // Until the server's first flight is there to be sent.
            #expect(link.run { $0.server.clientParameters != nil })
            if level == 1 { #expect(link.run { $0.client.cipherSuite != nil }) }
            #expect(link.client.error == nil)
            #expect(link.deliver(frames: frames, level: level) == .protocolError(error), "\(hex(frames)) at \(level)")
        }
    }

    @Test func reservedBits() {
        for (level, bits) in [(2, [0x08, 0x10] as [UInt8]), (0, [0x04, 0x08])] {
            for bit in bits {
                let link = QUICTestLink()
                if level == 2 { #expect(link.connect()) } else { #expect(link.run { $0.server.clientParameters != nil }) }
                link.deliver(link.server.packet([0x01], level: level) { $0 | bit })
                #expect(link.client.error == .protocolError(.protocolViolation))
            }
        }
    }

    /// Many pieces with gaps between them, up to the limit and past it.
    @Test func piecesWithoutEnd() {
        let link = QUICTestLink()
        #expect(link.connect())
        _ = link.client.openStream()
        var offset: UInt64 = 1
        while link.client.error == nil, offset < 100_000 {
            var frames: [UInt8] = []
            for _ in 0..<150 {
                frames += QUICTestServer.stream(0, [7], at: offset)
                offset += 2
            }
            _ = link.deliver(frames: frames)
        }
        #expect(link.client.error == .protocolError(.internalError) && offset < 10_000)
    }

    /// Datagrams of nonsense, and of packets for others: dropped, whatever their size.
    @Test func nonsense() {
        let link = QUICTestLink()
        var random = SplitMix64(seed: 3)
        for connected in [false, true] {
            if connected { #expect(link.connect()) }
            for count in Array(0..<64) + [100, 1200, 1500] {
                for first in [0x00, 0x40, 0x80, 0xC0, 0xD0, 0xE0, 0xF0] as [UInt8] {
                    var datagram = random.bytes(count)
                    if count > 0 { datagram[0] = first | datagram[0] & 0x0F }
                    if count > 6, random.next() % 2 == 0 { datagram.replaceSubrange(1..<6, with: [0, 0, 0, 1, 0]) }
                    link.deliver(datagram)
                }
            }
            #expect(link.client.error == nil)
        }
        #expect(link.connect())
    }

    /// Packets repeated do nothing, in or out of the numbers still kept.
    @Test func replays() {
        let link = QUICTestLink()
        #expect(link.connect())
        _ = link.client.openStream()
        var packets: [[UInt8]] = []
        for number in 0..<200 {
            packets.append(link.server.packet(QUICTestServer.stream(0, [UInt8(number)], at: UInt64(number)), level: 2))
        }
        for packet in packets.reversed() + packets {
            link.deliver(packet)
        }
        _ = link.client.nextEvent()
        // What came before the 32 ranges kept is given up on, so not all of it need be there; nothing's there twice.
        #expect(link.client.error == nil)
        #expect(link.client.readableByteCount(of: QUICStreamID(rawValue: 0)) == 200)
    }

    /// Recorded exchanges with bytes changed under the encryption: any error, never a trap, and bounded work.
    static func mutate(seeds: Range<UInt64>) {
        for seed in seeds {
            var random = SplitMix64(seed: seed)
            let link = QUICTestLink()
            #expect(link.connect())
            _ = link.client.openStream()
            _ = link.client.write(SampleBytes.random(5000, seed: seed).span.bytes, to: QUICStreamID(rawValue: 0))
            link.run(limit: 8)
            let whole = rules.filter { $0.error == nil && $0.frames.first != 0 }.map(\.frames)
            for _ in 0..<60 {
                guard link.client.error == nil else { break }
                var frames: [UInt8] = []
                for _ in 0..<(1 + random.next() % 4) {
                    frames += whole[Int(random.next() % UInt64(whole.count))]
                }
                for _ in 0..<(random.next() % 4) {
                    let index = Int(random.next() % UInt64(frames.count))
                    switch random.next() % 4 {
                    case 0: frames[index] = UInt8(truncatingIfNeeded: random.next())
                    case 1: frames.remove(at: index)
                    case 2: frames.insert(contentsOf: varint(random.next() >> (2 + random.next() % 62)), at: index)
                    default: frames.removeLast(min(frames.count - 1, Int(random.next() % 5)))
                    }
                    if frames.isEmpty { frames = [0x01] }
                }
                _ = link.deliver(frames: frames)
                link.pump()
                if random.next() % 8 == 0, let timeout = link.client.nextTimeout, timeout < .max {
                    link.now = max(link.now, min(timeout, link.now + 1_000_000_000))
                    link.client.timeout(now: link.now)
                }
            }
            link.pump()
        }
    }

    @Test(arguments: 0..<8) func mutatedFrames(seed: UInt64) {
        Self.mutate(seeds: (seed * 10)..<(seed * 10 + 10))
    }

    /// The server's own flight with bytes changed in each datagram, at each step: the handshake ends one way or another.
    @Test(arguments: 0..<4) func mutatedHandshake(seed: UInt64) {
        var random = SplitMix64(seed: seed + 50)
        for _ in 0..<12 {
            var options = QUICTestServer.Options()
            let (position, value) = (random.next(), UInt8(random.next() % 255) + 1)
            let target = random.next() % 5
            if target == 0 {
                options.editEncodedParameters = { $0[Int(position % UInt64($0.count))] ^= value }
            } else {
                options.tls.edit = { type, message in
                    guard UInt64(type.rawValue) % 4 == target - 1 else { return }
                    message[Int(position % UInt64(message.count))] ^= value
                }
            }
            let link = QUICTestLink(options)
            #expect(link.run { $0.client.isConfirmed || $0.client.error != nil })
        }
    }
}

@Suite(.bulk) struct RuleBulkTests {
    @Test(arguments: 0..<32) func mutatedFrames(seed: UInt64) {
        RuleTests.mutate(seeds: (1000 + seed * 200)..<(1000 + seed * 200 + 200))
    }
}
