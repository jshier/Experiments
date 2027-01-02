import Bytes
import BytesCrypto
import BytesQUIC
import BytesQUICTestSupport
import BytesTesting
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

/// Bytes for a stream's number and size, the same each time.
private func body(_ seed: UInt64, _ count: Int) -> [UInt8] { SampleBytes.random(count, seed: seed &* 77 &+ 5) }

/// A QUIC integer.
func varint(_ value: UInt64) -> [UInt8] {
    var bytes: [UInt8] = []
    bytes.append(value, as: .quic)
    return bytes
}

/// The server answers each finished request with a body of its own.
private func answer(_ link: QUICTestLink, _ sizes: [UInt64: Int], _ answered: inout Set<UInt64>) {
    for (id, size) in sizes where !answered.contains(id) && link.server.streams[id]?.isComplete == true {
        answered.insert(id)
        link.server.send(body(id + 1000, size), on: id, isFinal: true)
    }
}

/// Writes all of `bytes` as the stream takes it, then its end.
private struct Upload {
    var id: QUICStreamID
    var bytes: [UInt8]
    var written = 0
    var isFinished = false

    mutating func advance(_ link: QUICTestLink) {
        guard !isFinished else { return }
        written += link.client.write(bytes.span.bytes.extracting(written...), to: id)
        guard written == bytes.count else { return }
        link.client.finish(id)
        isFinished = true
    }
}

/// Requests and answers of the given sizes on streams side by side, over `link`: true if all arrived whole.
private func transfer(_ link: QUICTestLink, upload: Int, download: Int, streams: Int) -> Bool {
    guard link.connect() else { return false }
    var uploads: [Upload] = [], sizes: [UInt64: Int] = [:], answered: Set<UInt64> = []
    let firstEvent = link.events.count
    for _ in 0..<streams {
        let id = link.client.openStream()!
        uploads.append(Upload(id: id, bytes: body(id.rawValue, upload)))
        sizes[id.rawValue] = download
    }
    let isDone = link.run { link in
        for index in uploads.indices {
            uploads[index].advance(link)
        }
        answer(link, sizes, &answered)
        return link.events[firstEvent...].count { if case .streamFinished = $0 { true } else { false } } == streams && link.client.isDelivered(uploads[0].id)
            && uploads.allSatisfy { link.client.isDelivered($0.id) }
    }
    guard isDone, link.client.error == nil, link.server.violations.isEmpty else { return false }
    return uploads.allSatisfy { upload in
        link.server.streams[upload.id.rawValue]?.received == upload.bytes
            && link.read[upload.id.rawValue, default: []] == body(upload.id.rawValue + 1000, download)
    }
}

struct ConnectionTests {
    @Test(arguments: TLSCipherSuite.allCases) func handshake(suite: TLSCipherSuite) {
        var options = QUICTestServer.Options()
        options.tls.suite = suite
        let link = QUICTestLink(options)
        #expect(link.connect())
        #expect(link.events == [.established, .confirmed])
        #expect(link.client.cipherSuite == suite && link.client.applicationProtocol == Array("h3".utf8))
        #expect(link.client.certificateChain.count == 2)
        #expect(link.server.isHandshakeComplete && link.server.violations.isEmpty)
        // Two round trips to its confirmation: 4 delays.
        #expect(link.now == 1_000_000_000 + 4 * 5_000_000)
        #expect(transfer(link, upload: 3000, download: 10_000, streams: 2), "\(link.server.violations) \(String(describing: link.client.error))")
    }

    @Test func helloRetry() {
        // Answered with a group whose share it hasn't sent, the client's second hello goes on in the same CRYPTO stream: BytesTLS's
        // tests have the messages; here, that Initial packets after the first carry it. (The server here can't ask, so it's
        // the split server flight that's tested instead: tiny CRYPTO frames.)
        var options = QUICTestServer.Options()
        options.cryptoFrameByteCount = 37
        let link = QUICTestLink(options)
        #expect(link.connect())
    }

    @Test func retry() {
        var options = QUICTestServer.Options()
        options.retryToken = Array("a token of some length".utf8)
        let link = QUICTestLink(options)
        #expect(link.connect(), "\(String(describing: link.client.error))")
        #expect(link.server.violations.isEmpty)
        #expect(transfer(link, upload: 100, download: 5000, streams: 1))
    }

