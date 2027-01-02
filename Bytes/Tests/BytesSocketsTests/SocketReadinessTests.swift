import Bytes
import BytesSockets
import BytesSocketsAsync
import BytesTesting
import Darwin
import Synchronization
import Testing

struct SocketReadinessTests {
    /// Two sockets connected to each other, the first of which doesn't block.
    private final class Pair: Sendable {
        let own: Int32, other: Int32

        init() throws {
            var ends: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
            (own, other) = (ends[0], ends[1])
            SocketOptions.setNonblocking(own, true)
        }

        func say(_ text: String) { #expect(SocketCalls.send(text.utf8Span.span.bytes, to: other) == text.utf8.count) }

        /// All there is, as whoever waits has to have read it.
        func hear() -> String {
            var buffer = ByteBuffer(capacity: 100)
            while buffer.receive(from: own) > 0 {}
            return String(validUTF8PrefixOf: buffer.unread)
        }

        deinit {
            close(own)
            close(other)
        }
    }

    private static let past = Deadline(time: 1)

    /// Calls that came, for a task to wait for.
    private static func calls() -> (AsyncStream<SocketReadiness.Call>.Iterator, @Sendable (SocketReadiness.Call) -> Void) {
        let (stream, continuation) = AsyncStream<SocketReadiness.Call>.makeStream()
        return (stream.makeAsyncIterator(), { continuation.yield($0) })
    }

    @Test(.ownThreads(timeLimit: .seconds(30))) func reading() async throws {
        let pair = try Pair(), readiness = try #require(SocketReadiness(pair.own))
        #expect(await readiness.waitUntilReadable(until: Self.past) == .timedOut)
        for text in ["one", "two"] {
            async let outcome = readiness.waitUntilReadable()
            pair.say(text)
            #expect(await outcome == .ready)
            #expect(pair.hear() == text)
        }
        readiness.end()
    }

