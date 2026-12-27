import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

// Datagrams (RFC 9221).

private func link(
    server: UInt64 = 65535, client: Int = 65535, _ network: QUICTestLink.Network = .init(), seed: UInt64 = 1, change: (inout QUICConfiguration) -> Void = { _ in }
) -> QUICTestLink {
    var options = QUICTestServer.Options(), configuration = QUICConfiguration()
    options.editParameters = { $0.maximumDatagramFrameSize = server }
    configuration.maximumDatagramFrameByteCount = client
    change(&configuration)
    return QUICTestLink(options, configuration, network: network, seed: seed)
}

/// A datagram with its number first.
private func numbered(_ number: Int, _ count: Int) -> [UInt8] {
    [UInt8(truncatingIfNeeded: number >> 8), UInt8(truncatingIfNeeded: number)] + SampleBytes.random(count, seed: UInt64(number))
}

private func number(_ datagram: [UInt8]) -> Int { Int(datagram[0]) << 8 | Int(datagram[1]) }

extension QUICTestLink {
    /// One packet of the client's into a buffer of a size, given to the server: how large it is.
    func sendOne(_ capacity: Int = 1200) -> Int {
        var buffer = [UInt8](repeating: 0, count: capacity)
        let count = buffer.withUnsafeMutableBytes { bytes in
            var span = MutableRawSpan(_unsafeBytes: bytes)
            return client.nextDatagram(into: &span, now: now)
        }
        if count > 0 { server.receive(Array(buffer[..<count]), now: now) }
        return count
    }
}

private extension QUICTestLink {
    func send(_ payload: [UInt8]) -> QUICDatagramResult { client.sendDatagram(payload.span.bytes, now: now) }

    func readDatagrams() -> [[UInt8]] {
        var datagrams: [[UInt8]] = []
        while let datagram = client.readDatagram({ [UInt8](copying: $0) }) {
            datagrams.append(datagram)
        }
        return datagrams
    }
}

