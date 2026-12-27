import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTesting
import BytesTestSupport
import Testing

// Streams reset but for their first bytes (RESET_STREAM_AT, draft-ietf-quic-reliable-stream-reset-11).

private func link(
    server: QUICReliableResets = .current, client: QUICReliableResets = .current, _ network: QUICTestLink.Network = .init(), seed: UInt64 = 1,
    change: (inout QUICTestServer.Options, inout QUICConfiguration) -> Void = { _, _ in }
) -> QUICTestLink {
    var options = QUICTestServer.Options(), configuration = QUICConfiguration()
    options.editParameters = { ($0.reliableResets, $0.initialMaximumStreamsUnidirectional) = (server, 100) }
    configuration.reliableResets = client
    configuration.serverUnidirectionalStreams = 100
    change(&options, &configuration)
    return QUICTestLink(options, configuration, network: network, seed: seed)
}

private func reset(_ id: UInt64, _ code: UInt64, _ finalSize: UInt64, _ reliableSize: UInt64?) -> [UInt8] {
    QUICTestServer.reset(id, code: code, finalSize: finalSize, reliableSize: reliableSize)
}

private extension QUICTestLink {
    /// A few steps, as long as something is on its way: time doesn't pass to the idle timeout.
    func step(_ random: inout SplitMix64, upTo count: UInt64) {
        for _ in 0..<(random.next() % count) {
            pump()
            guard !isQuiet else { return }
            run(limit: 1)
        }
    }
}

struct ReliableResetTests {
    // MARK: - Receiving

    /// Frames in a row on a server's stream, and what they come to: the bytes read, the reset's code once it's told, or the connection's error.
    struct Case: Sendable, CustomTestStringConvertible {
        var name: String
        var frames: [[UInt8]]
        var read: [UInt8] = []
        var code: UInt64?
        var error: QUICTransportErrorCode?

        var testDescription: String { name }
    }

    private static func data(_ range: Range<Int>, isFinal: Bool = false) -> [UInt8] {
        QUICTestServer.stream(3, range.map(UInt8.init), at: UInt64(range.lowerBound), isFinal: isFinal)
    }

    private static func bytes(_ count: Int) -> [UInt8] { (0..<count).map(UInt8.init) }

