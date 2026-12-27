import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import Testing

/// When what waits to be sent goes, and when those who wait to write are told.
@Suite struct SendingRuleTests {
    private static func hasHandshakePacket(_ datagram: [UInt8]) -> Bool {
        var rest = datagram
        while !rest.isEmpty, let header = QUICTestServer.header(rest) {
            if case .handshake = header.type { return true }
            rest.removeFirst(header.end)
        }
        return false
    }

    /// The client's Finished is lost, and the probe that repeats it; the next, a PING, is acknowledged. Then the Finished has to go again, though the window is full of data that
    /// the server can't read before it has it.
    @Test(arguments: [0, 100_000]) func finishedPassesFullWindow(byteCount: Int) {
        var options = QUICTestServer.Options()
        options.retransmissionTimeout = 10_000_000_000
        let link = QUICTestLink(options, network: .init(delay: 5_000_000))
        link.sendsOnlyWhenWoken = true
        var handshakes = 0
        link.delay = { datagram, isToClient, _ in
            guard !isToClient, Self.hasHandshakePacket(datagram) else { return 0 }
            handshakes += 1
            return handshakes <= 2 ? nil : 0
        }
        var id: QUICStreamID?
        link.onEvent = { link, event in
            guard event == .established, byteCount > 0 else { return }
            id = link.client.openStream()
            _ = link.client.write(SampleBytes.random(byteCount).span.bytes, to: id!)
        }
        let start = link.now
        link.run(limit: 100_000) { $0.client.error != nil || $0.client.isConfirmed && (id == nil || $0.server.streams[0]?.received.count == byteCount) }
        #expect(link.client.error == nil && link.client.isConfirmed)
        #expect(link.now - start < 1_000_000_000)
    }

    /// Uploads that share the connection's buffer: whoever waits for room is told once there's enough to be worth it, not by every acknowledgement.
    @Test(arguments: [4, 10]) func wakesAreWorthIt(count: Int) {
        var options = QUICTestServer.Options()
        options.editParameters = { $0.initialMaximumStreamsBidirectional = 200 }
        (options.streamWindow, options.connectionWindow, options.acknowledgedPacketCount, options.acknowledgementDelay) = (10 << 20, 100 << 20, 2, 25_000_000)
        var configuration = QUICConfiguration()
        (configuration.connectionSendBuffer, configuration.maximumConnectionSendBuffer) = (1 << 20, 1 << 20)
        let link = QUICTestLink(options, configuration, network: .init(delay: 500_000)), size = 8_000_000 / count
        link.sendsOnlyWhenWoken = true
        #expect(link.connect())
        let data = SampleBytes.random(size, seed: 1)
        var written: [QUICStreamID: Int] = [:], wakes = 0, small = 0
        func fill(_ id: QUICStreamID) -> Int {
            let taken = link.client.write(data.span.bytes.extracting(written[id, default: 0]..<size), to: id)
            written[id, default: 0] += taken
            if written[id] == size { link.client.finish(id) }
            return taken
        }
        for _ in 0..<count { _ = fill(link.client.openStream()!) }
        link.onEvent = { _, event in
            guard case let .streamWritable(id) = event, written[id]! < size else { return }
            wakes += 1
            if fill(id) < 8192, written[id] != size { small += 1 }
        }
        #expect(link.run { link in written.keys.allSatisfy { link.client.isDelivered($0) } })
        #expect(wakes < 1000 && small * 4 <= wakes, "\(wakes) wakes, \(small) for little")
    }

    /// The server's limits hold the data back, not the buffer: a larger one would only keep more.
    @Test(arguments: [true, false]) func buffersDoNotGrowForServerLimits(isConnection: Bool) {
        var options = QUICTestServer.Options(), configuration = QUICConfiguration()
        options.editParameters = { $0.initialMaximumStreamsBidirectional = 200 }
        (options.streamWindow, options.connectionWindow) = isConnection ? (100 << 20, 100_000) : (100_000, 100 << 20)
        (configuration.connectionSendBuffer, configuration.maximumConnectionSendBuffer) = (1 << 20, 64 << 20)
        let link = QUICTestLink(options, configuration, network: .init(delay: 5_000_000))
        #expect(link.connect())
        let data = SampleBytes.random(500_000, seed: 1)
        var written: [QUICStreamID: Int] = [:], largest = 0
        func fill(_ id: QUICStreamID) {
            written[id, default: 0] += link.client.write(data.span.bytes.extracting(written[id, default: 0]..<data.count), to: id)
            if written[id] == data.count { link.client.finish(id) }
        }
        for _ in 0..<60 { fill(link.client.openStream()!) }
        link.onEvent = { _, event in if case let .streamWritable(id) = event { fill(id) } }
        #expect(link.run { link in
            largest = max(largest, link.client.sendBuffer.limit)
            return written.keys.allSatisfy { link.client.isDelivered($0) }
        })
        #expect(largest <= (isConnection ? 1 : 4) << 20, "\(largest)")
    }

    /// An urgent message goes at once if the window has room for it, though a transfer's data waits for more of it to open.
    @Test func urgentMessageIsNotHeld() {
        var options = QUICTestServer.Options(), configuration = QUICConfiguration()
        (options.streamWindow, options.connectionWindow, options.acknowledgedPacketCount, options.acknowledgementDelay) = (10 << 20, 100 << 20, 2, 25_000_000)
        (configuration.streamSendBuffer, configuration.connectionSendBuffer) = (4 << 20, 16 << 20)
        let link = QUICTestLink(options, configuration, network: .init(delay: 20_000_000))
        link.sendsOnlyWhenWoken = true
        #expect(link.connect())
        let large = link.client.openStream()!, small = link.client.openStream()!
        link.client.prioritize(small)
        _ = link.client.write(SampleBytes.random(3_000_000).span.bytes, to: large)
        var count = 0, late = 0
        let isDone = link.run { link in
            if link.client.recoveryState.isHolding, link.client.recoveryState.maySend {
                #expect(link.client.write(([7] as [UInt8]).span.bytes, to: small) == 1)
                link.isWoken = true
                link.pump()
                count += 1
                if link.client.hasUnsentData(on: small) { late += 1 }
            }
            return link.server.streams[large.rawValue]?.received.count == 3_000_000
        }
        #expect(isDone)
        #expect(count > 5 && late == 0, "\(late) of \(count) waited")
    }

    /// The size of what the server sent counts against limits above QUIC too: it's told once, whichever way and however often the stream is given up.
    @Test func finalSizeIsToldOnce() {
        let link = QUICTestLink()
        #expect(link.connect())
        let stopped = link.client.openStream()!, cancelled = link.client.openStream()!
        for id in [stopped, cancelled] {
            #expect(link.client.write(([1] as [UInt8]).span.bytes, to: id) == 1)
            // Its end, past a gap.
            #expect(link.deliver(frames: QUICTestServer.stream(id.rawValue, [1, 2, 3], at: 5, isFinal: true)) == nil)
        }
        while link.client.nextEvent() != nil {}
        #expect(link.client.stopReceiving(stopped, code: 1) == 8)
        #expect(link.client.stopReceiving(stopped, code: 1) == nil)
        #expect(link.client.cancel(cancelled, code: 1) == 0) // (Nothing of this side's was sent yet.)
        var told: [QUICEvent] = []
        while let event = link.client.nextEvent() { told.append(event) }
        #expect(told == [.streamDiscarded(cancelled, finalSize: 8)])
    }
}
