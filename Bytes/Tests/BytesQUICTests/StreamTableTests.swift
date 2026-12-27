import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import Testing

// A stream for each message: finding streams, their memory, whose turn it is, and streams the server opens.

/// A message of a stream's, the same each time.
private func message(_ id: UInt64, _ count: Int) -> [UInt8] { SampleBytes.random(count, seed: id &* 31 &+ 7) }

struct StreamTableTests {
    /// The table against a dictionary: numbers as they come, one that stays, removed in any order.
    @Test(arguments: 0..<8) func places(seed: UInt64) {
        var random = SplitMix64(seed: seed)
        var table = StreamIndex(seed: random.next()), model: [UInt64: Int] = [:], next: UInt64 = seed % 4
        #expect(table.place(of: 0) == nil)
        table.remove(0)
        for step in 0..<4000 {
            if random.next() % 100 < (step % 1000 < 500 ? 60 : 40) {
                table.insert(next, at: step)
                model[next] = step
                next += random.next() % 5 == 0 ? 4 << (random.next() % 40) : 4
            } else if let id = model.keys.randomElement(using: &random) {
                table.remove(id)
                table.remove(id) // Nothing.
                model[id] = nil
            }
            #expect(table.count == model.count)
            #expect(table.place(of: next) == nil && table.place(of: .max) == nil)
            if step % 50 == 0 {
                for (id, place) in model {
                    #expect(table.place(of: id) == place)
                }
            }
        }
    }

    /// Numbers chosen to meet, by someone who knows the code but not the connection's seed, don't: all in one place, each would be compared with all before it. (The limit
    /// only tells minutes from an instant.)
    @Test(.timeLimit(.minutes(1)), arguments: [0x9E37_79B9_7F4A_7C15, 0x9E37_0000_0000_0001] as [UInt64]) func chosenNumbers(multiplier: UInt64) {
        // What gives 1 with the multiplier: its multiples give small numbers, whose high bits are all 0.
        var inverse = multiplier
        for _ in 0..<5 {
            inverse &*= 2 &- multiplier &* inverse
        }
        #expect(inverse &* multiplier == 1)
        var table = StreamIndex(seed: 0x1234_5678_9ABC_DEF0)
        for number in 1...200_000 {
            table.insert(UInt64(number) &* inverse, at: number)
        }
        #expect(table.count == 200_000 && table.place(of: 200_000 &* inverse) == 200_000)
    }

    /// The ring of places: elements at the front, and moved there.
    @Test(arguments: 0..<4) func ringFront(seed: UInt64) {
        var random = SplitMix64(seed: seed), ring = Ring<UInt32>(filler: 0), model: [UInt32] = []
        if seed % 2 == 0 { ring.reserve() }
        for step in 0..<2000 as Range<UInt32> {
            switch random.next() % 6 {
            case 0, 1:
                ring.append(step)
                model.append(step)
            case 2:
                ring.prepend(step)
                model.insert(step, at: 0)
            case 3:
                let element = model.randomElement(using: &random) ?? step
                ring.moveToFront(element)
                if let index = model.firstIndex(of: element) { model.insert(model.remove(at: index), at: 0) }
            default:
                guard !model.isEmpty else { break }
                ring.removeFirst()
                model.removeFirst()
            }
            let elements = (0..<ring.count).map { ring[$0] }
            #expect(elements == model)
        }
    }