    static let cases = [
        Case(name: "after its bytes", frames: [data(0..<9), reset(3, 5, 9, 9)], read: bytes(9), code: 5),
        Case(name: "before its bytes", frames: [reset(3, 5, 9, 4), data(0..<4)], read: bytes(4), code: 5),
        Case(name: "before some, and no more than them", frames: [data(0..<2), reset(3, 5, 9, 4), data(2..<9)], read: bytes(4), code: 5),
        Case(name: "bytes missing", frames: [data(0..<2), reset(3, 5, 9, 4), data(3..<9)], read: bytes(2)),
        Case(name: "the end of them first", frames: [data(3..<9), reset(3, 5, 9, 4), data(0..<1), data(1..<3)], read: bytes(4), code: 5),
        Case(name: "nothing to wait for", frames: [data(0..<2), reset(3, 5, 9, 0)], read: bytes(2), code: 5),
        Case(name: "nothing at all", frames: [reset(3, 5, 0, 0)], code: 5),
        Case(name: "fewer than were read", frames: [data(0..<7), reset(3, 5, 9, 4)], read: bytes(7), code: 5),
        Case(name: "lowered", frames: [reset(3, 5, 9, 8), data(0..<3), reset(3, 5, 9, 3)], read: bytes(3), code: 5),
        Case(name: "lowered below what was read", frames: [data(0..<3), reset(3, 5, 9, 8), reset(3, 5, 9, 1)], read: bytes(3), code: 5),
        Case(name: "raised, which is an older one", frames: [reset(3, 5, 9, 3), reset(3, 5, 9, 8), data(0..<3)], read: bytes(3), code: 5),
        Case(name: "the same twice", frames: [reset(3, 5, 9, 3), reset(3, 5, 9, 3), data(0..<9)], read: bytes(3), code: 5),
        Case(name: "then a plain one", frames: [reset(3, 5, 9, 8), data(0..<3), reset(3, 5, 9, nil)], read: bytes(3), code: 5),
        Case(name: "after a plain one", frames: [reset(3, 5, 9, nil), reset(3, 5, 9, 8), data(0..<8)], code: 5),
        Case(name: "after the end", frames: [data(0..<9, isFinal: true), reset(3, 5, 9, 4)], read: bytes(9)),
        Case(name: "between the end and the bytes", frames: [data(5..<9, isFinal: true), reset(3, 5, 9, 4), data(0..<5)], read: bytes(4), code: 5),
        Case(name: "the end after it", frames: [reset(3, 5, 9, 4), data(0..<9, isFinal: true)], read: bytes(4), code: 5),
        Case(name: "more than its size", frames: [reset(3, 5, 9, 10)], error: .frameEncodingError),
        Case(name: "another size", frames: [reset(3, 5, 9, 4), reset(3, 5, 10, 4)], error: .finalSizeError),
        Case(name: "another size, plain", frames: [reset(3, 5, 9, 4), reset(3, 5, 8, nil)], error: .finalSizeError),
        Case(name: "another end", frames: [reset(3, 5, 9, 4), data(0..<8, isFinal: true)], error: .finalSizeError),
        Case(name: "bytes past its size", frames: [reset(3, 5, 9, 4), data(0..<10)], error: .finalSizeError),
        Case(name: "a size before the bytes", frames: [data(0..<9), reset(3, 5, 8, 4)], error: .finalSizeError),
        Case(name: "another code", frames: [reset(3, 5, 9, 4), reset(3, 6, 9, 4)], error: .streamStateError),
        Case(name: "another code, plain", frames: [reset(3, 5, 9, 4), reset(3, 6, 9, nil)], error: .streamStateError),
        Case(name: "another code, both plain", frames: [reset(3, 5, 9, nil) + reset(3, 6, 9, nil)], error: .streamStateError),
        Case(name: "other bytes", frames: [reset(3, 5, 9, 4), data(1..<2), QUICTestServer.stream(3, [0, 9], at: 0)], error: .protocolViolation),
        Case(name: "past the stream's limit", frames: [reset(3, 5, 25 << 20, 4)], error: .flowControlError),
        Case(name: "on the client's one-way stream", frames: [reset(2, 5, 9, 4)], error: .streamStateError),
        Case(name: "on an unopened stream", frames: [reset(8, 5, 9, 4)], error: .streamStateError),
        Case(name: "past the last stream", frames: [reset(403, 5, 9, 4)], error: .streamLimitError),
    ]

    @Test(arguments: cases, [true, false]) func received(_ item: Case, readsBetween: Bool) {
        let link = link()
        #expect(link.connect())
        link.reads = readsBetween
        _ = link.client.openStream(bidirectional: false)
        for frames in item.frames {
            _ = link.deliver(frames: frames)
            if item.error == nil { link.pump() }
        }
        #expect(link.client.error == item.error.map { .protocolError($0) })
        guard item.error == nil else { return }
        let id = QUICStreamID(rawValue: 3), size: UInt64 = item.name == "nothing at all" ? 0 : 9
        let told = QUICEvent.streamReset(id, code: item.code ?? 0, finalSize: size)
        if !readsBetween {
            // The reset waits for a reader who comes late, and nothing past the reliable bytes is there for him then.
            let isWaiting = !link.events.contains(told)
            var late: [UInt8] = []
            QUICTestLink.readAll(&link.client, id, into: &late)
            #expect(isWaiting == !late.isEmpty || item.code == nil)
            #expect(late.count <= item.read.count && late == Self.bytes(late.count))
            link.pump()
        } else {
            #expect(link.read[3, default: []] == item.read)
        }
        #expect(link.events.contains(told) == (item.code != nil))
        #expect(link.events.count { if case .streamReset = $0 { true } else { false } } <= 1)
        let isOver = item.code != nil || item.name == "after the end"
        #expect(link.client.openStreamCount == (isOver ? 1 : 2))
        link.server.inject([0x01])
        #expect(link.run { $0.isQuiet } && link.client.error == nil)
    }