struct DatagramQueueTests {
    /// Against an array: what's in it, in order, and what was dropped, for a buffer of any size.
    @Test(arguments: 0..<16) func model(seed: UInt64) {
        var random = SplitMix64(seed: seed)
        let limit = [8, 64, 1000, 4096][Int(seed % 4)]
        var queue = DatagramQueue(byteLimit: limit), model: [[UInt8]] = [], dropped: UInt64 = 0
        #expect(queue.isEmpty == true)
        for _ in 0..<3000 {
            if random.next() % 5 < 3 {
                let datagram = random.bytes(Int(random.next() % (random.next() % 4 == 0 ? UInt64(limit + 20) : 40)))
                let isTaken = queue.append(datagram.span.bytes)
                #expect(isTaken == (datagram.count <= limit & ~7))
                model.append(datagram)
                // The oldest are gone, only as many as had to be, or this one.
                let count = isTaken ? queue.count : model.count - 1
                if isTaken { model.removeFirst(model.count - count) } else { model.removeLast() }
                dropped = queue.droppedCount
            } else if !model.isEmpty {
                #expect([UInt8](copying: queue.first) == model.removeFirst())
                queue.removeFirst()
            }
            #expect(queue.count == model.count && queue.droppedCount == dropped)
            #expect(model.reduce(0) { $0 + max(8, ($1.count + 7) & ~7) } <= limit)
            if !model.isEmpty { #expect([UInt8](copying: queue.first) == model[0]) }
        }
        #expect(dropped > 0)
    }

    /// Nothing is dropped while there's room for it.
    @Test func dropsOnlyForRoom() {
        var queue = DatagramQueue(byteLimit: 800)
        for number in 0..<100 as Range<UInt8> {
            #expect(queue.append([UInt8](repeating: number, count: 8).span.bytes) == true)
        }
        #expect(queue.count == 100 && queue.droppedCount == 0)
        func append(_ count: Int, to queue: inout DatagramQueue) -> Bool { queue.append([UInt8](repeating: 9, count: count).span.bytes) }
        let isEmptyTaken = append(0, to: &queue)
        #expect(isEmptyTaken && queue.count == 100 && queue.droppedCount == 1)
        #expect([UInt8](copying: queue.first) == [UInt8](repeating: 1, count: 8))
        let isLargestTaken = append(800, to: &queue)
        #expect(isLargestTaken && queue.count == 1 && queue.droppedCount == 101)
        var none = DatagramQueue(byteLimit: 0)
        let areTaken = [append(1, to: &none), append(0, to: &none)]
        #expect(areTaken == [false, false] && none.count == 0 && none.droppedCount == 2)
    }
}

struct DatagramTests {
    /// Both ways over good networks and bad: what arrives is what was sent, at most once; nothing is sent again; streams beside them are whole.
    @Test(arguments: 0..<12) func exchange(seed: UInt64) {
        let network = QUICTestLink.Network(jitter: seed % 3 * 4_000_000, loss: seed * 15, duplication: seed * 15)
        let link = link(network, seed: seed)
        #expect(link.connect())
        var random = SplitMix64(seed: seed)
        let data = SampleBytes.random(50_000), id = link.client.openStream(bidirectional: false)!
        #expect(link.client.write(data.span.bytes, to: id) == data.count)
        link.client.finish(id)
        var sizes: [Int] = [], incoming: [[UInt8]] = []
        for index in 0..<200 {
            sizes.append(Int(random.next() % 900))
            #expect(link.send(numbered(index, sizes[index])) == .queued)
            link.server.sendDatagram(numbered(index, sizes[index]), hasLength: index % 2 == 0)
        }
        #expect(link.run { link in
            incoming += link.readDatagrams()
            return link.isQuiet && link.client.isDelivered(id) && link.client.hasDeliveredEverything
        })
        #expect(link.client.error == nil && link.server.violations.isEmpty && link.server.streams[id.rawValue]?.received == data)
        for datagrams in [incoming, link.server.receivedDatagrams] {
            #expect(datagrams.allSatisfy { $0 == numbered(number($0), sizes[number($0)]) })
            let numbers = datagrams.map(number)
            #expect(Set(numbers).count == numbers.count)
            #expect(seed == 0 ? numbers == Array(0..<200) : numbers.count > 80)
        }
        #expect(link.client.droppedIncomingDatagramCount == 0 && link.client.droppedOutgoingDatagramCount == 0)
    }

    /// As many to a packet as fit, in order.
    @Test func together() {
        let link = link()
        #expect(link.connect() && link.run { $0.isQuiet && $0.client.hasDeliveredEverything })
        let count = link.server.receivedPacketCount
        for index in 0..<30 {
            #expect(link.send(numbered(index, 98)) == .queued)
        }
        link.pump()
        #expect(link.run { $0.isQuiet })
        // (103 bytes each, 11 to a packet of 1,200.)
        #expect(link.server.receivedDatagrams.map(number) == Array(0..<30))
        #expect(link.server.receivedPacketCount == count + 3)
    }

    /// One that's lost isn't sent again; the packet that asks for an acknowledgement in its place has none.
    @Test func neverAgain() {
        let link = link()
        #expect(link.connect() && link.run { $0.isQuiet })
        #expect(link.send(numbered(1, 100)) == .queued)
        var lost = 0
        link.delay = { _, isToClient, _ in
            guard !isToClient, lost == 0 else { return 0 }
            lost += 1
            return nil
        }
        let count = link.server.receivedPacketCount
        #expect(link.run { $0.client.hasDeliveredEverything && $0.isQuiet })
        #expect(lost == 1 && link.server.receivedDatagrams.isEmpty && link.server.receivedPacketCount > count)
        #expect(link.server.frameTypes[2].contains(1))
    }

    @Test func refused() {
        let link = link(server: 0, client: 0)
        #expect(link.client.maximumDatagramPayload == nil && link.send([1]) == .unavailable)
        #expect(link.connect())
        #expect(link.client.maximumDatagramPayload == nil && link.send([1]) == .unavailable && !link.client.hasDatagrams)
        // Only one way: the server takes them, the client doesn't offer to.
        let oneWay = DatagramTests.oneWay()
        #expect(oneWay.send([]) == .queued && oneWay.send([1]) == .queued)
        #expect(oneWay.run { $0.isQuiet && $0.client.hasDeliveredEverything } && oneWay.server.receivedDatagrams == [[], [1]])
        #expect(oneWay.deliver(frames: [0x30]) == .protocolError(.protocolViolation))
        #expect(oneWay.send([1]) == .unavailable && oneWay.client.maximumDatagramPayload == nil)
    }

    private static func oneWay() -> QUICTestLink {
        let link = link(client: 0)
        #expect(link.connect())
        return link
    }

    /// The largest payload is what the server and the path allow, and one byte more is refused.
    @Test(arguments: [2, 3, 65, 66, 67, 68, 500, 1170, 1171, 65535] as [UInt64]) func largest(server: UInt64) throws {
        let link = link(server: server)
        #expect(link.connect())
        let payload = link.client.maximumDatagramPayload, maximum = try #require(payload)
        #expect(maximum <= Int(server) - 2 && maximum <= 1200 - 30 && maximum >= min(Int(server) - 5, 1170) && maximum >= 0)
        for hasAcknowledgement in [false, true] {
            #expect(link.run { $0.isQuiet })
            if hasAcknowledgement { _ = link.deliver(frames: [0x01]) }
            let payload = SampleBytes.random(maximum)
            #expect(link.send(payload) == .queued && link.send(payload + [0]) == .tooLarge)
            #expect(link.run { $0.client.hasDeliveredEverything && $0.isQuiet })
            #expect(link.server.receivedDatagrams.last == payload)
        }
        #expect(link.server.receivedDatagrams.count == 2 && link.server.violations.isEmpty, "\(link.server.violations)")
    }

    /// The largest follows the path: up as larger packets get through, and down again, when what waits and is too large is dropped.
    @Test func pathSizes() {
        let link = link { $0.maximumDatagramByteCount = 4096 }
        #expect(link.connect())
        let id = link.client.openStream(bidirectional: false)!
        func upload() {
            _ = link.client.write(SampleBytes.random(400_000).span.bytes, to: id)
            #expect(link.run { $0.client.hasDeliveredEverything })
        }
        upload()
        #expect(link.client.maximumDatagramPayload == 4096 - 30)
        let payload = SampleBytes.random(4066)
        #expect(link.send(payload) == .queued && link.run { $0.server.receivedDatagrams == [payload] })
        // The path gets narrower.
        link.network.maximumDatagram = 1300
        upload()
        for _ in 0..<5 {
            #expect(link.send(SampleBytes.random(link.client.maximumDatagramPayload!)) == .queued)
        }
        _ = link.client.write(SampleBytes.random(100_000).span.bytes, to: id)
        #expect(link.send([1, 2]) == .queued)
        #expect(link.run { $0.client.hasDeliveredEverything && $0.isQuiet })
        #expect(link.server.receivedDatagrams.last == [1, 2])
        #expect(link.client.maximumDatagramPayload! < 1300 && link.server.violations.isEmpty && link.client.error == nil)
    }

    /// Dropped at once where the driver's buffer is smaller than the path's packets: it would wait forever.
    @Test func smallBuffer() {
        let link = link { $0.maximumDatagramByteCount = 4096 }
        #expect(link.connect())
        let id = link.client.openStream(bidirectional: false)!
        _ = link.client.write(SampleBytes.random(400_000).span.bytes, to: id)
        #expect(link.run { $0.client.hasDeliveredEverything && $0.isQuiet })
        #expect(link.send(SampleBytes.random(3000)) == .queued && link.send([5]) == .queued)
        #expect(link.client.maximumDatagramPayload! > 3000)
        while link.sendOne(1200) > 0 {}
        #expect(link.server.receivedDatagrams == [[5]] && link.client.droppedOutgoingDatagramCount == 1)
        // From then on it's refused, as long as buffers are like that.
        #expect(link.send(SampleBytes.random(3000)) == .tooLarge && link.client.maximumDatagramPayload! < 1200)
        let largest = SampleBytes.random(link.client.maximumDatagramPayload!)
        #expect(link.send(largest) == .queued && link.sendOne(1200) > 0 && link.server.receivedDatagrams.last == largest)
        #expect(link.run { $0.isQuiet } && link.send(SampleBytes.random(3000)) == .queued)
    }

    /// Datagrams alone have larger packets looked for too, once there are enough that could use them.
    @Test func growsWithoutStreams() {
        let link = link { $0.maximumDatagramByteCount = 1452 }
        #expect(link.connect())
        for _ in 0..<400 {
            #expect(link.send(SampleBytes.random(100)) == .queued && link.run { $0.isQuiet })
        }
        #expect(link.largestSent == 1200)
        let before = link.client.maximumDatagramPayload!
        for _ in 0..<60 {
            #expect(link.send(SampleBytes.random(1100)) == .queued && link.run { $0.isQuiet })
        }
        #expect(link.client.maximumDatagramPayload! == before + 252 && link.largestSent == 1452)
        #expect(link.server.receivedDatagrams.count == 460 && link.server.violations.isEmpty)
    }

    /// Those that waited too long are dropped as the next packet is made, by the driver's clock; without a limit none is.
    @Test(arguments: [0, 1000]) func age(maximum: UInt64) {
        let link = link { $0.maximumDatagramAge = maximum }
        #expect(link.connect() && link.run { $0.isQuiet })
        for number in 0..<4 {
            #expect(link.send(numbered(number, 1000)) == .queued)
            link.now += 500
        }
        #expect(link.client.waitingDatagramCount == 4)
        // 2000, 1500, 1000, and 500 old.
        while link.sendOne() > 0 {}
        let isLimited = maximum > 0
        #expect(link.server.receivedDatagrams.map(number) == Array((isLimited ? 2 : 0)..<4))
        #expect(link.client.waitingDatagramCount == 0 && link.client.droppedOutgoingDatagramCount == (isLimited ? 2 : 0))
        // A clock that's a little behind makes none old.
        #expect(link.send([1, 2]) == .queued)
        link.now -= 100
        #expect(link.sendOne() > 0 && link.server.receivedDatagrams.last == [1, 2])
    }

    /// Taken back, they're neither sent nor dropped, and others go.
    @Test func removed() {
        let link = link()
        #expect(link.connect() && link.run { $0.isQuiet })
        link.client.removeAllDatagrams()
        for number in 0..<300 {
            #expect(link.send(numbered(number, 1000)) == .queued)
        }
        let dropped = link.client.droppedOutgoingDatagramCount
        #expect(link.client.waitingDatagramCount == 300 - Int(dropped))
        link.client.removeAllDatagrams()
        #expect(link.client.waitingDatagramCount == 0 && link.sendOne() == 0 && link.client.hasDeliveredEverything)
        #expect(link.send([1, 2]) == .queued && link.sendOne() > 0 && link.server.receivedDatagrams == [[1, 2]])
        #expect(link.client.droppedOutgoingDatagramCount == dropped)
    }

    /// A driver that sends once for each packet that comes sends datagrams of every size, and stream data beside them, though there's something to acknowledge each time.
    /// (After two, the acknowledgement is always due.)
    @Test(arguments: [100, 1100, 1160, 1170], [1, 2]) func onePacketATurn(count: Int, packets: Int) {
        for (hasStream, step) in [(false, 1_000_000), (true, 1_000_000), (false, 30_000_000), (true, 30_000_000)] as [(Bool, UInt64)] {
            let link = link { $0.maximumDatagramByteCount = 1200 }
            #expect(link.connect() && link.run { $0.isQuiet })
            let id = link.client.openStream(bidirectional: false)!
            if hasStream { _ = link.client.write(SampleBytes.random(200_000).span.bytes, to: id) }
            for _ in 0..<50 {
                #expect(link.send(SampleBytes.random(count)) == .queued)
            }
            for _ in 0..<40 {
                link.now += step
                for _ in 0..<packets {
                    #expect(link.deliver(frames: [0x01]) == nil)
                }
                _ = link.sendOne()
                while let datagram = link.server.nextDatagram(now: link.now) {
                    link.deliver(datagram)
                }
            }
            let datagrams = link.server.receivedDatagrams.count, bytes = link.server.streams[id.rawValue]?.received.count ?? 0
            #expect(datagrams >= 13 && (!hasStream || bytes > 13_000), "\(datagrams), \(bytes)")
            #expect(link.server.violations.isEmpty && link.client.error == nil)
        }
    }

    /// The largest only fits a packet alone. What there is to acknowledge waits for another packet if it can; if it can't, it goes with a stream's data, and the datagram
    /// has the next packet.
    @Test func largestBesideAcknowledgements() {
        let link = link { $0.maximumDatagramByteCount = 1200 }
        #expect(link.connect() && link.run { $0.isQuiet })
        // The packets of the handshake's end are acknowledged first.
        link.now += 1_000_000_000
        #expect(link.sendOne() < 100)
        let id = link.client.openStream(bidirectional: false)!, payload = SampleBytes.random(1170)
        _ = link.client.write(SampleBytes.random(100_000).span.bytes, to: id)
        for _ in 0..<10 {
            #expect(link.send(payload) == .queued)
        }
        func received() -> Int { link.server.streams[id.rawValue]?.received.count ?? 0 }
        #expect(link.deliver(frames: [0x01]) == nil)
        #expect(link.sendOne() > 1170 && link.server.receivedDatagrams == [payload] && received() == 0)
        #expect(link.sendOne() > 1170 && link.server.receivedDatagrams.count == 1) // The stream's turn.
        let first = received()
        #expect(first > 1000)
        // (Two, so that the acknowledgement is due.)
        #expect(link.deliver(frames: [0x01]) == nil && link.deliver(frames: [0x01]) == nil)
        #expect(link.sendOne() > 1170 && link.server.receivedDatagrams.count == 1 && received() > first + 1000)
        #expect(link.sendOne() > 1170 && link.server.receivedDatagrams == [payload, payload])
    }

    /// Beside a stream that always has more, large datagrams get their share, and so does the stream, though there's something to acknowledge all the time.
    @Test(arguments: [100, 1000, 1170]) func fairness(count: Int) {
        let link = link(.init(delay: 1_000_000)) { $0.maximumDatagramByteCount = 1200 }
        #expect(link.connect())
        let id = link.client.openStream(bidirectional: false)!, data = SampleBytes.random(300_000)
        let payload = SampleBytes.random(count)
        #expect(link.client.write(data.span.bytes, to: id) == data.count)
        while link.send(payload) == .queued, link.client.droppedOutgoingDatagramCount == 0 {}
        #expect(link.run { link in
            _ = link.send(payload)
            link.server.inject([0x01]) // Something to acknowledge, all the time.
            return link.server.streams[id.rawValue]?.received.count ?? 0 >= 150_000
        })
        let datagrams = link.server.receivedDatagrams.count * count
        #expect((60_000...260_000).contains(datagrams), "\(datagrams)")
        #expect(link.server.violations.isEmpty && link.client.error == nil)
    }

    /// They wait for the congestion window like everything else, and the oldest go when too many do.
    @Test func congestion() {
        let link = link { $0.datagramSendBuffer = 100_000 }
        #expect(link.connect() && link.run { $0.isQuiet })
        for index in 0..<200 {
            #expect(link.send(numbered(index, 998)) == .queued)
        }
        #expect(link.client.droppedOutgoingDatagramCount == 100)
        link.pump()
        let recovery = link.client.recoveryState
        #expect(recovery.bytesInFlight <= recovery.window && recovery.bytesInFlight > recovery.window / 2 && !link.client.hasDeliveredEverything)
        #expect(link.run { $0.client.hasDeliveredEverything && $0.isQuiet })
        #expect(link.server.receivedDatagrams.map(number) == Array(100..<200))
    }

    /// Unread ones are bounded, the oldest dropped; what arrived can be read after the end; a reader that throws loses nothing.
    @Test func unread() {
        let link = link { $0.datagramReceiveBuffer = 8000 }
        #expect(link.connect())
        for index in 0..<20 {
            _ = link.deliver(frames: QUICTestServer.datagram(numbered(index, 998)))
        }
        #expect(link.client.droppedIncomingDatagramCount == 12 && link.client.hasDatagrams)
        #expect(throws: BytesError.invalidValue) {
            _ = try link.client.readDatagram { (_: RawSpan) throws(BytesError) in throw .invalidValue }
        }
        link.client.close(code: 0, now: link.now)
        #expect(link.readDatagrams().map(number) == Array(12..<20) && !link.client.hasDatagrams)
    }

    /// Frames at the limit offered, past it, and cut at every byte.
    @Test func frames() {
        func error(_ frames: [UInt8], limit: Int = 100) -> QUICConnectionError? {
            let link = link(client: limit)
            #expect(link.connect())
            return link.deliver(frames: frames)
        }
        let payload = [UInt8](repeating: 7, count: 97)
        #expect(error([0x31, 0x40, 97] + payload) == nil)
        #expect(error([0x31, 0x40, 98] + payload + [7]) == .protocolError(.protocolViolation))
        #expect(error([0x30] + payload + [7, 7]) == nil)
        #expect(error([0x30] + payload + [7, 7, 7]) == .protocolError(.protocolViolation))
        #expect(error([0x30]) == nil && error([0x31, 0]) == nil && error([0x30], limit: 1) == nil)
        #expect(error([0x31, 0, 0x31, 1, 5, 0x30, 1, 2]) == nil)
        for limit in [0, 100] {
            let whole = QUICTestServer.datagram([1, 2, 3, 4, 5])
            for count in 1..<whole.count {
                #expect(error(Array(whole[..<count]), limit: limit) == .protocolError(limit == 0 ? .protocolViolation : .frameEncodingError), "\(count)")
            }
        }
        // Not in the handshake's packets, offered or not.
        for limit in [0, 100] {
            let link = link(client: limit)
            #expect(link.run { $0.server.clientParameters != nil })
            #expect(link.deliver(frames: [0x30, 1], level: 0) == .protocolError(.protocolViolation))
        }
    }
}