    /// A stream that goes before the others does, asked for before it has something to send or after, and the next at its place doesn't.
    @Test(arguments: [true, false], [1 << 20, 20_000]) func prioritized(isFirst: Bool, connectionWindow: Int) {
        var options = QUICTestServer.Options()
        options.connectionWindow = connectionWindow
        let link = QUICTestLink(options)
        #expect(link.connect() && link.run { $0.isQuiet })
        func received(_ id: QUICStreamID) -> Int { link.server.streams[id.rawValue]?.received.count ?? 0 }
        let others = (0..<4).map { _ in link.client.openStream()! }
        for id in others {
            #expect(link.client.write(message(id.rawValue, 60_000).span.bytes, to: id) == 60_000)
        }
        // (With the small window, the others wait for it.)
        #expect(link.run { _ in others.reduce(0) { $0 + received($1) } >= 19_000 })
        let id = link.client.openStream()!
        if isFirst { link.client.prioritize(id) }
        #expect(link.client.write(message(id.rawValue, 9000).span.bytes, to: id) == 9000)
        if !isFirst { link.client.prioritize(id) }
        link.client.finish(id)
        // What's on its way arrives before it, and nothing else but what fills its last packet.
        let before = others.reduce(0) { $0 + received($1) }, inFlight = Int(link.client.recoveryState.bytesInFlight)
        #expect(link.run { _ in received(id) == 9000 })
        let between = others.reduce(0) { $0 + received($1) } - before
        #expect(between <= inFlight + 1200, "\(between), \(inFlight)")
        #expect(link.run { $0.client.isDelivered(id) } && link.server.violations.isEmpty && link.client.error == nil)
    }

    /// The same packet by packet: it's in the very next ones, and the stream that has its place after it takes turns.
    @Test(arguments: [true, false]) func prioritizedPackets(isFirst: Bool) {
        let link = QUICTestLink()
        #expect(link.connect() && link.run { $0.isQuiet })
        func received(_ id: QUICStreamID) -> Int { link.server.streams[id.rawValue]?.received.count ?? 0 }
        for _ in 0..<2 {
            // (The first of these has the place that was the prioritized one's.)
            let others = (0..<4).map { _ in link.client.openStream()! }
            for id in others {
                #expect(link.client.write(message(id.rawValue, 5000).span.bytes, to: id) == 5000)
            }
            for _ in 0..<4 {
                _ = link.sendOne()
            }
            let counts = others.map(received)
            #expect(counts.min()! > 1000 && counts.max()! < 1300, "\(counts)")
            let id = link.client.openStream()!
            if isFirst { link.client.prioritize(id) }
            #expect(link.client.write(message(id.rawValue, 2000).span.bytes, to: id) == 2000)
            if !isFirst { link.client.prioritize(id) }
            link.client.finish(id)
            #expect(link.sendOne() > 0 && link.sendOne() > 0 && received(id) == 2000)
            for id in others {
                link.client.finish(id)
                link.server.send([], on: id.rawValue, isFinal: true)
            }
            // The last to go is the first whose place is taken.
            link.server.send([], on: id.rawValue, isFinal: false)
            #expect(link.run { link in others.allSatisfy { link.client.isDelivered($0) } && link.client.openStreamCount == 1 && link.isQuiet })
            link.server.send([], on: id.rawValue, isFinal: true)
            #expect(link.run { $0.client.openStreamCount == 0 && $0.isQuiet })
        }
        #expect(link.server.violations.isEmpty && link.client.error == nil)
    }

    @Test func ringSizes() {
        #expect([0, 1, 1024, 1025, 4096, 4097, 16384, 16385, 100_000].map(StreamRing.capacity) == [1024, 1024, 1024, 4096, 4096, 16384, 16384, 32768, 131_072])
        var pool = RingPool()
        #expect(pool.take(10).capacity == 1024 && pool.byteCount == 0)
        pool.keep(StreamRing()) // No memory: nothing.
        for needed in [1000, 4000, 16000, 200_000, 300_000] {
            pool.keep(pool.take(needed))
        }
        // (Each took the one before it, or was made; 512 KB isn't kept.)
        #expect(pool.byteCount <= 1024 + 4096 + 16384 + 262_144 && pool.byteCount >= 262_144)
        // A small one doesn't take a large one's.
        for _ in 0..<5 {
            #expect(pool.take(1).capacity <= 16384)
        }
        for _ in 0..<100 {
            var large = StreamRing()
            large.reserve(262_144, keeping: 0)
            pool.keep(large)
        }
        #expect(pool.byteCount <= RingPool.maximumByteCount)
    }