    @Test func forgedRetryIsIgnored() {
        let link = QUICTestLink()
        link.pump()
        // No client ID to match, a tag for another connection.
        link.deliver(QUICTestServer.retry(originalDestination: [1, 2, 3, 4, 5, 6, 7, 8], source: [9], token: [1]))
        #expect(link.connect())
    }

    @Test func versionNegotiation() {
        func packet(_ link: QUICTestLink, _ versions: [UInt8]) -> [UInt8] {
            link.pump()
            _ = link.run { $0.server.originalDestination != nil }
            return [0x80, 0, 0, 0, 0, 0, 8] + link.server.originalDestination! + versions
        }
        var link = QUICTestLink()
        link.deliver(packet(link, [0x6B, 0x33, 0x43, 0xCF, 0xFF, 0, 0, 0x1D]))
        #expect(link.client.error == .versionNegotiation([0x6B33_43CF, 0xFF00_001D]))
        #expect(link.client.nextEvent() == .closed && link.client.nextTimeout == nil)
        // It speaks version 1 after all, or the list is damaged, or it isn't this client's: not believed.
        link = QUICTestLink()
        link.deliver(packet(link, [0, 0, 0, 1, 1, 2, 3, 4]))
        link.deliver(packet(link, [1, 2, 3]))
        var other = packet(link, [1, 2, 3, 4])
        other[8] ^= 1
        link.deliver(other)
        #expect(link.client.error == nil && link.connect())
        // Too late.
        link.deliver(packet(link, [1, 2, 3, 4]))
        #expect(link.client.error == nil)
    }

    @Test func refusedCertificate() {
        let link = QUICTestLink()
        link.acceptsCertificate = false
        link.run { $0.server.closed != nil }
        #expect(link.client.error == .tls(.failed(TLSFailure(.unknownCA))) && link.events == [.closed])
        #expect(link.server.closed?.type == 0x1C && link.server.closed?.code == 0x100 + 48)
    }