    /// Not offered, it's a frame like any unknown one, and a plain reset's code may change as it always could.
    @Test func notOffered() {
        for (frames, error) in [(reset(3, 5, 9, 4), QUICTransportErrorCode.frameEncodingError), (reset(3, 5, 9, nil) + reset(3, 6, 9, nil), nil)] {
            let link = link(client: [])
            #expect(link.connect() && link.server.clientParameters?.reliableResets == [])
            #expect(link.deliver(frames: frames) == error.map { .protocolError($0) })
        }
        let handshake = link()
        #expect(handshake.run { $0.server.clientParameters != nil })
        #expect(handshake.deliver(frames: reset(3, 5, 9, 4), level: 0) == .protocolError(.protocolViolation))
    }

    /// Cut at every byte.
    @Test func truncated() {
        let whole = reset(3, 500, 70_000, 65)
        for count in 1..<whole.count {
            let link = link()
            #expect(link.connect())
            #expect(link.deliver(frames: Array(whole[..<count])) == .protocolError(.frameEncodingError), "\(count)")
        }
    }

    /// Final sizes count against the connection's window, once, and come back when the stream is over, read or not.
    @Test func windows() {
        let link = link { _, configuration in
            (configuration.streamReceiveWindow, configuration.connectionReceiveWindow) = (4000, 6000)
        }
        #expect(link.connect())
        for round in 0..<30 as Range<UInt64> {
            let id = round * 4 + 3
            link.reads = round % 3 != 0
            let frames = QUICTestServer.stream(id, SampleBytes.random(300), at: 0)
            _ = link.deliver(frames: round % 2 == 0 ? frames + reset(id, 1, 4000, 200) : reset(id, 1, 4000, 200) + frames)
            // Nothing past the limit, with the whole size counted while it lasts.
            if round == 9 {
                #expect(link.client.readableByteCount(of: QUICStreamID(rawValue: id)) == 200)
            }
            #expect(link.client.error == nil, "\(round)")
            if round % 3 == 0 { link.client.stopReceiving(QUICStreamID(rawValue: id), code: 1) }
            #expect(link.run { $0.isQuiet })
        }
        #expect(link.client.error == nil && link.client.openStreamCount == 0 && link.server.violations.isEmpty)
        // Two at once are too many.
        _ = link.deliver(frames: reset(31 * 4 + 3, 1, 4000, 200))
        #expect(link.deliver(frames: reset(32 * 4 + 3, 1, 4000, 200)) == .protocolError(.flowControlError))
    }

    // MARK: - Sending

    /// The bytes up to the reliable size arrive over any network, then or before the reset, whichever the server is given first; what comes after them
    /// isn't sent again.
    @Test(arguments: 0..<24) func sent(seed: UInt64) {
        let network = QUICTestLink.Network(jitter: seed % 4 * 3_000_000, loss: seed * 10, duplication: seed * 10)
        let link = link(server: seed % 2 == 0 ? .current : .draft07, client: seed % 3 == 0 ? [.current, .draft07] : .current, network, seed: seed) { options, _ in
            if seed % 4 == 3 { (options.streamWindow, options.connectionWindow) = (3000, 7000) }
        }
        #expect(link.connect() && link.client.supportsReliableReset)
        var random = SplitMix64(seed: seed), expected: [(id: QUICStreamID, data: [UInt8], reliable: Int)] = []
        for number in 0..<40 {
            if number == 20 { link.step(&random, upTo: 40) }
            let id = link.client.openStream(bidirectional: number % 2 == 0)!, data = SampleBytes.random(Int(random.next() % 9000), seed: UInt64(number))
            #expect(link.client.write(data.span.bytes, to: id) == data.count)
            if random.next() % 3 == 0 { link.client.finish(id) }
            if random.next() % 2 == 0 { link.step(&random, upTo: 20) }
            guard !link.client.isDelivered(id) else { continue }
            var reliable = min(data.count, Int(random.next() % 9000))
            #expect(link.client.reset(id, code: UInt64(number), delivering: reliable)! >= UInt64(reliable))
            #expect(link.client.write(([1] as [UInt8]).span.bytes, to: id) == 0)
            // Lowered, or not raised.
            for _ in 0..<(random.next() % 3) {
                if random.next() % 2 == 0 { link.step(&random, upTo: 10) }
                guard !link.client.isDelivered(id) else { break }
                let other = Int(random.next() % 9000)
                link.client.reset(id, code: 1000, delivering: other)
                reliable = min(reliable, other)
            }
            expected.append((id, data, reliable))
            link.client.stopReceiving(id, code: 0)
        }
        #expect(link.run { link in expected.allSatisfy { link.client.isDelivered($0.id) } && link.client.hasDeliveredEverything })
        #expect(link.client.error == nil && link.server.violations.isEmpty, "\(link.server.violations)")
        for (id, data, reliable) in expected {
            guard let stream = link.server.streams[id.rawValue] else {
                Issue.record("Nothing of \(id) arrived, of \(data.count), \(reliable) reliable")
                continue
            }
            #expect(stream.isResetComplete && stream.resetCode == id.rawValue / 4 * 2 + (id.isBidirectional ? 0 : 1) && stream.reliableSize == reliable, "\(id)")
            #expect(stream.received.prefix(reliable) == data.prefix(reliable))
        }
    }