    /// Bytes stay as a ring gives way to a larger one, wherever they begin in it.
    @Test(arguments: 0..<8) func ringsGrow(seed: UInt64) throws {
        var random = SplitMix64(seed: seed), pool = RingPool()
        let data = SampleBytes.random(300_000, seed: seed)
        var send = SendBuffer(limit: 1 << 20), written = 0, sent = 0, output = [UInt8](repeating: 0, count: 1200)
        while sent < data.count {
            let count = min(data.count - written, Int(random.next() % (written < 5000 ? 700 : 40_000)))
            let needed = send.missingCapacity(for: count)
            if needed > 0 { pool.keep(send.move(to: pool.take(needed))) }
            #expect(send.missingCapacity(for: count) == 0)
            written += send.append(data.span.bytes.extracting(written..<(written + count)))
            for _ in 0..<(random.next() % 30) {
                guard let range = send.nextRange(upTo: 1200, newLimit: .max) else { break }
                output.withUnsafeMutableBytes { bytes in
                    var span = MutableRawSpan(_unsafeBytes: bytes)
                    send.send(range, into: &span, at: 0)
                }
                #expect(output[..<range.count].elementsEqual(data[Int(range.lowerBound)..<Int(range.upperBound)]))
                sent = Int(range.upperBound)
            }
            send.acknowledge(0..<(random.next() % UInt64(sent + 1)))
        }
        // The same where bytes come out of order: the ring has pieces past a gap to keep.
        var receive = ReceiveBuffer(), read: [UInt8] = []
        while read.count < data.count {
            let isNext = random.next() % 3 == 0
            let start = min(data.count, Int(receive.end) + (isNext ? 0 : Int(random.next() % 30_000)))
            let end = min(data.count, start + 1 + Int(random.next() % 1200))
            let needed = receive.missingCapacity(upTo: UInt64(end))
            if needed > 0 { pool.keep(receive.move(to: pool.take(needed))) }
            if start < end { try receive.insert(data.span.bytes.extracting(start..<end), at: UInt64(start)) }
            if random.next() % 5 == 0 {
                let count = Int(random.next() % UInt64(receive.readable.byteCount + 1))
                read.append(copying: receive.readable.extracting(first: count))
                receive.consume(count)
            }
        }
        #expect(read == data)
    }

    /// Messages on streams of their own, both ways, over networks that lose, reorder, and repeat: each arrives whole, once.
    @Test(arguments: 0..<12) func messages(seed: UInt64) {
        var options = QUICTestServer.Options(), configuration = QUICConfiguration()
        options.editParameters = { ($0.initialMaximumStreamsUnidirectional, $0.initialMaximumStreamsBidirectional) = (400, 200) }
        configuration.serverUnidirectionalStreams = 300
        if seed % 3 == 0 { (configuration.connectionReceiveWindow, options.connectionWindow) = (30_000, 30_000) }
        let network = QUICTestLink.Network(jitter: seed % 2 * 8_000_000, loss: seed * 12, duplication: seed * 10)
        let link = QUICTestLink(options, configuration, network: network, seed: seed)
        #expect(link.connect())
        var random = SplitMix64(seed: seed), sizes: [UInt64: Int] = [:], incoming: [UInt64: Int] = [:]
        for _ in 0..<300 {
            let id = link.client.openStream(bidirectional: false)!, count = Int(random.next() % (random.next() % 10 == 0 ? 9000 : 300))
            #expect(link.client.write(message(id.rawValue, count).span.bytes, to: id) == count)
            link.client.finish(id)
            sizes[id.rawValue] = count
        }
        for number in 0..<300 as Range<UInt64> {
            let id = number * 4 + 3, count = Int(random.next() % 1200)
            link.server.send(message(id, count), on: id, isFinal: true)
            incoming[id] = count
        }
        let isDone = link.run { link in
            sizes.keys.allSatisfy { link.client.isDelivered(QUICStreamID(rawValue: $0)) }
                && link.events.count { if case .streamFinished = $0 { true } else { false } } == 300
        }
        #expect(isDone && link.client.error == nil && link.server.violations.isEmpty, "\(link.server.violations)")
        for (id, count) in sizes {
            #expect(link.server.streams[id]?.received == message(id, count) && link.server.streams[id]?.isComplete == true)
        }
        for (id, count) in incoming {
            #expect(link.read[id, default: []] == message(id, count))
        }
        // All their places are free, and others take them.
        #expect(link.client.openStreamCount == 0)
        #expect(link.run { $0.isQuiet } && link.server.streamLimits[1] >= 300 + 150)
    }