    /// The key log has TLS 1.3's five secrets, the server's own, and the certificates are there afterwards. A connection that's refused has the handshake's two.
    @Test(arguments: [true, false]) func keyLog(isAccepted: Bool) {
        var tls = QUICTestLink.tlsConfiguration()
        let log = LoggedLines()
        tls.keyLog = log.log
        let link = QUICTestLink(tls: tls)
        link.acceptsCertificate = isAccepted
        if isAccepted { #expect(link.connect()) } else { link.run { $0.server.closed != nil } }
        let server = link.server.tls
        var secrets = [("CLIENT_HANDSHAKE_TRAFFIC_SECRET", server.clientHandshake!), ("SERVER_HANDSHAKE_TRAFFIC_SECRET", server.serverHandshake!)]
        if isAccepted { secrets += [("CLIENT_TRAFFIC_SECRET_0", server.clientApplication!), ("SERVER_TRAFFIC_SECRET_0", server.serverApplication!)] }
        let lines = log.lines
        #expect(lines.count == (isAccepted ? 5 : 2) && lines.contains { $0.hasPrefix("EXPORTER_SECRET ") } == isAccepted)
        for (label, secret) in secrets { #expect(lines.contains { $0.hasPrefix(label + " ") && $0.hasSuffix(" " + hex(secret.array)) }) }
        #expect(Set(lines.map { $0.split(separator: " ")[1] }).count == 1)
        #expect(link.client.certificateChain == [ServerIdentity.all[.p256]!.certificate, [0x30, 0x00]])
    }

    @Test func badSignatureClosesWithAnAlert() {
        var options = QUICTestServer.Options()
        options.tls.edit = { type, message in if type == .certificateVerify { message[message.count - 1] ^= 1 } }
        let link = QUICTestLink(options)
        link.run { $0.server.closed != nil }
        #expect(link.client.error == .tls(.failed(.decryptError)))
        #expect(link.server.closed?.code == 0x100 + 51)
    }

    @Test func missingApplicationProtocol() {
        var options = QUICTestServer.Options()
        options.tls.applicationProtocol = nil
        let link = QUICTestLink(options)
        #expect(!link.connect() && link.client.error == .tls(.failed(.noApplicationProtocol)))
    }

    @Test func transportParametersAreChecked() {
        let other = QUICConnectionID(([1] as [UInt8]).span.bytes)
        let edits: [(String, @Sendable (inout QUICTransportParameters) -> Void)] = [
            ("another original ID", { $0.originalDestinationConnectionID = other }), ("no original ID", { $0.originalDestinationConnectionID = nil }),
            ("another source ID", { $0.initialSourceConnectionID = other }), ("no source ID", { $0.initialSourceConnectionID = nil }),
            ("a Retry there wasn't", { $0.retrySourceConnectionID = other }), ("a tiny datagram", { $0.maximumUDPPayloadSize = 1000 }),
        ]
        for (name, edit) in edits {
            var options = QUICTestServer.Options()
            options.editParameters = edit
            let link = QUICTestLink(options)
            #expect(!link.connect() && link.client.error == .protocolError(.transportParameterError), "\(name)")
        }
        var options = QUICTestServer.Options()
        options.retryToken = [1, 2, 3]
        options.editParameters = { $0.retrySourceConnectionID = nil }
        let link = QUICTestLink(options)
        #expect(!link.connect() && link.client.error == .protocolError(.transportParameterError))
    }

    /// Every step of the handshake, streams in both directions, over networks of every kind, without a connection ID and with one.
    @Test(arguments: 0..<48) func badNetworks(seed: UInt64) {
        var random = SplitMix64(seed: seed &+ 100)
        let network = QUICTestLink.Network(
            delay: 1_000_000 + random.next() % 50_000_000, jitter: random.next() % 20_000_000, loss: random.next() % 200,
            duplication: random.next() % 100, corruption: random.next() % 100
        )
        var options = QUICTestServer.Options()
        options.tls.suite = TLSCipherSuite.allCases[Int(seed % 3)]
        options.cryptoFrameByteCount = 100 + Int(random.next() % 900)
        if seed % 4 == 0 { options.retryToken = [1, 2, 3] }
        var configuration = QUICConfiguration()
        if seed >= 24 { configuration.connectionID = random.next() }
        let link = QUICTestLink(options, configuration, network: network, seed: seed)
        #expect(transfer(link, upload: 20_000, download: 60_000, streams: 3),
                "\(network): \(link.server.violations) \(String(describing: link.client.error)) at \(link.now)")
    }

    /// Small windows and buffers: flow control stops both sides and starts them again.
    @Test(arguments: [0, 100] as [UInt64]) func smallWindows(loss: UInt64) {
        var configuration = QUICConfiguration()
        (configuration.streamReceiveWindow, configuration.connectionReceiveWindow, configuration.streamSendBuffer) = (5000, 9000, 4000)
        var options = QUICTestServer.Options()
        (options.streamWindow, options.connectionWindow) = (3000, 7000)
        let link = QUICTestLink(options, configuration, network: .init(jitter: 1_000_000, loss: loss), seed: 4)
        #expect(transfer(link, upload: 40_000, download: 50_000, streams: 3), "\(link.server.violations) \(String(describing: link.client.error))")
        #expect(link.server.frameTypes[2].isSuperset(of: [0x10, 0x11]))
    }

    /// Through a narrow place, to a client that tells of less than it could: nothing stands still, whatever is lost, and no limit is passed.
    @Test(arguments: [0, 10, 50] as [UInt64]) func windowsFollowThePath(loss: UInt64) {
        var configuration = QUICConfiguration()
        (configuration.windowsFollowPath, configuration.streamReceiveWindow) = (true, 1 << 20)
        let link = QUICTestLink(QUICTestServer.Options(), configuration, network: .init(delay: 10_000_000, loss: loss), seed: 9)
        var freeAt: UInt64 = 0
        link.delay = { [unowned link] datagram, isToClient, _ in
            guard isToClient else { return 0 }
            freeAt = max(freeAt, link.now) + UInt64(datagram.count) * 200
            return freeAt - link.now
        }
        for streams in 1...3 {
            #expect(transfer(link, upload: 10, download: 3 << 20, streams: streams), "\(link.server.violations) \(String(describing: link.client.error))")
        }
    }

    /// Streams that end without a byte, both ways.
    @Test func emptyStreams() {
        #expect(transfer(QUICTestLink(), upload: 0, download: 0, streams: 3))
    }

    /// As many as an HTTP/3 server allows, twice: streams end in any order, and leave their memory to others.
    @Test func manyStreams() {
        var options = QUICTestServer.Options()
        options.editParameters = { $0.initialMaximumStreamsBidirectional = 240 }
        let link = QUICTestLink(options)
        for round in 1...3 {
            #expect(transfer(link, upload: 200 * round, download: 2000 * round, streams: 80), "\(round): \(link.server.violations) \(String(describing: link.client.error))")
        }
    }

    @Test func serverStreams() {
        let link = QUICTestLink()
        #expect(link.connect())
        // More than it may have open at a time, each closed before the next.
        for number in 0..<40 {
            let id = UInt64(number * 4 + 3)
            link.server.send(body(id, 100 * number), on: id, isFinal: true)
            #expect(link.run { $0.events.last == .streamFinished(QUICStreamID(rawValue: id)) }, "\(id)")
            #expect(link.read[id, default: []] == body(id, 100 * number))
        }
        #expect(link.client.error == nil)
        #expect(link.server.frameTypes[2].contains(0x13))
    }

    @Test func streamLimit() {
        var options = QUICTestServer.Options()
        options.editParameters = { $0.initialMaximumStreamsBidirectional = 2 }
        let link = QUICTestLink(options)
        #expect(link.client.openStream() == nil)
        #expect(link.connect())
        #expect(link.client.availableStreamCount() == 2)
        #expect(link.client.openStream()?.rawValue == 0 && link.client.openStream()?.rawValue == 4 && link.client.openStream() == nil)
        #expect(link.client.openStream(bidirectional: false)?.rawValue == 2)
        link.server.inject([0x12, 3])
        #expect(link.run { $0.events.last == .streamsAvailable })
        #expect(link.client.openStream()?.rawValue == 8)
    }

    @Test func resetsAndStops() {
        let link = QUICTestLink()
        #expect(link.connect())
        // The client gives up both ways: the server resets its side in answer.
        let first = link.client.openStream()!
        #expect(link.client.write(body(1, 500).span.bytes, to: first) == 500)
        #expect(link.run { $0.server.streams[0]?.received.count == 500 })
        link.server.send(body(2, 5000), on: 0, isFinal: false)
        #expect(link.run { $0.read[0]?.count == 5000 })
        link.client.cancel(first, code: 0x10C)
        #expect(link.run { $0.server.streams[0]?.resetCode == 0x10C && $0.server.hasDelivered })
        #expect(link.server.streams[0]?.stopCode == 0x10C && link.client.isDelivered(first))
        #expect(link.client.write(([1] as [UInt8]).span.bytes, to: first) == 0)
        // The server's reset, and its STOP_SENDING.
        let second = link.client.openStream()!
        _ = link.client.write(([1] as [UInt8]).span.bytes, to: second)
        link.server.inject([0x04, 4, 0x41, 0x0B, 0])
        link.server.inject([0x05, 4, 0x41, 0x0A])
        #expect(link.run { $0.events.contains(.streamReset(second, code: 0x10B, finalSize: 0)) && $0.events.contains(.streamStopped(second, code: 0x10A, finalSize: 1)) })
        #expect(link.run { $0.server.streams[4]?.resetCode == 0x10A })
        #expect(transfer(link, upload: 10, download: 10, streams: 1))
        #expect(link.client.error == nil && link.server.violations.isEmpty)
    }

    /// Bytes dropped by resets and stops count as read: the connection's window doesn't shrink.
    @Test func droppedStreamsKeepTheConnectionsWindow() {
        var configuration = QUICConfiguration()
        (configuration.streamReceiveWindow, configuration.connectionReceiveWindow) = (4000, 6000)
        let link = QUICTestLink(QUICTestServer.Options(), configuration)
        #expect(link.connect())
        link.reads = false
        for round in 0..<20 {
            let id = link.client.openStream()!
            _ = link.client.write(([1] as [UInt8]).span.bytes, to: id)
            link.client.finish(id)
            link.server.send(body(9, 4000), on: id.rawValue, isFinal: round % 3 == 0)
            #expect(link.run { $0.client.readableByteCount(of: id) == 4000 }, "\(round)")
            if round % 3 == 2 {
                link.server.inject([0x04] + varint(id.rawValue) + [0] + varint(4000))
                #expect(link.run { $0.events.last == .streamReset(id, code: 0, finalSize: 4000) }, "\(round)")
            } else {
                link.client.stopReceiving(id, code: 1)
            }
        }
        #expect(link.client.error == nil)
    }

    @Test func applicationClose() {
        let link = QUICTestLink()
        #expect(link.connect())
        link.client.close(code: 0x100, reason: Array("done".utf8), now: link.now)
        #expect(link.client.error == .closed && !link.client.isEstablished)
        link.run { $0.server.closed != nil }
        #expect(link.server.closed?.type == 0x1D && link.server.closed?.code == 0x100 && link.server.closed?.reason == Array("done".utf8))
        // Said again when something still arrives, then over.
        #expect(link.client.nextTimeout != nil)
        link.client.timeout(now: link.client.nextTimeout!)
        #expect(link.client.nextTimeout == nil && link.client.openStream() == nil)
    }

    @Test func closeBeforeTheHandshakeEnds() {
        let link = QUICTestLink()
        link.pump()
        link.client.close(code: 7, now: link.now)
        link.run { $0.server.closed != nil }
        // Nobody else may read the application's code: the transport's stands for it.
        #expect(link.server.closed?.type == 0x1C && link.server.closed?.code == 0x0C)
        #expect(link.server.violations.isEmpty)
    }

    @Test func peerCloses() {
        for (frame, error) in [
            ([0x1C, 0x02, 0x00, 0x02, 0x68, 0x69] as [UInt8], QUICConnectionError.peerClosed(.connectionRefused, reason: [0x68, 0x69])),
            ([0x1D, 0x41, 0x00, 0x00], .peerApplicationClosed(0x100, reason: [])),
        ] {
            let link = QUICTestLink()
            #expect(link.connect())
            #expect(link.deliver(frames: frame) == error)
            #expect(link.client.nextTimeout == nil && link.client.nextEvent() == .closed && link.client.nextEvent() == nil)
        }
    }

    @Test func idleTimeout() {
        var configuration = QUICConfiguration()
        configuration.idleTimeout = 2_000_000_000
        let link = QUICTestLink(QUICTestServer.Options(), configuration)
        #expect(link.connect())
        let start = link.now
        link.run { $0.client.error != nil }
        #expect(link.client.error == .idleTimeout)
        #expect(link.now - start <= 2_100_000_000 && link.now - start >= 1_900_000_000)
        // The server's, when it's shorter.
        var options = QUICTestServer.Options()
        options.editParameters = { $0.maximumIdleTimeout = 700 }
        let other = QUICTestLink(options)
        #expect(other.connect())
        let second = other.now
        other.run { $0.client.error != nil }
        #expect(other.client.error == .idleTimeout && other.now - second <= 800_000_000)
        // And with nobody there.
        let alone = QUICTestLink(network: .init(loss: 1000))
        alone.run { $0.client.error != nil }
        #expect(alone.client.error == .idleTimeout)
    }

    @Test func pingKeepsItOpen() {
        var configuration = QUICConfiguration()
        configuration.idleTimeout = 1_000_000_000
        let link = QUICTestLink(QUICTestServer.Options(), configuration)
        #expect(link.connect())
        for _ in 0..<10 {
            let next = link.now + 800_000_000, before = link.server.receivedPacketCount
            link.client.ping()
            #expect(link.run { $0.server.receivedPacketCount > before && $0.isQuiet })
            link.now = next
        }
        #expect(link.client.error == nil)
    }

    /// The network goes away, and comes back.
    @Test func unansweredProbes() {
        let link = QUICTestLink()
        #expect(link.connect() && link.run { $0.isQuiet })
        var state = (link.client.awaitsAcknowledgement, link.client.unansweredProbeCount)
        #expect(state == (false, 0))
        link.network.loss = 1000
        link.client.ping()
        link.pump()
        state = (link.client.awaitsAcknowledgement, link.client.unansweredProbeCount)
        #expect(state == (true, 0))
        #expect(link.run { $0.client.unansweredProbeCount == 2 })
        link.network.loss = 0
        #expect(link.run { !$0.client.awaitsAcknowledgement })
        let count = link.client.unansweredProbeCount
        #expect(count == 0 && link.client.error == nil)
    }

    @Test func statelessReset() {
        var options = QUICTestServer.Options()
        options.editParameters = { $0.statelessResetToken = SIMD16(repeating: 0x5A) }
        let link = QUICTestLink(options)
        #expect(link.connect())
        link.deliver([0x41] + body(3, 30) + [UInt8](repeating: 0x5B, count: 16))
        #expect(link.client.error == nil)
        link.deliver([0x41] + body(3, 30) + [UInt8](repeating: 0x5A, count: 16))
        #expect(link.client.error == .statelessReset && link.client.nextTimeout == nil)
    }

    @Test(arguments: TLSCipherSuite.allCases) func keyUpdates(suite: TLSCipherSuite) {
        var options = QUICTestServer.Options()
        options.tls.suite = suite
        let link = QUICTestLink(options, network: .init(jitter: 3_000_000))
        #expect(link.connect())
        for round in 0..<6 {
            if round % 2 == 0 {
                link.server.updateKeys()
            } else {
                let updates = [link.client.updateKeys(), link.client.updateKeys()]
                #expect(updates == [true, false], "\(round): not again before it's acknowledged")
            }
            let phase = round % 2 == 0
            #expect(transfer(link, upload: 5000, download: 20_000, streams: 1), "\(round) \(String(describing: link.client.error)) \(link.server.violations) \(link.now) \(link.server.sendPhase) \(link.server.receivePhase)")
            link.run { $0.isQuiet } // The last acknowledgements arrive.
            #expect(link.server.sendPhase == phase && link.server.receivePhase == phase, "\(round)")
        }
    }

    /// The keys from before an update go at their time, though no late packet comes to say so.
    @Test func previousKeysExpire() {
        let link = QUICTestLink()
        #expect(link.connect())
        #expect(link.client.hasPreviousKeys == false)
        link.server.updateKeys()
        #expect(link.deliver(frames: [0x01]) == nil)
        #expect(link.client.hasPreviousKeys == true)
        let deadline = link.now + 5_000_000_000
        // (At most a few: a deadline that's never met would come back for ever.)
        for _ in 0..<100 where link.client.hasPreviousKeys {
            guard let next = link.client.nextTimeout, next < deadline else { break }
            link.now = max(link.now, next)
            link.client.timeout(now: link.now)
            _ = link.run { _ in true }
        }
        #expect(link.client.hasPreviousKeys == false && link.client.error == nil)
    }

    /// The client updates its keys itself, before they've encrypted too much.
    @Test func keyUpdateByCount() {
        let link = QUICTestLink()
        link.client.keyUpdateInterval = 40
        #expect(transfer(link, upload: 300_000, download: 100, streams: 1))
        #expect(link.server.receivedPacketCount > 200)
        #expect(link.server.sendPhase == link.server.receivePhase)
    }

    /// Two updates in a row, the second before the first can have been answered.
    @Test func hastyKeyUpdate() {
        let link = QUICTestLink()
        #expect(link.connect())
        link.server.updateKeys()
        #expect(link.deliver(frames: [0x01]) == nil)
        link.server.updateKeys()
        #expect(link.deliver(frames: [0x01]) == .protocolError(.keyUpdateError))
    }

    @Test func connectionIDsChange() {
        let link = QUICTestLink()
        #expect(link.connect())
        func frame(_ sequence: UInt8, _ retire: UInt8, _ id: [UInt8], _ token: UInt8) -> [UInt8] {
            [0x18, sequence, retire, UInt8(id.count)] + id + [UInt8](repeating: token, count: 16)
        }
        let own = link.server.options.connectionID
        #expect(link.deliver(frames: frame(1, 0, [1, 2, 3, 4, 5, 6, 7, 8], 1)) == nil)
        #expect(link.deliver(frames: frame(1, 0, [1, 2, 3, 4, 5, 6, 7, 8], 1)) == nil, "The same again")
        // Retires the two before it; the new one is the server's own here, so it goes on understanding.
        var changed = own
        changed[0] ^= 1
        #expect(link.deliver(frames: frame(2, 2, changed, 2)) == nil)
        #expect(link.run { Set($0.server.retiredConnectionIDs) == [0, 1] })
        #expect(transfer(link, upload: 5000, download: 5000, streams: 1))
    }

    @Test func pathChallenge() {
        let link = QUICTestLink()
        #expect(link.connect())
        link.server.inject([0x1A, 1, 2, 3, 4, 5, 6, 7, 8])
        #expect(link.run { $0.server.pathResponses == [[1, 2, 3, 4, 5, 6, 7, 8]] })
    }

    /// What's written without a copy of its own.
    @Test func writesInPlace() {
        var configuration = QUICConfiguration()
        configuration.streamSendBuffer = 30_000
        let link = QUICTestLink(QUICTestServer.Options(), configuration)
        #expect(link.connect())
        let id = link.client.openStream()!, data = body(8, 100_000)
        var written = 0
        #expect(link.run { link in
            while written < data.count {
                let count = link.client.write(upTo: data.count - written, to: id) { output in
                    output.append(copying: data.span.bytes.extracting(written..<(written + min(output.freeCapacity, 7000, data.count - written))))
                }
                guard count > 0 else { break }
                written += count
            }
            if written == data.count { link.client.finish(id) }
            return link.server.streams[id.rawValue]?.isComplete == true
        })
        #expect(link.server.streams[id.rawValue]?.received == data)
        #expect(link.events.contains(.streamWritable(id)))
    }
}

