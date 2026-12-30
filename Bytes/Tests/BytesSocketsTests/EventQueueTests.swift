import BytesSockets
import BytesTesting
import Darwin
import Testing

@Suite(.timeLimit(.minutes(1)))
struct EventQueueTests {
    private struct Missing: Error {}

    /// Two sockets connected to each other, closed with it.
    private final class Pair {
        private(set) var own: Int32 = -1, other: Int32 = -1

        init() throws {
            var ends: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw Missing() }
            (own, other) = (ends[0], ends[1])
        }

        func say(_ count: Int = 1) { #expect(write(other, [UInt8](repeating: 1, count: count), count) == count) }
        func hear() -> Int { [UInt8](repeating: 0, count: 100_000).withUnsafeBytes { read(own, UnsafeMutableRawPointer(mutating: $0.baseAddress!), $0.count) } }

        func closeOther() {
            close(other)
            other = -1
        }

        deinit {
            close(own)
            if other >= 0 { close(other) }
        }
    }

    /// What there is right now.
    private static func events(_ queue: inout EventQueue) -> [EventQueue.Event?] {
        let count = queue.wait(until: Deadline(time: 0))
        var events: [EventQueue.Event?] = []
        // (A loop: Swift 6.4.4 crashes over `map(queue.event)`, a method of a `~Copyable` value.)
        for index in 0..<count { events.append(queue.event(at: index)) }
        return events
    }

    /// A connection can be made before the client first waits: the wake that says so must not be lost.
    @Test func aWakeBeforeTheFirstWait() {
        guard var queue = EventQueue() else {
            Issue.record("no descriptor left")
            return
        }
        queue.waker.wake()
        #expect(queue.wait(until: Deadline(time: 0)) == 1)
        guard case .woken = queue.event(at: 0) else {
            Issue.record("not woken")
            return
        }
        // Once each.
        #expect(queue.wait(until: Deadline(time: 0)) == 0)
    }

    /// Several wakes before a wait are one.
    @Test func `wakes gather`() throws {
        guard var queue = EventQueue() else { throw Missing() }
        for _ in 0..<5 { queue.waker.wake() }
        #expect(Self.events(&queue) == [.woken])
        #expect(Self.events(&queue).isEmpty)
    }

    /// For as long as there's something to read; not before, and not once it isn't watched.
    @Test func reading() throws {
        guard var queue = EventQueue() else { throw Missing() }
        let first = try Pair(), second = try Pair()
        queue.watchReading(first.own, true)
        queue.watchReading(second.own, true)
        #expect(Self.events(&queue).isEmpty)
        first.say()
        #expect(Self.events(&queue) == [.readable(first.own)] && Self.events(&queue) == [.readable(first.own)])
        second.say()
        #expect(Set(Self.events(&queue).compactMap(\.self).map { "\($0)" }).count == 2)
        #expect(first.hear() == 1)
        #expect(Self.events(&queue) == [.readable(second.own)])
        queue.watchReading(second.own, false)
        #expect(Self.events(&queue).isEmpty)
        // Its end is something to read.
        first.closeOther()
        #expect(Self.events(&queue) == [.readable(first.own)] && first.hear() == 0)
    }

    @Test func `reading, once`() throws {
        guard var queue = EventQueue() else { throw Missing() }
        let pair = try Pair()
        pair.say()
        queue.watchReadingOnce(pair.own)
        #expect(Self.events(&queue) == [.readable(pair.own)])
        #expect(Self.events(&queue).isEmpty)
        queue.watchReadingOnce(pair.own)
        #expect(Self.events(&queue) == [.readable(pair.own)])
    }

    /// Only once so many bytes are there, or it has ended.
    @Test func `reading so much`() throws {
        guard var queue = EventQueue() else { throw Missing() }
        let pair = try Pair()
        queue.watchReading(pair.own, atLeast: 100)
        pair.say(99)
        #expect(Self.events(&queue).isEmpty)
        pair.say()
        #expect(Self.events(&queue) == [.readable(pair.own)])
        #expect(pair.hear() == 100)
        // Changed from one wait to the next.
        pair.say(10)
        #expect(Self.events(&queue).isEmpty)
        queue.watchReading(pair.own, atLeast: 1)
        #expect(Self.events(&queue) == [.readable(pair.own)])
        queue.watchReading(pair.own, atLeast: 1000)
        #expect(Self.events(&queue).isEmpty)
        pair.closeOther()
        #expect(Self.events(&queue) == [.readable(pair.own)])
    }