    /// The highest stream allowed comes first: the others are open, cost no memory for bytes, and are as good as ever.
    @Test func highestFirst() {
        var configuration = QUICConfiguration()
        configuration.serverUnidirectionalStreams = 1000
        let link = QUICTestLink(QUICTestServer.Options(), configuration)
        #expect(link.connect())
        #expect(link.deliver(frames: QUICTestServer.stream(999 * 4 + 3, [1, 2, 3], at: 0, isFinal: true)) == nil)
        #expect(link.client.openStreamCount == 1000)
        for number in [0, 998, 500] as [UInt64] {
            #expect(link.deliver(frames: QUICTestServer.stream(number * 4 + 3, message(number, 50), at: 0, isFinal: true)) == nil)
        }
        link.pump()
        #expect(link.read[3] == message(0, 50) && link.read[2003] == message(500, 50) && link.client.openStreamCount == 996)
        // One more than allowed.
        #expect(link.deliver(frames: QUICTestServer.stream(1000 * 4 + 3, [1], at: 0)) == .protocolError(.streamLimitError))
    }

    /// Streams with much to send take turns, whatever is in their way: none waits for another's end.
    @Test(arguments: [10_000, 1 << 20]) func turns(connectionWindow: Int) {
        var options = QUICTestServer.Options()
        options.connectionWindow = connectionWindow
        let link = QUICTestLink(options)
        #expect(link.connect())
        let ids = (0..<8).map { _ in link.client.openStream()! }
        for id in ids {
            #expect(link.client.write(message(id.rawValue, 60_000).span.bytes, to: id) == 60_000)
            link.client.finish(id)
        }
        func received(_ link: QUICTestLink) -> [Int] { ids.map { link.server.streams[$0.rawValue]?.received.count ?? 0 } }
        for step in 1...7 {
            #expect(link.run { received($0).reduce(0, +) >= step * 60_000 })
            let counts = received(link)
            #expect(counts.max()! - counts.min()! <= (connectionWindow == 10_000 ? 20_000 : 6000), "\(counts)")
        }
        #expect(link.run { link in ids.allSatisfy { link.client.isDelivered($0) } })
        #expect(link.server.violations.isEmpty)
        for id in ids {
            #expect(link.server.streams[id.rawValue]?.received == message(id.rawValue, 60_000))
        }
    }

    /// IDs that are nobody's do nothing, before and after places were left.
    @Test func strangers() {
        let link = QUICTestLink()
        #expect(link.connect())
        for _ in 0..<2 {
            for id in [.max, .max - 1, 1 << 62, 5, 4000] as [UInt64] {
                let id = QUICStreamID(rawValue: id)
                #expect(link.client.write(([1] as [UInt8]).span.bytes, to: id) == 0 && link.client.readableByteCount(of: id) == 0 && link.client.isDelivered(id))
                link.client.cancel(id, code: 1)
                #expect(link.client.reset(id, code: 1, delivering: 1) == nil)
                link.client.keepReliable(first: 1, on: id)
                link.client.prioritize(id)
                link.client.finish(id)
                link.readAll(id)
            }
            let id = link.client.openStream(bidirectional: false)!
            _ = link.client.write(([1] as [UInt8]).span.bytes, to: id)
            link.client.finish(id)
            #expect(link.run { $0.client.isDelivered(id) } && link.client.openStreamCount == 0)
        }
        #expect(link.client.error == nil)
    }
}