/// Megabytes both ways: `BULK_TESTS=1`, release.
@Suite(.bulk) struct ConnectionBulkTests {
    /// Networks as bad as they get, windows of any size, and key updates in the middle.
    @Test(arguments: 0..<256) func wildNetworks(group: UInt64) {
        for seed in (group * 25)..<(group * 25 + 25) {
            var random = SplitMix64(seed: seed &+ 5000)
            var options = QUICTestServer.Options(), configuration = QUICConfiguration()
            options.tls.suite = TLSCipherSuite.allCases[Int(seed % 3)]
            options.cryptoFrameByteCount = 50 + Int(random.next() % 1000)
            if random.next() % 4 == 0 { options.retryToken = random.bytes(1 + Int(random.next() % 900)) }
            options.streamWindow = 2000 + Int(random.next() % 100_000)
            options.connectionWindow = 2000 + Int(random.next() % 200_000)
            configuration.streamReceiveWindow = 2000 + Int(random.next() % 200_000)
            let follows = seed % 3 == 0
            if follows { (configuration.windowsFollowPath, configuration.streamReceiveWindow) = (true, 300_000 + 4 * configuration.streamReceiveWindow) }
            configuration.connectionReceiveWindow = 2000 + Int(random.next() % 300_000)
            configuration.streamSendBuffer = 1 + Int(random.next() % 100_000)
            configuration.maximumDatagramByteCount = 1200 + Int(random.next() % 9000)
            configuration.idleTimeout = 600_000_000_000
            if seed & 1 == 1 { configuration.connectionID = seed &* 0x9E37_79B9_7F4A_7C15 }
            let network = QUICTestLink.Network(
                delay: random.next() % 100_000_000, jitter: random.next() % 50_000_000, loss: random.next() % 250, duplication: random.next() % 300,
                corruption: random.next() % 100
            )
            // (Longer than a round trip: this server knows no better than to send all of it again.)
            options.retransmissionTimeout = 3 * (network.delay + network.jitter) + random.next() % 100_000_000 + 10_000_000
            let link = QUICTestLink(options, configuration, network: network, seed: seed)
            link.network.maximumDatagram = 1200 + Int(random.next() % 9000)
            link.onEvent = { link, _ in
                switch link.random.next() % 12 {
                case 0: if link.server.canUpdateKeys { link.server.updateKeys() }
                case 1: link.client.updateKeys()
                default: break
                }
            }
            let streams = 1 + Int(random.next() % 5)
            let isWhole = transfer(link, upload: Int(random.next() % 40_000), download: Int(random.next() % (follows ? 1_500_000 : 150_000)), streams: streams)
            #expect(isWhole, "\(seed) \(network) \(link.server.violations) \(String(describing: link.client.error)) at \(link.now)")
        }
    }