/// What a connection offers, and what a later one holds the server to.
struct ExtensionParameterTests {
    /// With nothing new asked for, the ClientHello's parameters are what they always were.
    @Test func defaults() {
        let link = QUICTestLink()
        #expect(link.connect())
        #expect(link.server.encodedClientParameters == [
            0x01, 0x04, 0x80, 0x00, 0x75, 0x30, 0x03, 0x02, 0x48, 0x00, 0x04, 0x04, 0x83, 0x00, 0x00, 0x00, 0x05, 0x04, 0x81, 0x80, 0x00, 0x00,
            0x07, 0x04, 0x81, 0x80, 0x00, 0x00, 0x09, 0x01, 0x10, 0x0C, 0x00, 0x0F, 0x00,
        ])
    }

    @Test func offered() {
        var configuration = QUICConfiguration()
        configuration.maximumDatagramFrameByteCount = 65535
        configuration.reliableResets = [.current, .draft07]
        let link = QUICTestLink(QUICTestServer.Options(), configuration)
        #expect(link.connect())
        #expect(link.server.encodedClientParameters.suffix(17) == [
            0x20, 0x04, 0x80, 0x00, 0xFF, 0xFF, 0x1D, 0x00, 0xC0, 0x17, 0xF7, 0x58, 0x6D, 0x2C, 0xB5, 0x71, 0x00,
        ])
        #expect(link.server.clientParameters?.maximumDatagramFrameSize == 65535 && link.server.clientParameters?.reliableResets == [.current, .draft07])
    }

    /// Either number with a value is an error.
    @Test(arguments: [[0x1D, 0x01, 0x00], [0xC0, 0x17, 0xF7, 0x58, 0x6D, 0x2C, 0xB5, 0x71, 0x01, 0x01], [0x20, 0x00], [0x20, 0x02, 0x05, 0x05], [0x1D, 0, 0x1D, 0]] as [[UInt8]])
    func malformed(bytes: [UInt8]) {
        var options = QUICTestServer.Options()
        options.editEncodedParameters = { $0 += bytes }
        let link = QUICTestLink(options)
        #expect(!link.connect() && link.client.error == .protocolError(.transportParameterError))
    }

    /// What a server promised the connection before it can't lower where it takes early data, if this one uses it. And nothing of either extension goes in 0-RTT packets.
    @Test(arguments: [true, false], 0..<8) func remembered(isTaken: Bool, variant: Int) throws {
        let isUsed = variant < 4, change = variant % 4
        var tls = QUICTestLink.tlsConfiguration(offersPostQuantumKeyExchange: false), configuration = QUICConfiguration()
        (tls.requestsTickets, tls.offersEarlyData) = (true, true)
        if isUsed { (configuration.maximumDatagramFrameByteCount, configuration.reliableResets) = (1000, .current) }
        var options = QUICTestServer.Options()
        options.editParameters = { ($0.maximumDatagramFrameSize, $0.reliableResets) = (1000, .draft07) }
        let first = QUICTestLink(options, configuration, tls: tls)
        #expect(first.connect())
        var ticket = TestServer.Ticket()
        ticket.earlyData = .max
        let kept = first.server.give(ticket)
        #expect(first.run { $0.client.hasTickets })
        let tickets = first.client.takeTickets(at: first.now)
        #expect(try tls.resume(#require(tickets.first), now: first.now))
        options.tls.sessions = [kept]
        options.acceptsEarlyData = isTaken
        options.editParameters = { parameters in
            // The same, the reset's other number, no resets, smaller datagrams.
            parameters.maximumDatagramFrameSize = change == 3 ? 999 : 1000
            parameters.reliableResets = change == 2 ? [] : change == 1 ? .current : .draft07
        }
        let link = QUICTestLink(options, configuration, tls: tls)
        let id = link.client.openStream(bidirectional: false)!, data = SampleBytes.random(3000)
        #expect(link.client.supportsReliableReset == isUsed)
        #expect(link.client.sendDatagram(data.span.bytes, now: link.now) == .unavailable && link.client.maximumDatagramPayload == nil)
        _ = link.client.write(data.span.bytes, to: id)
        #expect(link.client.reset(id, code: 77, delivering: 2500) == (isUsed ? 2500 : 0))
        link.run { $0.client.error != nil || $0.client.isConfirmed && $0.client.isDelivered(id) && $0.isQuiet }
        #expect(link.server.violations.isEmpty, "\(link.server.violations)")
        guard !(isTaken && isUsed && change >= 2) else {
            #expect(link.client.error == .protocolError(.protocolViolation))
            return
        }
        #expect(link.client.error == nil && link.server.streams[id.rawValue]?.resetCode == 77 && link.server.streams[id.rawValue]?.isResetComplete == true)
        let isReliable = isUsed && change != 2
        #expect(link.server.streams[id.rawValue]?.reliableSize == (isReliable ? 2500 : 0))
        if isReliable { #expect(link.server.streams[id.rawValue]!.received.prefix(2500) == data.prefix(2500)) }
        #expect(link.send([1]) == .queued && link.run { $0.server.receivedDatagrams == [[1]] })
    }
}