/// Two-way streams the server opens, as WebTransport has them.
struct ServerStreamTests {
    private static func link(_ count: Int, network: QUICTestLink.Network = .init(), seed: UInt64 = 1) -> QUICTestLink {
        var options = QUICTestServer.Options(), configuration = QUICConfiguration()
        options.editParameters = { $0.initialMaximumStreamDataBidirectionalLocal = 50_000 }
        configuration.serverBidirectionalStreams = count
        return QUICTestLink(options, configuration, network: network, seed: seed)
    }

    /// The server asks on more streams than it may have open at a time, each answered: the limit goes up as they end.
    @Test(arguments: 0..<6) func answered(seed: UInt64) {
        let link = Self.link(10, network: .init(jitter: seed * 1_000_000, loss: seed * 20, duplication: seed * 20), seed: seed)
        #expect(link.connect() && link.server.clientParameters?.initialMaximumStreamsBidirectional == 10)
        link.onEvent = { link, event in
            guard case let .streamFinished(id) = event else { return }
            #expect(id.isServerInitiated && id.isBidirectional)
            let answer = message(id.rawValue + 1, 2000)
            #expect(link.client.write(answer.span.bytes, to: id) == answer.count)
            link.client.finish(id)
        }
        var next: UInt64 = 0
        let isDone = link.run { link in
            while next < 60, next < link.server.streamLimits[0] {
                link.server.send(message(next * 4 + 1, 700), on: next * 4 + 1, isFinal: true)
                next += 1
            }
            return next == 60 && (0..<60 as Range<UInt64>).allSatisfy { link.server.streams[$0 * 4 + 1]?.isComplete == true }
        }
        #expect(isDone && link.client.error == nil && link.server.violations.isEmpty)
        for number in 0..<60 as Range<UInt64> {
            #expect(link.read[number * 4 + 1] == message(number * 4 + 1, 700))
            #expect(link.server.streams[number * 4 + 1]?.received == message(number * 4 + 2, 2000))
        }
        #expect(link.run { $0.client.hasDeliveredEverything && $0.server.streamLimits[0] == 70 && $0.client.openStreamCount == 0 })
    }

    /// Reset, stopped, or refused, they make room too.
    @Test func givenUp() {
        let link = Self.link(2)
        #expect(link.connect())
        for number in 0..<20 as Range<UInt64> {
            let id = QUICStreamID(rawValue: number * 4 + 1)
            #expect(link.run { $0.server.streamLimits[0] > number })
            link.server.send([1, 2, 3], on: id.rawValue, isFinal: false)
            #expect(link.run { $0.read[id.rawValue]?.count == 3 })
            if number % 2 == 0 {
                link.client.cancel(id, code: 7)
                #expect(link.run { $0.server.streams[id.rawValue]?.resetCode == 7 && $0.server.streams[id.rawValue]?.stopCode == 7 })
            } else {
                link.server.reset(id.rawValue, code: 9, reliableSize: nil)
                link.server.inject([0x05] + varint(id.rawValue) + [8])
                #expect(link.run { $0.events.contains(.streamReset(id, code: 9, finalSize: 3)) && $0.events.contains(.streamStopped(id, code: 8, finalSize: 0)) })
            }
            #expect(link.run { $0.isQuiet })
        }
        #expect(link.client.error == nil && link.client.openStreamCount == 0 && link.server.streamLimits[0] == 22)
    }

    /// The first the client hears of one may be a limit or a STOP_SENDING.
    @Test func namedFirstByOtherFrames() {
        let link = Self.link(4)
        #expect(link.connect())
        #expect(link.deliver(frames: [0x11, 5] + varint(60_000)) == nil)
        #expect(link.client.openStreamCount == 2)
        #expect(link.client.write(([7] as [UInt8]).span.bytes, to: QUICStreamID(rawValue: 5)) == 1)
        #expect(link.deliver(frames: [0x05, 9, 3]) == nil)
        #expect(link.run { $0.server.streams[5]?.received == [7] && $0.server.streams[9]?.resetCode == 3 })
        #expect(link.deliver(frames: [0x11, 0x11, 0]) == .protocolError(.streamLimitError))
    }
}