    @Test(arguments: 0..<32) func megabytes(seed: UInt64) {
        var random = SplitMix64(seed: seed &+ 900)
        var options = QUICTestServer.Options()
        options.tls.suite = TLSCipherSuite.allCases[Int(seed % 3)]
        let network = QUICTestLink.Network(
            delay: random.next() % 30_000_000, jitter: random.next() % 10_000_000, loss: random.next() % 60, duplication: random.next() % 50,
            corruption: random.next() % 30
        )
        let link = QUICTestLink(options, network: network, seed: seed)
        #expect(transfer(link, upload: 2 << 20, download: 3 << 20, streams: 2), "\(network) \(link.server.violations) \(String(describing: link.client.error))")
        #expect(link.client.skippedPacketCount >= 2)
    }
}

extension ConnectionTests {
    /// An answer and the connection's end right after it: the answer can still be read.
    @Test func dataBeforeTheEndIsKept() {
        let link = QUICTestLink()
        #expect(link.connect())
        let id = link.client.openStream()!
        #expect(link.deliver(frames: QUICTestServer.stream(0, body(1, 900), at: 0, isFinal: true) + [0x1D, 0x41, 0x00, 0x00]) != nil)
        link.pump()
        #expect(link.events.suffix(3) == [.streamReadable(id), .streamFinished(id), .closed])
        #expect(link.read[0] == body(1, 900))
        let (written, opened) = (link.client.write([1], id), link.client.openStream())
        #expect(written == 0 && opened == nil)
    }