    @Test func writing() throws {
        guard var queue = EventQueue() else { throw Missing() }
        let pair = try Pair()
        _ = fcntl(pair.own, F_SETFL, O_NONBLOCK)
        queue.watchWriting(pair.own, true)
        #expect(Self.events(&queue) == [.writable(pair.own)])
        // Full: not until the other end has read.
        let bytes = [UInt8](repeating: 0, count: 4096)
        while write(pair.own, bytes, bytes.count) > 0 {}
        #expect(Self.events(&queue).isEmpty)
        var room = [UInt8](repeating: 0, count: 1 << 20)
        #expect(read(pair.other, &room, room.count) > 0)
        #expect(Self.events(&queue) == [.writable(pair.own)])
        queue.watchWriting(pair.own, false)
        #expect(Self.events(&queue).isEmpty)
        queue.watchWritingOnce(pair.own)
        #expect(Self.events(&queue) == [.writable(pair.own)] && Self.events(&queue).isEmpty)
    }

    /// What was asked for about a descriptor that's closed before the wait isn't asked of the next one with its number.
    @Test func forgetting() throws {
        guard var queue = EventQueue() else { throw Missing() }
        let pair = try Pair(), other = try Pair()
        pair.say()
        other.say()
        queue.watchReading(pair.own, true)
        queue.watchWriting(pair.own, true)
        queue.watchReading(other.own, true)
        queue.forget(pair.own)
        #expect(Self.events(&queue) == [.readable(other.own)])
    }

    /// Something never watched, or not a descriptor at all.
    @Test func `what can't be watched`() throws {
        guard var queue = EventQueue() else { throw Missing() }
        let pair = try Pair()
        queue.watchReading(pair.own, false)
        #expect(Self.events(&queue) == [nil])
        // It's said to be readable: reading it says what's wrong.
        queue.watchReading(1_000_000, true)
        #expect(Self.events(&queue) == [.readable(1_000_000)])
    }

    /// One that stays open is watched no longer, whatever was watched of it, and whether the queue has told the system yet.
    @Test(arguments: [(true, false), (false, true), (true, true), (false, false)], [false, true]) func release(_ watched: (reading: Bool, writing: Bool), isTold: Bool) throws {
        guard var queue = EventQueue() else { throw Missing() }
        let pair = try Pair()
        pair.say()
        if watched.reading { queue.watchReading(pair.own, true) }
        if watched.writing { queue.watchWriting(pair.own, true) }
        if isTold { #expect(Self.events(&queue).count == (watched.reading ? 1 : 0) + (watched.writing ? 1 : 0)) }
        queue.release(pair.own)
        #expect(Self.events(&queue).isEmpty)
        // Its next owner may watch it with the same queue.
        queue.watchReading(pair.own, true)
        #expect(Self.events(&queue) == [.readable(pair.own)])
    }

    /// A signal nothing else here uses.
    @Test func signals() throws {
        guard var queue = EventQueue() else { throw Missing() }
        queue.watchSignal(SIGINFO)
        #expect(Self.events(&queue).isEmpty)
        kill(getpid(), SIGINFO)
        #expect(queue.wait(until: Deadline(after: 30_000_000_000, from: now())) == 1 && queue.event(at: 0) == .signal(SIGINFO))
        #expect(Self.events(&queue).isEmpty)
    }

    /// One queue in another, or in `poll`.
    @Test func `a queue to wait for`() throws {
        guard var queue = EventQueue(), var outer = EventQueue() else { throw Missing() }
        outer.watchReading(queue.pollDescriptor, true)
        #expect(Self.events(&outer).isEmpty)
        #expect(waitUntilReady(queue.pollDescriptor, for: Int16(POLLIN), Deadline(time: 1)) == 0)
        queue.waker.wake()
        #expect(Self.events(&outer) == [.readable(queue.pollDescriptor)])
        #expect(waitUntilReady(queue.pollDescriptor, for: Int16(POLLIN), .none) & Int16(POLLIN) != 0)
        #expect(Self.events(&queue) == [.woken])
        #expect(Self.events(&outer).isEmpty)
    }

    /// More events than one wait takes come with the next.
    @Test func `many at once`() throws {
        guard var queue = EventQueue() else { throw Missing() }
        let pairs = try (0..<100).map { _ in try Pair() }
        for pair in pairs {
            pair.say()
            queue.watchReading(pair.own, true)
        }
        var seen: Set<Int32> = []
        while seen.count < pairs.count {
            let events = Self.events(&queue)
            try #require(!events.isEmpty)
            for case let .readable(descriptor)? in events {
                seen.insert(descriptor)
                queue.watchReading(descriptor, false)
            }
        }
        #expect(seen == Set(pairs.map(\.own)))
    }

    /// It waits as long as it's told, and no less.
    @Test func `a deadline`() throws {
        guard var queue = EventQueue() else { throw Missing() }
        let start = now()
        #expect(queue.wait(until: Deadline(after: 2_000_000, from: start)) == 0)
        #expect(now() >= start + 2_000_000)
    }
}