/// What the protocol above needs beside the datagrams themselves.
struct DatagramUseTests {
    /// A header and a payload from two places are one datagram.
    @Test func twoParts() {
        let link = link()
        #expect(link.connect())
        let header: [UInt8] = [1, 2, 3], payload = SampleBytes.random(700, seed: 9), maximum = link.client.maximumDatagramPayload!
        #expect(link.client.sendDatagram(header.span.bytes, payload.span.bytes, now: link.now) == .queued)
        #expect(link.client.sendDatagram(header.span.bytes, RawSpan(), now: link.now) == .queued)
        #expect(link.client.sendDatagram(RawSpan(), payload.span.bytes, now: link.now) == .queued)
        let large = [UInt8](repeating: 0, count: maximum - 2)
        #expect(link.client.sendDatagram(header.span.bytes, large.span.bytes, now: link.now) == .tooLarge)
        #expect(link.client.sendDatagram(header.span.bytes, large.span.bytes.extracting(droppingFirst: 1), now: link.now) == .queued)
        #expect(link.run { $0.server.receivedDatagrams.count == 4 })
        #expect(link.server.receivedDatagrams.prefix(3) == [header + payload, header, payload])
    }

    /// The room said to be there is: a datagram of that size drops none, and one byte more does.
    @Test(arguments: [0, 1]) func room(excess: Int) {
        for seed in UInt64(0)..<200 {
            var random = SplitMix64(seed: seed)
            var queue = DatagramQueue(byteLimit: 800)
            for _ in 0..<Int(random.next() % 30) {
                if random.next() % 3 == 0, !queue.isEmpty { queue.removeFirst() }
                let count = min(Int(random.next() % 200), queue.freeByteCount)
                guard queue.freeByteCount > 0 else { continue }
                #expect(queue.append([UInt8](repeating: 0, count: count).span.bytes) == true)
            }
            let before = queue.count, room = queue.freeByteCount
            guard before > 0, room + excess <= 800, room > 0 else { continue }
            #expect(queue.append([UInt8](repeating: 0, count: room + excess).span.bytes) == true)
            #expect((queue.droppedCount > 0) == (excess > 0), "seed \(seed)")
        }
    }