    /// Only what authenticates says there's a server.
    @Test func hasReceivedPacket() {
        func hasReceived(_ link: QUICTestLink) -> Bool { link.client.hasReceivedPacket }
        let link = QUICTestLink()
        #expect(link.run { $0.server.clientParameters != nil })
        let packet = link.server.packet([0x01] + [UInt8](repeating: 0, count: 30), level: 0)
        var random = SplitMix64(seed: 12)
        for count in [0, 1, 20, 21, 100, 1200] {
            link.deliver(random.bytes(count))
        }
        for index in packet.indices {
            var damaged = packet
            damaged[index] ^= 1 << (random.next() % 8)
            link.deliver(damaged)
        }
        for cut in packet.indices {
            link.deliver(Array(packet[..<cut]))
        }
        link.deliver(QUICTestServer.retry(originalDestination: [1, 2, 3, 4, 5, 6, 7, 8], source: [9], token: [1]))
        link.deliver([0x80, 0, 0, 0, 0, 0, 8] + random.bytes(8) + [1, 2, 3, 4])
        #expect(!hasReceived(link))
        link.deliver(packet)
        #expect(hasReceived(link))
        #expect(link.client.error == nil)

        var options = QUICTestServer.Options()
        options.retryToken = [1]
        let retried = QUICTestLink(options)
        #expect(retried.run { hasReceived($0) } && retried.server.clientParameters == nil)
    }