    /// A task that waits is told and cancelled at the same moment, by two threads. Resuming it takes a lock that cancelling it holds while the handler runs: with the lock of the
    /// waiting list held too, both stood still within twenty turns, and with them the thread that waits for all sockets.
    @Test(.ownThreads(timeLimit: .seconds(30))) func `told and cancelled at once`() async throws {
        let readiness = try #require(SocketReadiness { _ in }), (turns, turn) = AsyncStream<Void>.makeStream()
        // (On a thread of its own, which a failure leaves behind: nothing ends one that stands still.)
        #expect(startDetachedThread {
            for _ in 0..<5000 {
                let isWaiting = Atomic(false), ready = Atomic(0)
                let task = Task(executorPreference: OwnThreads.executor) {
                    isWaiting.store(true, ordering: .relaxed)
                    _ = await readiness.waitUntilReadable()
                }
                while !isWaiting.load(ordering: .relaxed) {}
                func meet() {
                    ready.add(1, ordering: .relaxed)
                    while ready.load(ordering: .relaxed) < 2 {}
                }
                let teller = JoinableThread {
                    meet()
                    readiness.tell()
                }!
                meet()
                task.cancel()
                teller.join()
            }
            turn.finish()
        })
        for await _ in turns {}
        #expect(!Task.isCancelled)
        readiness.end()
    }

    /// Without a queue nothing is ever told, not even a deadline: it says so at once, and the next one tries again.
    @Test(.ownThreads(timeLimit: .seconds(30))) func `no queue to be had`() async throws {
        let isAvailable = Atomic<Bool>(false), pair = try Pair()
        let poller = SocketPoller {
            if isAvailable.load(ordering: .relaxed) { return kqueue() }
            errno = EMFILE
            return -1
        }
        #expect(SocketReadiness(pair.own, by: poller) == nil && errno == EMFILE)
        isAvailable.store(true, ordering: .relaxed)
        let readiness = try #require(SocketReadiness(pair.own, by: poller))
        #expect(await readiness.waitUntilReadable(until: Self.past) == .timedOut)
        readiness.end()
    }

    @Test func `what isn't a descriptor`() { #expect(SocketReadiness(10_000) == nil && errno == EBADF) }

    /// One without a descriptor hears what it's told, and has times and calls like any other.
    @Test(.ownThreads(timeLimit: .seconds(30))) func `told by others`() async throws {
        var (calls, onCall) = Self.calls()
        let readiness = try #require(SocketReadiness(onCall: onCall)), others = try (0..<3).map { _ in try #require(SocketReadiness { _ in }) }
        #expect(await readiness.waitUntilReadable(until: Self.past) == .timedOut)
        // To a task that waits, or before it does; once for however much came.
        async let outcome = readiness.waitUntilReadable()
        readiness.tell()
        #expect(await outcome == .ready)
        for _ in 0..<2 { readiness.tell() }
        #expect(await readiness.waitUntilReadable() == .ready)
        #expect(await readiness.waitUntilReadable(until: Self.past) == .timedOut)
        // By a call, if that's asked for: one for each time it is. What's been told since the last look says so at once.
        #expect(readiness.watchReading())
        readiness.tell()
        #expect(await calls.next() == .time)
        #expect(!readiness.watchReading() && readiness.watchReading())
        readiness.tell()
        #expect(await calls.next() == .time)
        // There's no telling when there's room to send: a moment later.
        readiness.watchWriting()
        #expect(await calls.next() == .time)
        // Its place is another's after its end, who hears nothing of the former's.
        for other in others { other.end() }
        readiness.end()
        readiness.tell()
        var (laterCalls, onLaterCall) = Self.calls()
        let later = try #require(SocketReadiness(onCall: onLaterCall))
        readiness.tell()
        #expect(await readiness.waitUntilReadable() == .ready)
        #expect(await later.waitUntilReadable(until: Self.past) == .timedOut)
        #expect(later.watchReading())
        later.tell()
        #expect(await laterCalls.next() == .time)
        later.end()
    }

    /// The other side says no more: reading never waits again, but sending does.
    @Test(.ownThreads(timeLimit: .seconds(30))) func `half closed`() async throws {
        let pair = try Pair(), readiness = try #require(SocketReadiness(pair.own))
        shutdown(pair.other, SHUT_WR)
        for _ in 0..<3 { #expect(await readiness.waitUntilReadable() == .ready) }
        #expect(await readiness.waitForSending(since: readiness.sendingTurn, until: Self.past) == .timedOut)
        readiness.end()
    }

    /// Whoever is woken between looking and waiting doesn't wait.
    @Test(.ownThreads(timeLimit: .seconds(30))) func wakes() async throws {
        let pair = try Pair(), readiness = try #require(SocketReadiness(pair.own)), turn = readiness.sendingTurn
        readiness.wakeSenders()
        #expect(await readiness.waitForSending(since: turn) == .ready)
        #expect(await readiness.waitForSending(since: readiness.sendingTurn, until: Self.past) == .timedOut)
        // Its end wakes all, and whoever comes later.
        async let reader = readiness.waitUntilReadable()
        async let sender = readiness.waitForSending(since: readiness.sendingTurn)
        readiness.end()
        #expect(await reader == .ready)
        #expect(await sender == .ready)
        #expect(await readiness.waitForSending(since: readiness.sendingTurn) == .ready)
    }

    /// Whoever waits is woken, or whoever waits next, once.
    @Test(.ownThreads(timeLimit: .seconds(30))) func `waking a reader`() async throws {
        let pair = try Pair(), readiness = try #require(SocketReadiness(pair.own))
        for _ in 0..<100 {
            async let waiting = readiness.waitUntilReadable()
            // (Before it waits, or while it does.)
            readiness.wake()
            #expect(await waiting == .ready)
        }
        #expect(await readiness.waitUntilReadable(until: Self.past) == .timedOut)
        // However often that was.
        readiness.wake()
        readiness.wake()
        #expect(await readiness.waitUntilReadable() == .ready)
        #expect(await readiness.waitUntilReadable(until: Self.past) == .timedOut)
        // A sender that watches what comes takes none of that: it's for whoever is about to wait.
        readiness.wake()
        #expect(readiness.watchReading())
        #expect(await readiness.waitUntilReadable(until: Self.past) == .ready)
        // What comes afterwards is still told.
        pair.say("x")
        #expect(await readiness.waitUntilReadable() == .ready)
        readiness.end()
    }

    @Test(.ownThreads(timeLimit: .seconds(30))) func `calls`() async throws {
        let pair = try Pair()
        var (calls, note) = Self.calls()
        let readiness = try #require(SocketReadiness(pair.own, onCall: note))
        readiness.watchWriting()
        #expect(await calls.next() == .ready)
        readiness.call(at: 1)
        #expect(await calls.next() == .time)
        #expect(readiness.watchReading())
        pair.say("x")
        #expect(await calls.next() == .ready)
        // (Nobody has waited for that yet: it's told once more, and then there's nothing.)
        #expect(!readiness.watchReading())
        #expect(readiness.watchReading())
        readiness.end()
    }

    @Test(.ownThreads(timeLimit: .seconds(30))) func cancellation() async throws {
        let pair = try Pair(), readiness = try #require(SocketReadiness(pair.own))
        let waiting = Task(executorPreference: OwnThreads.executor) { await (readiness.waitUntilReadable(), readiness.waitForSending(since: readiness.sendingTurn)) }
        waiting.cancel()
        #expect(await waiting.value == (.cancelled, .cancelled))
        readiness.end()
    }
}
