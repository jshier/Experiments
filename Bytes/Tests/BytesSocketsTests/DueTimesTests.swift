import BytesSockets
import BytesSocketsAsync
import BytesTesting
import BytesTestSupport
import Darwin
import Synchronization
import Testing

/// Which descriptor is due when: the heap by itself, and the poller with a clock that the test sets.
struct DueTimesTests {
    /// All that's due by `time`, in their order.
    private static func taken(_ due: inout DueTimes, at time: UInt64) -> [Int32] {
        var result: [Int32] = []
        while let descriptor = due.takeFirst(at: time) { result.append(descriptor) }
        return result
    }

    /// The earliest of several times counts, and only it.
    @Test func earliest() {
        var due = DueTimes()
        #expect(due.next == .max && due.takeFirst(at: .max) == nil)
        #expect(due.look(at: 20, for: 5) && !due.look(at: 30, for: 7) && !due.look(at: 25, for: 5) && due.look(at: 10, for: 7))
        #expect(due.count == 2 && due.next == 10)
        #expect(due.takeFirst(at: 9) == nil)
        #expect(Self.taken(&due, at: 10) == [7] && Self.taken(&due, at: 100) == [5] && due.count == 0 && due.next == .max)
        // None is none, and one that's due at once is.
        #expect(!due.look(at: .max, for: 1) && due.count == 0)
        #expect(due.look(at: 0, for: 1) && due.takeFirst(at: 0) == 1)
    }

    @Test func removed() {
        var due = DueTimes()
        for descriptor in 0..<10 as Range<Int32> { _ = due.look(at: UInt64(10 + descriptor), for: descriptor) }
        for descriptor in [0, 4, 9, 4, 12_345] as [Int32] { due.remove(descriptor) }
        #expect(due.count == 7 && due.next == 11)
        // The number belongs to somebody else now.
        _ = due.look(at: 100, for: 4)
        #expect(Self.taken(&due, at: 1_000) == [1, 2, 3, 5, 6, 7, 8, 4])
    }

    /// Thousands of steps against a list that's searched.
    @Test(arguments: 0..<8 as Range<UInt64>) func random(seed: UInt64) {
        var due = DueTimes(), plain: [Int32: UInt64] = [:], random = SplitMix64(seed: seed), time: UInt64 = 0
        let descriptorCount = [1, 3, 20, 300][Int(seed % 4)]
        for step in 0..<10_000 {
            let descriptor = Int32(random.next() % UInt64(descriptorCount))
            switch random.next() % 10 {
            case 0..<6:
                let new = time + random.next() % 50, isFirst = new < plain.values.min() ?? .max
                #expect(due.look(at: new, for: descriptor) == isFirst)
                plain[descriptor] = min(new, plain[descriptor] ?? .max)
            case 6:
                due.remove(descriptor)
                plain[descriptor] = nil
            default:
                time += random.next() % 8
                var last: UInt64 = 0
                while let descriptor = due.takeFirst(at: time) {
                    // (Of those with the same time, any may be first.)
                    guard let expected = plain.removeValue(forKey: descriptor), expected >= last, expected <= time else {
                        Issue.record("\(descriptor) at step \(step)")
                        return
                    }
                    last = expected
                }
            }
            guard due.count == plain.count, due.next == plain.values.min() ?? .max else {
                Issue.record("step \(step)")
                return
            }
        }
    }
}

/// The poller with a clock that stands still until the test sets it.
@Suite(.ownThreads(timeLimit: .minutes(1)))
struct SocketPollerTests {
    fileprivate static let hour: UInt64 = 3_600_000_000_000

    /// A poller, sockets, and what each was told.
    private final class Bench: Sendable {
        private final class Time: Sendable { let hours = Atomic<UInt64>(1) }
        private struct Missing: Error {}

        let poller: SocketPoller
        private let time: Time
        private let ends = Mutex<[Int32]>([])
        /// Who was called, by name, since that was last asked.
        private let called = Mutex<[Int]>([])
        private let fence = Mutex<SocketReadiness?>(nil)
        private let passes: AsyncStream<Void>, pass: AsyncStream<Void>.Continuation

        init() throws {
            let time = Time()
            self.time = time
            poller = SocketPoller(clock: { time.hours.load(ordering: .relaxed) * SocketPollerTests.hour })
            (passes, pass) = AsyncStream.makeStream()
            let descriptor = try socket(), made = SocketReadiness(descriptor, by: poller) { [pass] _ in pass.yield() }
            guard let made else { throw Missing() }
            fence.withLock { $0 = made }
        }

        /// One that nothing comes to.
        func socket() throws -> Int32 {
            var pair: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            ends.withLock { $0 += pair }
            return pair[0]
        }

        func readiness(_ name: Int, _ descriptor: Int32? = nil) throws -> SocketReadiness {
            try #require(SocketReadiness(descriptor ?? socket(), by: poller) { call in if case .time = call { self.called.withLock { $0.append(name) } } })
        }

        var hours: UInt64 { time.hours.load(ordering: .relaxed) }