    /// The shorter of the two sides' limits; none from a side that has none.
    @Test(arguments: [(30, 0, 30), (30, 10, 10), (30, 60, 30), (0, 10, 10), (0, 0, nil)] as [(UInt64, UInt64, UInt64?)])
    func effectiveIdleTimeout(own: UInt64, server: UInt64, expected: UInt64?) {
        var options = QUICTestServer.Options(), configuration = QUICConfiguration()
        options.editParameters = { $0.maximumIdleTimeout = server * 1000 }
        configuration.idleTimeout = own * 1_000_000_000
        let link = QUICTestLink(options, configuration)
        let isConnected = link.connect(), timeout = link.client.idleTimeout
        #expect(isConnected && timeout == expected.map { $0 * 1_000_000_000 } ?? .max)
    }

    /// HANDSHAKE_DONE never comes, but something in 1-RTT was acknowledged.
    @Test func confirmedByAnAcknowledgement() {
        var options = QUICTestServer.Options()
        options.confirmsHandshake = false
        let link = QUICTestLink(options)
        #expect(link.run { $0.client.isEstablished && $0.server.isHandshakeComplete })
        let isConfirmed = link.client.isConfirmed
        #expect(!isConfirmed)
        link.client.ping()
        #expect(link.run { $0.client.isConfirmed })
    }

    /// A connection that has ended, within its handshake or after it, may be kept for a while: it has no keys then, nor memory for any.
    @Test(arguments: [false, true]) func nothingIsLeftAtTheEnd(isEstablished: Bool) {
        let link = QUICTestLink()
        if isEstablished { #expect(link.run { $0.client.isEstablished }) }
        let before = link.client.hasKeyMemory
        link.client.close(code: 7, now: link.now)
        // (It answers what still comes, that it's over, until this.)
        let deadline = link.client.nextTimeout
        #expect(before && deadline != nil)
        link.client.timeout(now: deadline ?? 0)
        let after = link.client.hasKeyMemory
        #expect(!after)
    }
}

private extension QUICClientConnection {
    mutating func write(_ bytes: [UInt8], _ id: QUICStreamID) -> Int { write(bytes.span.bytes, to: id) }
}