    /// The code and final size don't change, and only what has to arrive is sent again.
    @Test func resent() {
        let link = link()
        #expect(link.connect() && link.run { $0.isQuiet })
        let id = link.client.openStream(bidirectional: false)!, data = SampleBytes.random(5000)
        _ = link.client.write(data.span.bytes, to: id)
        // All of it goes and is lost.
        link.delay = { _, isToClient, _ in isToClient ? 0 : nil }
        link.pump()
        link.delay = nil
        #expect(link.client.reset(id, code: 9, delivering: 1500) == 5000)
        #expect(link.run { $0.client.isDelivered(id) })
        let stream = link.server.streams[id.rawValue]!
        #expect(stream.received == Array(data.prefix(1500)) && stream.finalSize == 5000 && stream.reliableSize == 1500 && stream.resetCode == 9)
        #expect(link.client.openStreamCount == 0 && link.server.violations.isEmpty)
    }

    /// More than the server's limits allow has to arrive: the reset is said once they do.
    @Test func blocked() {
        let link = link { options, _ in (options.streamWindow, options.connectionWindow) = (1000, 1500) }
        #expect(link.connect())
        let id = link.client.openStream(bidirectional: false)!, data = SampleBytes.random(20_000)
        _ = link.client.write(data.span.bytes, to: id)
        #expect(link.client.reset(id, code: 9, delivering: 12_000) == 12_000)
        #expect(link.run { $0.client.isDelivered(id) } && link.server.violations.isEmpty)
        #expect(link.server.streams[id.rawValue]?.received == Array(data.prefix(12_000)) && link.server.streams[id.rawValue]?.finalSize == 12_000)
    }

    /// STOP_SENDING lets go of the rest; so does a plain reset. The code stays.
    @Test(arguments: [true, false]) func letGo(byServer: Bool) {
        let link = link { options, _ in options.streamWindow = 1000 }
        #expect(link.connect())
        // (The server's window stays shut: its MAX_STREAM_DATA are lost.)
        let id = link.client.openStream(bidirectional: false)!
        _ = link.client.write(SampleBytes.random(400).span.bytes, to: id)
        #expect(link.run { $0.isQuiet })
        _ = link.client.write(SampleBytes.random(9000).span.bytes, to: id)
        #expect(link.client.reset(id, code: 9, delivering: 9000) == 9000 && link.client.isDelivered(id) == false)
        link.pump()
        var size: UInt64?
        if byServer { _ = link.deliver(frames: [0x05, UInt8(id.rawValue), 4]) } else { size = link.client.reset(id, code: 5) }
        #expect(link.run { $0.client.isDelivered(id) } && link.server.violations.isEmpty)
        let stream = link.server.streams[id.rawValue]!
        #expect(stream.resetCode == 9 && stream.reliableSize == 0 && stream.finalSize! < 9000)
        // The sender gave up itself, but doesn't know that it ends sooner.
        #expect(size == (byServer ? nil : UInt64(stream.finalSize!)))
        #expect(link.events.contains(.streamStopped(id, code: 4, finalSize: UInt64(stream.finalSize!))) == byServer)
    }

