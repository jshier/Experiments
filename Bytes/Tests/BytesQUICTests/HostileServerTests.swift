import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

/// What the review of 2026-12-23 found, each as the server (or somebody else) that shows it.
struct HostileServerTests {
    /// Anyone who hits the client's port can send this: a long header with an ID of theirs, too short to be a packet. It has no effect.
    @Test func aShortInitialNamesNoServer() {
        let link = QUICTestLink()
        link.pump()
        link.deliver([0xC0, 0, 0, 0, 1, 0, 8] + [UInt8](repeating: 0x66, count: 8) + [0, 5] + [UInt8](repeating: 0, count: 5))
        let isBelieved = link.client.hasReceivedPacket
        #expect(!isBelieved)
        #expect(link.connect())
    }

    /// An empty frame's offset says how far a stream goes, not that its bytes are here.
    @Test func anEmptyFrameBringsNoBytes() throws {
        var buffer = ReceiveBuffer()
        try buffer.insert(([1] as [UInt8]).span.bytes, at: 0)
        try buffer.insert(RawSpan(), at: 8 << 20 - 1)
        try buffer.insert(([3] as [UInt8]).span.bytes, at: 2)
        try buffer.insert(([2] as [UInt8]).span.bytes, at: 1)
        #expect([UInt8](copying: buffer.readable) == [1, 2, 3] && buffer.highest == 8 << 20 - 1)
        // The same through a connection, on a stream and in the handshake, whose first keys are no secret.
        let link = QUICTestLink()
        #expect(link.connect())
        link.reads = false
        let id = link.client.openStream()!.rawValue
        #expect(link.deliver(frames: QUICTestServer.stream(id, [1], at: 0)) == nil)
        #expect(link.deliver(frames: QUICTestServer.stream(id, [], at: UInt64(QUICConfiguration().streamReceiveWindow) - 1, isFinal: true)) == nil)
        #expect(link.deliver(frames: QUICTestServer.stream(id, [2], at: 100)) == nil)
        let early = QUICTestLink()
        #expect(early.run { $0.server.clientParameters != nil })
        #expect(early.deliver(frames: QUICTestServer.crypto([1], at: 1), level: 0) == nil)
        #expect(early.deliver(frames: QUICTestServer.crypto([], at: 65000), level: 0) == nil)
        #expect(early.deliver(frames: QUICTestServer.crypto([1], at: 3), level: 0) == nil)
    }

    /// What arrives on a stream after it was stopped is dropped, and the connection's window gets it back.
    @Test func lateDataIsCredited() {
        var configuration = QUICConfiguration()
        (configuration.streamReceiveWindow, configuration.connectionReceiveWindow) = (4000, 6000)
        let link = QUICTestLink(QUICTestServer.Options(), configuration)
        #expect(link.connect())
        link.reads = false
        for round in 0..<20 {
            let id = link.client.openStream()!
            #expect(link.deliver(frames: QUICTestServer.stream(id.rawValue, [1], at: 0)) == nil)
            link.client.stopReceiving(id, code: 1)
            for piece in 0..<3 {
                #expect(link.deliver(frames: QUICTestServer.stream(id.rawValue, [UInt8](repeating: 1, count: 1000), at: UInt64(1 + piece * 1000))) == nil, "\(round)")
            }
            link.pump()
        }
        #expect(link.client.error == nil)
    }

    /// A server that checks a path wants a full-sized answer (RFC 9000 §8.2.2).
    @Test func pathResponsesArePadded() {
        let link = QUICTestLink()
        #expect(link.connect())
        link.run { $0.isQuiet }
        link.largestSent = 0
        #expect(link.deliver(frames: [0x1A, 1, 2, 3, 4, 5, 6, 7, 8]) == nil)
        link.pump()
        #expect(link.largestSent >= 1200)
    }

    /// A list of versions that names this client's, wherever, doesn't answer it (RFC 9000 §6.2).
    @Test(arguments: [0, 63, 64, 200]) func versionsWithOurs(place: Int) {
        let link = QUICTestLink()
        // (The server has the first packet; its answer is on the way.)
        #expect(link.run { $0.server.originalDestination != nil })
        let id = link.server.originalDestination!
        var packet: [UInt8] = [0x80, 0, 0, 0, 0, 0, UInt8(id.count)] + id
        for index in 0..<220 { packet += index == place ? [0, 0, 0, 1] : [0x0A, 0x0A, 0x0A, UInt8(index)] }
        link.deliver(packet)
        #expect(link.client.error == nil)
    }

    /// The timeout as it's kept: never under three probe timeouts, whatever the server says.
    @Test func idleTimeoutHasAFloor() {
        var options = QUICTestServer.Options()
        options.editParameters = { $0.maximumIdleTimeout = 1 }
        let link = QUICTestLink(options)
        #expect(link.connect())
        let timeout = link.client.idleTimeout
        #expect(timeout > 10_000_000)
    }

