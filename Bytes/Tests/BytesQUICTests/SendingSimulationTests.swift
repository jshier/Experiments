import Bytes
import BytesQUIC
import BytesQUICTestSupport
import BytesTesting
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

/// Whole connections at random: windows, buffers, sizes, resets, priorities, datagrams, early data, and networks that lose, delay, reorder, and double, with a client driven
/// only by what arrives and by its own timer. Everything written arrives, the counts are right after every step, and it neither stalls nor spins.
enum SendingSimulation {
    struct Model {
        var id: QUICStreamID
        var size: Int
        var written = 0
        var isFinished = false
        /// Resets once that many bytes were written.
        var resetAt: Int?
        var isReset = false
        var waits = false
    }

    private static func ticketed(_ options: QUICTestServer.Options) -> (TLSClientConfiguration, TestSession)? {
        var configuration = QUICTestLink.tlsConfiguration(offersPostQuantumKeyExchange: false)
        configuration.requestsTickets = true
        configuration.offersEarlyData = true
        let link = QUICTestLink(options, tls: configuration)
        guard link.connect() else { return nil }
        var ticket = TestServer.Ticket()
        ticket.earlyData = .max
        let kept = link.server.give(ticket)
        guard link.run(until: { $0.client.hasTickets }), let first = link.client.takeTickets(at: link.now).first, configuration.resume(first, now: link.now) else { return nil }
        return (configuration, kept)
    }

