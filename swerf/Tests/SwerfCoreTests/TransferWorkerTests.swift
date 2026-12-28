import BytesSockets
import BytesTesting
import BytesTestSupport
import Darwin
import SwerfCore
import SwerfTestSupport
import Synchronization
import Testing

/// Something the system had no more of.
private struct Missing: Error {}

/// Threads that move bytes, without a client or a server around them.
@Suite(.networkTurns, .ownThreads(timeLimit: .minutes(1)))
struct TransferWorkerTests {
    /// Several threads share one budget: exactly that many blocks go out, and the main thread is told once all of them have.
    @Test(arguments: [(1, 1), (1, 4), (4, 1), (3, 4)], [1000, 128 << 10]) func `a budget is spent exactly`(_ counts: (threads: Int, streams: Int), block: Int) throws {
        guard var queue = EventQueue() else { throw Missing() }
        let control = TransferControl(waking: queue.waker, workerCount: counts.threads), blocks = 100_003 * 1000 / block
        control.begin(sending: blocks, receiving: nil, afterOmission: false)
        var plan = TransferPlan()
        plan.blockByteCount = block
        plan.gathersBlocks = block == 128 << 10
        var pairs: [(Socket, Socket)] = [], workers: [TransferWorker] = [], counters: [StreamCounters] = []
        for _ in 0..<counts.threads {
            let own = try (0..<counts.streams).map { _ in try #require(Socket.pair()) }, ownCounters = own.map { _ in StreamCounters() }
            pairs += own
            counters += ownCounters
            try workers.append(#require(TransferWorker(zip(own, ownCounters).map { TransferStream(descriptor: $0.0.descriptor, counters: $1) }, sends: true, plan, control)))
        }
        for worker in workers { #expect(worker.start()) }

        // Everything until each stream's end: a sender that has no more says so.
        for (_, receiver) in pairs {
            _ = fcntl(receiver.descriptor, F_SETFL, O_NONBLOCK)
            queue.watchReading(receiver.descriptor, true)
        }
        var received = [Int32: Int](), open = pairs.count
        let room = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { room.deallocate() }
        while open > 0 {
            for index in 0..<queue.wait(until: .none) {
                if queue.event(at: index) == .woken {
                    // Told when all is sent, and not when the first thread has no more to do.
                    #expect(control.isDone && counters.reduce(0) { $0 + $1.byteCount } == blocks * block)
                }
                guard case let .readable(descriptor)? = queue.event(at: index) else { continue }
                let count = read(descriptor, room, 1 << 20)
                if count > 0 { received[descriptor, default: 0] += count } else if count == 0 {
                    queue.watchReading(descriptor, false)
                    open -= 1
                }
            }
        }
        #expect(received.values.reduce(0, +) == blocks * block)
        for ((_, receiver), own) in zip(pairs, counters) {
            #expect(own.byteCount == received[receiver.descriptor, default: 0] && own.failure == 0)
        }
        for worker in workers { #expect(worker.join(until: Deadline(after: 20_000_000_000, from: now()))) }
        #expect(control.isDone)
    }

    /// What a stream that breaks had still to send the others do, and all of the block it was in.
    @Test func `a broken stream's share`() throws {
        guard let queue = EventQueue() else { throw Missing() }
        let control = TransferControl(waking: queue.waker), counters = [StreamCounters(), StreamCounters()], blocks = 100, block = 100_000
        var pairs = try (0..<2).map { _ in try #require(Socket.pair()) }
        control.begin(sending: blocks, receiving: nil, afterOmission: false)
        var plan = TransferPlan()
        plan.blockByteCount = block
        let worker = try #require(TransferWorker(zip(pairs, counters).map { TransferStream(descriptor: $0.0.descriptor, counters: $1) }, sends: true, plan, control))
        #expect(worker.start())
        // Both have begun, and the first is full in the middle of a block. (Nobody reads from it: what took a part of one has no more room.)
        while counters[0].byteCount % block == 0 || counters[1].byteCount == 0 { sched_yield() }
        let (_, other) = pairs[1], broken = pairs[0].0
        pairs.removeFirst()
        while counters[0].failure == 0 { sched_yield() }
        let sent = counters[0].byteCount
        #expect(sent % block != 0)
        #expect(other.receive().count == (blocks - sent / block) * block)
        #expect(worker.join(until: Deadline(after: 20_000_000_000, from: now())) && control.isDone)
        withExtendedLifetime(broken) {}
    }

    /// A stream that can always go on (`/dev/null`) doesn't keep one waiting that was full, and has room again.
    @Test func `streams take turns`() throws {
        guard let queue = EventQueue() else { throw Missing() }
        let (sender, receiver) = try #require(Socket.pair()), sink = Socket(owning: open("/dev/null", O_WRONLY)), control = TransferControl(waking: queue.waker), counters = [StreamCounters(), StreamCounters()]
        let worker = try #require(TransferWorker(zip([sender, sink], counters).map { TransferStream(descriptor: $0.descriptor, counters: $1) }, sends: true, TransferPlan(), control))
        #expect(worker.start())
        // Much more than there's ever room for at once.
        #expect(receiver.receive(64 << 20).count == 64 << 20)
        control.stop()
        worker.wake()
        #expect(worker.join(until: Deadline(after: 20_000_000_000, from: now())))
        #expect(counters.allSatisfy { $0.byteCount >= 64 << 20 && $0.failure == 0 })
    }

    /// A receiver publishes packets and errors together: whoever reads while it writes sees both of one moment.
    @Test func `counters are of one moment`() throws {
        guard var queue = EventQueue() else { throw Missing() }
        let (sender, receiver) = try #require(Socket.datagramPair()), control = TransferControl(waking: queue.waker), counters = StreamCounters()
        var plan = TransferPlan()
        plan.isDatagrams = true
        plan.blockByteCount = 100
        let packetCount = 20000
        control.begin(sending: nil, receiving: packetCount * 100, afterOmission: false)
        let worker = try #require(TransferWorker([TransferStream(descriptor: receiver.descriptor, counters: counters)], sends: false, plan, control))
        #expect(worker.start())

        // Every other number, and each twice: of N the first time, N / 2 are lost; the second takes one back. So after any whole batch of the sender's
        // pairs 2 × errors + 2 × out of order = packets, or one pair's half away from it.
        let isDone = Atomic(false), readCount = Atomic(0)
        let finishReading = try #require(startThread {
            var last = 0
            while !isDone.load(ordering: .acquiring) {
                let statistics = counters.statistics(restartCount: 0)
                let lost = statistics.errorCount, again = statistics.outOfOrderCount
                if statistics.packetCount < last { Issue.record("counted backwards") }
                if abs(statistics.packetCount - 2 * (lost + again)) > 2 { Issue.record("torn: \(statistics)") }
                last = statistics.packetCount
                readCount.add(1, ordering: .relaxed)
            }
        })
        var datagram = [UInt8](repeating: 0, count: 100), sent = 0, number = 0
        while sent < packetCount {
            number += 2
            for _ in 0..<2 {
                DatagramHeader.write(number, sent: now(), uses64Bits: false, to: &datagram)
                while write(sender.descriptor, datagram, 100) < 0, errno == ENOBUFS { sched_yield() }
                sent += 1
            }
            // What was sent is taken in before more is, so that nothing is dropped.
            while sent % 200 == 0, counters.byteCount < sent * 100 { sched_yield() }
        }
        while !control.isDone { _ = queue.wait(until: .none) }
        isDone.store(true, ordering: .releasing)
        finishReading()
        #expect(readCount.load(ordering: .relaxed) > 0)
        let statistics = counters.statistics(restartCount: 0)
        #expect(statistics.packetCount == packetCount && counters.byteCount == packetCount * 100)
        #expect(statistics.outOfOrderCount == packetCount / 2)
        // While the worker hasn't seen that the omitted part is over, its jitter isn't the test's.
        #expect(statistics.jitter > 0 && counters.statistics(restartCount: 1).jitter == 0)
        // (`stop()` is the module's own: the thread stays in its wait, and keeps nothing busy.)
        withExtendedLifetime(sender) {}
        _ = Unmanaged.passRetained(receiver)
    }

    /// Datagrams of a budget over several streams, numbered from 1 without a gap.
    @Test func `datagrams are numbered in a row`() throws {
        guard let queue = EventQueue() else { throw Missing() }
        let control = TransferControl(waking: queue.waker), counters = [StreamCounters(), StreamCounters()]
        let pairs = try (0..<2).map { _ in try #require(Socket.datagramPair()) }
        control.begin(sending: 101, receiving: nil, afterOmission: false)
        var plan = TransferPlan()
        plan.isDatagrams = true
        plan.blockByteCount = 200
        plan.uses64BitCounters = true
        plan.maximumBatch = 7
        let worker = try #require(TransferWorker(zip(pairs, counters).map { TransferStream(descriptor: $0.0.descriptor, counters: $1) }, sends: true, plan, control))
        #expect(worker.start() && worker.join(until: Deadline(after: 20_000_000_000, from: now())))
        #expect(control.isDone && counters.reduce(0) { $0 + $1.byteCount } == 101 * 200)
        for ((_, receiver), own) in zip(pairs, counters) {
            var datagram = [UInt8](repeating: 0, count: 300)
            for number in 1...max(own.byteCount / 200, 1) {
                #expect(read(receiver.descriptor, &datagram, 300) == 200)
                let header = DatagramHeader.read(datagram, uses64Bits: true)
                #expect(header?.number == number && header.map { $0.sent <= now() } == true)
            }
            #expect(own.statistics(restartCount: 0).packetCount == own.byteCount / 200)
        }
    }
}