        /// Sets the clock, and waits until all that's due then was told.
        ///
        /// - Returns: Who was called since the last time.
        func set(_ hours: UInt64) async -> [Int] {
            time.hours.store(hours, ordering: .relaxed)
            poller.lookAgain()
            // (The first may be told in a turn that began before; the second in the middle of the turn that tells the others; the third is told after it.)
            var iterator = passes.makeAsyncIterator()
            for _ in 0..<3 {
                fence.withLock { $0!.call(at: 0) }
                await iterator.next()
            }
            return called.withLock { called in
                defer { called = [] }
                return called
            }
        }

        deinit {
            fence.withLock { $0?.end() }
            for end in ends.withLock(\.self) { close(end) }
        }
    }

    @Test func `brought forward`() async throws {
        let bench = try Bench(), one = try bench.readiness(1), other = try bench.readiness(2)
        one.call(at: 10 * Self.hour)
        other.call(at: 8 * Self.hour)
        one.call(at: 5 * Self.hour)
        #expect(bench.poller.dueCount == 2)
        #expect(await bench.set(4) == [])
        #expect(await bench.set(5) == [1])
        #expect(await bench.set(9) == [2])
        // Its first time is none any more: the earlier one counted.
        #expect(await bench.set(11) == [] && bench.poller.dueCount == 0)
        one.end()
        other.end()
    }

    /// A wait that's over, and another for longer: the first one's time ends nothing.
    @Test func `put back`() async throws {
        let bench = try Bench(), readiness = try bench.readiness(1)
        async let first = readiness.waitUntilReadable(until: Deadline(time: 5 * Self.hour))
        readiness.wake()
        #expect(await first == .ready)
        async let second = (readiness.waitUntilReadable(until: Deadline(time: 8 * Self.hour)), bench.hours)
        for hours in 5...8 as ClosedRange<UInt64> { _ = await bench.set(hours) }
        #expect(await second == (.timedOut, 8))
        #expect(await bench.set(9) == [] && bench.poller.dueCount == 0)
        readiness.end()
    }

    @Test func `taken away`() async throws {
        let bench = try Bench(), one = try bench.readiness(1), other = try bench.readiness(2)
        one.call(at: 5 * Self.hour)
        other.call(at: 5 * Self.hour)
        one.end()
        #expect(bench.poller.dueCount == 1)
        // (It asks for nothing any more.)
        one.call(at: 0)
        #expect(await one.waitUntilReadable(until: Deadline(time: 1)) == .ready)
        #expect(await bench.set(5) == [2] && bench.poller.dueCount == 0)
        other.end()
    }

    /// A descriptor whose number another connection has now: only the new one's times count, whether the old one said that it was over or not.
    @Test(arguments: [true, false]) func `used again`(isEnded: Bool) async throws {
        let bench = try Bench(), descriptor = try bench.socket(), old = try bench.readiness(1, descriptor)
        old.call(at: 5 * Self.hour)
        if isEnded { old.end() }
        let new = try bench.readiness(2, descriptor)
        #expect(bench.poller.dueCount == 0)
        new.call(at: 8 * Self.hour)
        old.call(at: 3 * Self.hour)
        #expect(await bench.set(7) == [])
        // (One that isn't watched any more can't take away what isn't its own.)
        old.end()
        #expect(await bench.set(8) == [2])
        new.end()
    }

    /// A call that asks for the next one at once, again and again, keeps nobody else from being told.
    @Test func `calls that ask for calls`() async throws {
        let bench = try Bench(), count = Atomic<Int>(0), holder = Mutex<SocketReadiness?>(nil), other = try bench.readiness(2)
        let again = try #require(try SocketReadiness(bench.socket(), by: bench.poller) { _ in
            count.add(1, ordering: .relaxed)
            holder.withLock { $0?.call(at: 0) }
        })
        holder.withLock { $0 = again }
        other.call(at: 5 * Self.hour)
        again.call(at: 0)
        #expect(await bench.set(5) == [2])
        let before = count.load(ordering: .relaxed)
        #expect(await bench.set(6) == [])
        #expect(count.load(ordering: .relaxed) > before)
        holder.withLock { $0 = nil }
        again.end()
        other.end()
    }

    /// Many, whose times change by chance, hour by hour.
    // (Not optimized: in release LLVM crashes when it splits this function at its `await`s, Swift 6.4.4.)
    @Test(arguments: 0..<4 as Range<UInt64>) @_optimize(none) func many(seed: UInt64) async throws {
        var random = SplitMix64(seed: seed), times: [Int: UInt64] = [:]
        let bench = try Bench(), all = try (0..<12).map { try bench.readiness($0) }
        for hours in 2..<60 as Range<UInt64> {
            for _ in 0..<8 {
                let index = Int(random.next() % 12), time = hours + random.next() % 12
                all[index].call(at: time * Self.hour)
                times[index] = min(time, times[index] ?? .max)
            }
            #expect(bench.poller.dueCount <= 12)
            let called = await bench.set(hours), expected = times.filter { $0.value <= hours }.keys.sorted()
            #expect(called.sorted() == expected, "hour \(hours)")
            for index in expected { times[index] = nil }
        }
        for readiness in all { readiness.end() }
        #expect(bench.poller.dueCount == 0)
    }
}