    /// One run; what went wrong, or nil.
    static func simulate(_ seed: UInt64) -> String? {
        var random = SplitMix64(seed: seed)
        func below(_ n: Int) -> Int { Int(random.next() % UInt64(n)) }
        func pick<T>(_ values: [T]) -> T { values[below(values.count)] }
        var options = QUICTestServer.Options(), configuration = QUICConfiguration(), network = QUICTestLink.Network()
        let count = pick([1, 2, 5, 20, 60])
        options.editParameters = { $0.initialMaximumStreamsBidirectional = 500; $0.maximumDatagramFrameSize = 65535; $0.maximumAcknowledgementDelay = 25; $0.reliableResets = .current }
        options.streamWindow = pick([2000, 20_000, 200_000, 10 << 20])
        options.connectionWindow = pick([10_000, 100_000, 1 << 20, 100 << 20])
        options.acknowledgedPacketCount = pick([1, 2, 2, 10, 40])
        options.acknowledgementDelay = options.acknowledgedPacketCount == 1 ? 0 : pick([1_000_000, 25_000_000])
        options.retransmissionTimeout = 300_000_000
        configuration.connectionSendBuffer = pick([0, 20_000, 100_000, 500_000, 4 << 20])
        configuration.maximumConnectionSendBuffer = configuration.connectionSendBuffer * pick([1, 4, 16])
        configuration.streamSendBuffer = pick([3000, 16 << 10, 100_000, 1 << 20])
        configuration.maximumStreamSendBuffer = configuration.streamSendBuffer * pick([1, 8])
        configuration.maximumDatagramByteCount = pick([1200, 1452, 9000])
        // (With a fifth of the datagrams lost each way, one pair of probes in four gets no answer. Each pair waits twice as long as the one before, so 30 s without a word are over after seven
        // of them or fewer, which one run in some thousands has: seed 956. That's what the timeout is for, and no fault; without it a client that stops asking shows all the same, as a run
        // that never ends.)
        configuration.idleTimeout = 0
        configuration.reliableResets = .current
        network.delay = pick([50_000, 1_000_000, 5_000_000, 50_000_000])
        network.jitter = pick([0, 0, network.delay / 4, network.delay * 2])
        network.loss = pick([0, 0, 10, 50, 200])
        network.duplication = pick([0, 0, 30])
        if below(3) == 0 { network.bandwidth = pick([100_000, 1_000_000, 20_000_000]); network.queue = pick([10_000, 100_000]) }
        if below(6) == 0 { network.maximumDatagram = 1300 }
        let outage: UInt64 = below(5) == 0 ? UInt64(1 + below(3000)) * 1_000_000 : 0, outageStart = UInt64(below(400)) * 1_000_000, usual = network.loss
        let early = below(4)
        var tls = QUICTestLink.tlsConfiguration()
        if early < 2 {
            guard let (configured, session) = ticketed(options) else { return "no ticket" }
            tls = configured
            options.tls.sessions = [session]
            options.acceptsEarlyData = early == 0
        }
        let limited = "count \(count) windows \(options.streamWindow)/\(options.connectionWindow) ack \(options.acknowledgedPacketCount)/\(options.acknowledgementDelay) buffers \(configuration.connectionSendBuffer)-\(configuration.maximumConnectionSendBuffer)/\(configuration.streamSendBuffer) \(network) early \(early)"
        let link = QUICTestLink(options, configuration, tls: tls, network: network, seed: seed)
        link.sendsOnlyWhenWoken = true
        var models: [Model] = [], places: [UInt64: Int] = [:], problem: String?
        let data = SampleBytes.random(400_000, seed: 7)
        let most = pick([500, 5000, 50_000, 400_000])
        let resets = pick([0, 0, 3])
        func fill(_ index: Int) {
            guard !models[index].isFinished, !models[index].isReset else { return }
            models[index].waits = false
            let id = models[index].id, end = models[index].resetAt ?? models[index].size
            while models[index].written < end {
                let chunk = below(3) == 0 ? min(end, models[index].written + 1 + below(5000)) : end
                let taken: Int
                if below(4) == 0 {
                    taken = link.client.write(upTo: chunk - models[index].written, to: id) { output in
                        let n = output.freeCapacity
                        output.append(copying: data.span.bytes.extracting(models[index].written..<(models[index].written + n)))
                    }
                    models[index].written += taken
                    if taken == 0 { models[index].waits = true; return }
                } else {
                    taken = link.client.write(data.span.bytes.extracting(models[index].written..<chunk), to: id)
                    let isShort = models[index].written + taken < chunk
                    models[index].written += taken
                    if isShort { models[index].waits = true; return }
                }
            }
            if models[index].resetAt != nil {
                models[index].isReset = true
                if below(3) == 0 { link.client.reset(id, code: 9, delivering: models[index].written / 2) } else { link.client.cancel(id, code: 9) }
                if below(3) == 0 { link.client.reset(id, code: 9) }
            } else {
                models[index].isFinished = true
                link.client.finish(id)
            }
        }
        func open() {
            while models.count < count, let id = link.client.openStream() {
                let size = below(most + 1)
                places[id.rawValue] = models.count
                models.append(Model(id: id, size: size, resetAt: resets > 0 && below(resets) == 0 ? below(size + 1) : nil))
                if below(8) == 0 { link.client.prioritize(id) }
                if below(3) > 0 { fill(models.count - 1) } else { models[models.count - 1].waits = true; later.append(models.count - 1) }
            }
        }
        var later: [Int] = []
        link.onEvent = { link, event in
            switch event {
            case .established, .streamsAvailable: open()
            case let .streamWritable(id):
                guard let index = places[id.rawValue] else { problem = "writable for \(id)"; return }
                if models[index].waits { fill(index) }
            default: break
            }
            if below(10) == 0, models.count == count { _ = link.client.sendDatagram(data.span.bytes.extracting(0..<below(1100)), now: link.now) }
        }
        if early < 2 { open() }
        let start = link.now, limit = start + 3_600_000_000_000
        var stuck = 0, idleSince: UInt64?
        func done() -> Bool {
            models.count == count && later.isEmpty && models.allSatisfy { model in
                if model.isReset { return link.client.isDelivered(model.id) }
                guard model.isFinished, let stream = link.server.streams[model.id.rawValue] else { return false }
                return stream.isComplete && stream.received.count == model.size
            }
        }
        for step in 0..<600_000 {
            if outage > 0 { let t = link.now - start; link.network.loss = t >= outageStart && t < outageStart + outage ? 1000 : usual }
            link.pump()
            link.pump()
            if let problem = problem ?? link.client.sendingFlaw { return "step \(step) at \(link.now - start): \(problem); \(limited)" }
            if done() { break }
            if let error = link.client.error { return "ended by \(error) at \(link.now - start); \(limited)" }
            if step == 599_999 { return "too many steps at \(link.now - start); \(limited)" }
            if link.client.isIdleWithData {
                let since = idleSince ?? link.now
                idleSince = since
                if link.now - since > 100_000_000 { return "idle with data for \(link.now - since) ns; \(limited)" }
            } else { idleSince = nil }
            let next = link.flying.indices.min { (link.flying[$0].time, link.flying[$0].order) < (link.flying[$1].time, link.flying[$1].order) }
            let timeout = link.client.nextTimeout
            guard let time = [next.map { link.flying[$0].time }, timeout, link.server.nextTimeout].compactMap(\.self).min() else { return "nothing more; \(limited)" }
            if time > link.now { stuck = 0 } else if let timeout, timeout <= link.now, next.map({ link.flying[$0].time > link.now }) ?? true {
                stuck += 1
                if stuck > 50 { return "spins at \(link.now - start): timeout \(Int64(bitPattern: timeout &- link.now)); \(limited)" }
            }
            link.now = max(link.now, time)
            guard link.now < limit else { return "an hour; \(limited)" }
            if let next, link.flying[next].time <= link.now {
                let datagram = link.flying[next]
                link.flying.swapAt(next, link.flying.count - 1)
                link.flying.removeLast()
                if datagram.isToClient { link.deliver(datagram.bytes); link.isWoken = true } else { link.server.receive(datagram.bytes, now: link.now) }
            }
            if let timeout = link.client.nextTimeout, timeout <= link.now {
                link.client.timeout(now: link.now)
                link.isWoken = true
                if !later.isEmpty { fill(later.removeLast()) }
            }
            if !later.isEmpty, link.isWoken || link.flying.isEmpty, below(4) == 0 || link.flying.isEmpty { fill(later.removeFirst()); link.isWoken = true }
            if let timeout = link.server.nextTimeout, timeout <= link.now { link.server.timeout(now: link.now) }
        }
        for model in models where !model.isReset {
            guard let stream = link.server.streams[model.id.rawValue], stream.received.elementsEqual(data.prefix(model.size)) else { return "stream \(model.id) differs; \(limited)" }
        }
        if !link.server.violations.isEmpty { return "violations \(link.server.violations.prefix(3)); \(limited)" }
        return nil
    }
}

@Suite struct SendingSimulationTests {
    @Test(arguments: Array(1...60 as ClosedRange<UInt64>) + [956]) func random(seed: UInt64) {
        #expect(SendingSimulation.simulate(seed) == nil)
    }
}

@Suite(.bulk) struct SendingSimulationBulkTests {
    @Test func random() async {
        await withTaskGroup(of: (UInt64, String?).self) { group in
            var next: UInt64 = 61
            func add() {
                let seed = next
                next += 1
                group.addTask { (seed, SendingSimulation.simulate(seed)) }
            }
            for _ in 0..<8 { add() }
            while let (seed, problem) = await group.next() {
                #expect(problem == nil, "seed \(seed)")
                if next < 3_000 { add() }
            }
        }
    }
}