    /// A stream's header arrives whatever ends the stream, and however much more was sent or lost; without the extension it's a plain reset.
    @Test(arguments: ["reset", "less reliable", "more reliable", "stopped", "stopped after a reset", "cancelled"], [true, false])
    func kept(end: String, isOffered: Bool) {
        let link = link(client: isOffered ? .current : [])
        #expect(link.connect() && link.run { $0.isQuiet })
        let id = link.client.openStream()!, data = SampleBytes.random(3000)
        _ = link.client.write(data.span.bytes, to: id)
        link.client.keepReliable(first: 4, on: id)
        // All of it goes and is lost.
        link.delay = { _, isToClient, _ in isToClient ? 0 : nil }
        link.pump()
        link.delay = nil
        var size: UInt64?
        switch end {
        case "reset": size = link.client.reset(id, code: 9)
        case "less reliable": size = link.client.reset(id, code: 9, delivering: 2)
        case "more reliable": size = link.client.reset(id, code: 9, delivering: 100)
        case "cancelled": size = link.client.cancel(id, code: 9)
        case "stopped after a reset":
            size = link.client.reset(id, code: 9, delivering: 2000)
            fallthrough
        default:
            #expect(link.deliver(frames: [0x05, UInt8(id.rawValue), 9]) == nil)
            link.pump()
            #expect(link.events.contains(.streamStopped(id, code: 9, finalSize: 3000)) == (size == nil))
            size = 3000
        }
        #expect(size == 3000 && link.run { $0.client.isDelivered(id) } && link.server.violations.isEmpty)
        let stream = link.server.streams[id.rawValue]!, reliable = isOffered ? end == "more reliable" ? 100 : 4 : 0
        #expect(stream.resetCode == 9 && stream.finalSize == 3000 && stream.reliableSize == reliable && stream.received.prefix(reliable) == data.prefix(reliable))
        #expect(link.client.reset(id, code: 1) == nil)
    }

    /// A server's reset between looking at bytes and consuming them takes them away: that's no fault of the client's.
    @Test(arguments: [nil, 0, 2, 5]) func consumedAfterReset(reliable: UInt64?) {
        let link = link()
        #expect(link.connect())
        link.reads = false
        let id = QUICStreamID(rawValue: 3)
        #expect(link.deliver(frames: QUICTestServer.stream(3, [1, 2, 3, 4, 5], at: 0)) == nil)
        #expect(link.client.readableByteCount(of: id) == 5)
        #expect(link.deliver(frames: reset(3, 7, 5, reliable)) == nil)
        link.client.consume(5, from: id)
        link.client.consume(5, from: id)
        link.pump()
        #expect(link.events.contains(.streamReset(id, code: 7, finalSize: 5)) && link.client.openStreamCount == 0)
        link.client.consume(5, from: id) // Over.
        // One given up here, the same.
        let second = QUICStreamID(rawValue: 7)
        #expect(link.deliver(frames: QUICTestServer.stream(7, [1, 2, 3, 4, 5], at: 0)) == nil)
        link.client.stopReceiving(second, code: 1)
        link.client.consume(5, from: second)
        #expect(link.run { $0.isQuiet } && link.client.error == nil)
    }

    /// To a server that doesn't offer it, and from a client that didn't ask for it: plain resets.
    @Test(arguments: [true, false]) func fallsBack(asks: Bool) {
        let link = link(server: asks ? [] : .current, client: asks ? .current : [])
        #expect(link.connect() && !link.client.supportsReliableReset)
        let id = link.client.openStream()!
        _ = link.client.write(([1, 2, 3] as [UInt8]).span.bytes, to: id)
        #expect(link.client.reset(id, code: 9, delivering: 3) == 0)
        #expect(link.run { $0.server.streams[0]?.resetCode == 9 } && !link.server.frameTypes[2].contains(0x24) && link.server.frameTypes[2].contains(4))
    }

    // MARK: - Everything at once