    /// A stream given up here is over once the server's final size is known, which is told: by a reset, by an end, or at once.
    @Test func discardedStreams() {
        let link = link()
        #expect(link.connect())
        link.reads = false
        for (id, isFinal) in [(3, false), (7, false), (11, true)] as [(UInt64, Bool)] {
            #expect(link.deliver(frames: QUICTestServer.stream(id, [1, 2, 3, 4, 5], at: 0, isFinal: isFinal)) == nil)
        }
        #expect(link.client.stopReceiving(QUICStreamID(rawValue: 3), code: 1) == nil && link.client.stopReceiving(QUICStreamID(rawValue: 7), code: 1) == nil)
        #expect(link.client.stopReceiving(QUICStreamID(rawValue: 11), code: 1) == 5)
        #expect(link.deliver(frames: QUICTestServer.reset(3, code: 1, finalSize: 9, reliableSize: nil)) == nil)
        #expect(link.deliver(frames: QUICTestServer.stream(7, [6, 7], at: 5, isFinal: true)) == nil)
        link.pump()
        let sizes = link.events.compactMap { if case let .streamDiscarded(id, size) = $0 { [id.rawValue, size] } else { nil } }
        #expect(sizes == [[3, 9], [7, 7]] && link.client.openStreamCount == 0)
    }
}