    /// Many pieces cost what they weigh: finding a frame's place isn't a walk through all of them.
    @Test func scatteredPieces() throws {
        var buffer = ReceiveBuffer()
        for index in (0..<4000).reversed() {
            try buffer.insert(([UInt8(truncatingIfNeeded: index)] as [UInt8]).span.bytes, at: UInt64(2 * index + 1))
        }
        for index in 0..<4000 {
            try buffer.insert(([0xFF] as [UInt8]).span.bytes, at: UInt64(2 * index))
            #expect(buffer.end == UInt64(2 * index + 2))
        }
    }

    /// A HelloRetryRequest, on a clean network and a bad one, with a Retry before it and without.
    @Test(arguments: 0..<16 as Range<UInt64>) func helloRetryRequest(seed: UInt64) {
        var options = QUICTestServer.Options()
        options.asksAgain = true
        options.tls.group = .secp384r1
        options.tls.cookie = [1, 2, 3]
        if seed % 2 == 1 { options.retryToken = [9, 9, 9] }
        let link = QUICTestLink(options, network: seed < 8 ? .init() : .init(jitter: 3_000_000, loss: 200), seed: seed)
        #expect(link.connect())
        #expect(link.server.violations.isEmpty)
    }
}

/// Packet numbers left out on purpose, and servers that acknowledge them (RFC 9000 §21.4).
struct SkippedNumberTests {
    /// Uploads until a number has been left out and a few more were sent.
    private func linkPastSkip(seed: UInt64) -> QUICTestLink {
        let link = QUICTestLink(seed: seed)
        #expect(link.connect())
        let id = link.client.openStream()!, bytes = SampleBytes.random(1 << 20, seed: seed)
        var written = 0
        let hasSkipped = link.run { link in
            written += link.client.write(bytes.span.bytes.extracting(written...), to: id)
            return link.client.skippedPacketCount == 1 && link.client.nextPacketNumber > link.client.skippedPacketNumber + 3
        }
        #expect(hasSkipped && link.client.error == nil)
        return link
    }

    private func acknowledgement(_ ranges: Range<UInt64>...) -> [UInt8] {
        var numbers = NumberRanges()
        for range in ranges { numbers.insert(range) }
        return QUICTestServer.acknowledgement(numbers)
    }

    @Test(arguments: 0..<8 as Range<UInt64>) func acknowledgingAllIsALie(seed: UInt64) {
        let link = linkPastSkip(seed: seed)
        #expect(link.deliver(frames: acknowledgement(0..<link.client.nextPacketNumber)) == .protocolError(.protocolViolation))
    }

    /// The lie comes second: nothing of the frame is believed, the true range before it neither.
    @Test func lieInALaterRange() {
        let link = linkPastSkip(seed: 1), skipped = link.client.skippedPacketNumber
        let outstanding = link.client.recoveryState.bytesInFlight
        #expect(outstanding > 0)
        #expect(link.deliver(frames: acknowledgement(skipped..<(skipped + 1), (skipped + 2)..<link.client.nextPacketNumber)) == .protocolError(.protocolViolation))
        let afterwards = link.client.recoveryState.bytesInFlight
        #expect(afterwards == outstanding)
    }

    @Test func honestRangesAroundIt() {
        let link = linkPastSkip(seed: 1), skipped = link.client.skippedPacketNumber
        #expect(link.deliver(frames: acknowledgement(0..<skipped, (skipped + 1)..<link.client.nextPacketNumber)) == nil)
    }

    /// Every gap in what arrives on a clean network is a number left out, one at a time.
    @Test(arguments: 0..<4 as Range<UInt64>) func onlyThoseAreMissing(seed: UInt64) {
        let link = QUICTestLink(seed: seed)
        #expect(link.connect())
        let id = link.client.openStream()!, bytes = SampleBytes.random(3 << 20, seed: seed)
        var written = 0
        link.run { link in
            written += link.client.write(bytes.span.bytes.extracting(written...), to: id)
            return written == bytes.count && link.client.hasDeliveredEverything
        }
        let count = link.client.skippedPacketCount, missing = link.server.missingNumbers
        #expect(link.client.error == nil && count >= 2)
        #expect(missing.count == count && missing.last == link.client.skippedPacketNumber)
    }

    /// Keys updated as often as acknowledgements allow: numbers are left out around updates.
    @Test(arguments: 0..<24 as Range<UInt64>) func withKeyUpdates(seed: UInt64) {
        let link = QUICTestLink(seed: seed)
        link.client.keyUpdateInterval = 1 + seed % 6
        var updateCount = 0, phase = link.server.receivePhase
        #expect(link.connect())
        let id = link.client.openStream()!, bytes = SampleBytes.random(1 << 20, seed: seed)
        var written = 0
        link.run { link in
            if link.server.receivePhase != phase { (updateCount, phase) = (updateCount + 1, link.server.receivePhase) }
            written += link.client.write(bytes.span.bytes.extracting(written...), to: id)
            return written == bytes.count && link.client.hasDeliveredEverything
        }
        let count = link.client.skippedPacketCount
        #expect(link.client.error == nil && link.server.violations.isEmpty && written == bytes.count && count > 0)
        #expect(updateCount >= 3, "\(updateCount)")
    }
}