    /// The server resets streams of its own over bad networks: what has to be read is, then the reset is told, once.
    @Test(arguments: 0..<16) func fromServer(seed: UInt64) {
        let network = QUICTestLink.Network(jitter: seed % 4 * 3_000_000, loss: seed * 14, duplication: seed * 14)
        let link = link(network, seed: seed)
        #expect(link.connect())
        var random = SplitMix64(seed: seed), sizes: [UInt64: (data: [UInt8], reliable: Int, count: Int)] = [:]
        for number in 0..<60 as Range<UInt64> {
            let id = number * 4 + 3, data = SampleBytes.random(Int(random.next() % 6000), seed: id)
            link.server.send(data, on: id, isFinal: false)
            if random.next() % 2 == 0 { link.step(&random, upTo: 12) }
            let reliable = Int(random.next() % 6000)
            link.server.reset(id, code: number, reliableSize: reliable)
            sizes[id] = (data, min(data.count, reliable), data.count)
        }
        #expect(link.run(limit: 50_000) { $0.client.error != nil || $0.events.count { if case .streamReset = $0 { true } else { false } } == 60 && $0.isQuiet })
        let error = link.client.error, count = link.client.openStreamCount
        #expect(error == nil && link.server.violations.isEmpty && count == 0, "\(String(describing: error))\(link.server.violations) \(count)")
        guard error == nil else { return }
        for (id, (data, reliable, sent)) in sizes {
            let read = link.read[id, default: []]
            #expect(read.count >= reliable && read == Array(data.prefix(read.count)), "\(id)")
            let size = link.events.lazy.compactMap { event -> UInt64? in
                if case .streamReset(QUICStreamID(rawValue: id), code: id / 4, finalSize: let size) = event { size } else { nil }
            }.first
            #expect(size.map { $0 >= reliable && $0 >= read.count && $0 <= sent } == true, "\(id)")
        }
    }

    /// Frames of both extensions, whole and changed, in any order: any error, never a trap.
    static func mutate(seeds: Range<UInt64>) {
        for seed in seeds {
            var random = SplitMix64(seed: seed)
            let link = link { options, configuration in
                options.editParameters = { ($0.reliableResets, $0.maximumDatagramFrameSize) = (.current, 1 + seed % 3000) }
                (configuration.maximumDatagramFrameByteCount, configuration.datagramReceiveBuffer) = (400, 1000)
                (configuration.serverBidirectionalStreams, configuration.streamReceiveWindow) = (10, 3000)
            }
            #expect(link.connect())
            for _ in 0..<150 {
                guard link.client.error == nil else { break }
                let id = [0, 1, 2, 3, 5, 7][Int(random.next() % 6)] as UInt64, size = random.next() % 40
                var frames: [UInt8] = switch random.next() % 8 {
                case 0: reset(id, id, 40, size)
                case 1: reset(id, id, 40, nil)
                case 2, 3: QUICTestServer.stream(id, SampleBytes.random(40)[Int(size)...], at: size, isFinal: random.next() % 4 == 0)
                case 4: QUICTestServer.stream(id, SampleBytes.random(40)[..<Int(size)], at: 0)
                case 5: [0x05] + varint(id) + [1]
                default: QUICTestServer.datagram(random.bytes(Int(random.next() % 300)), hasLength: random.next() % 2 == 0)
                }
                if random.next() % 12 == 0 { frames[Int(random.next() % UInt64(frames.count))] = UInt8(truncatingIfNeeded: random.next()) }
                if random.next() % 40 == 0 { frames.removeLast(frames.count / 2) }
                _ = link.deliver(frames: frames)
                switch random.next() % 10 {
                case 0: if let id = link.client.openStream(bidirectional: random.next() % 2 == 0) { _ = link.client.write(random.bytes(2000).span.bytes, to: id) }
                case 1: link.client.reset(QUICStreamID(rawValue: id), code: 1, delivering: Int(random.next() % 3000))
                case 2: link.client.cancel(QUICStreamID(rawValue: id), code: 2)
                case 3: _ = link.client.sendDatagram(random.bytes(Int(random.next() % 1200)).span.bytes, now: link.now)
                case 4: _ = link.client.readDatagram { $0.byteCount }
                case 5: link.reads.toggle()
                case 6: link.step(&random, upTo: 7)
                default: link.pump()
                }
            }
            link.run { $0.isQuiet }
        }
    }

    @Test(arguments: 0..<16) func mutated(seed: UInt64) {
        Self.mutate(seeds: (seed * 20)..<(seed * 20 + 20))
    }
}

@Suite(.bulk) struct ReliableResetBulkTests {
    @Test(arguments: 0..<32) func mutated(seed: UInt64) {
        ReliableResetTests.mutate(seeds: (1000 + seed * 200)..<(1200 + seed * 200))
    }
}
