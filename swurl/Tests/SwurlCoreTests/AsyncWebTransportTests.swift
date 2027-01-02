import Bytes
import BytesQUICTestSupport
import BytesSockets
import BytesTesting
import BytesTestSupport
import Darwin
import SwurlCore
import Synchronization
import Testing
import WebTransport

/// Sessions for tasks, with ``WebTransportTests``' scripted server.
@Suite struct AsyncWebTransportTests {
    typealias Tests = WebTransportTests
    typealias Step = ScriptedQUICServer.Step

    private static func connect(_ server: ScriptedQUICServer) async throws -> AsyncWebTransport {
        var options = WebTransportClientOptions()
        options.context = ConnectionContext()
        options.transfer.tls.verifies = false
        return try await AsyncWebTransport.connect(to: "https://127.0.0.1:\(server.port)/", options)
    }

    /// Many tasks at once, each with streams of its own, and datagrams beside them.
    @Test(.ownThreads(timeLimit: .minutes(1))) func manyTasks() async throws {
        let server = try Tests.server([Tests.accepts, .echo(skipping: 3)])
        let session = try await Self.connect(server)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask {
                    let message = SampleBytes.random(index * 3_000, seed: UInt64(index)), stream = try await session.openStream()
                    try await stream.write(message.span.bytes, isLast: true)
                    #expect(try await stream.readToEnd() == message)
                }
            }
            group.addTask {
                for index in 0..<50 { try await session.sendDatagram([UInt8](repeating: UInt8(index), count: 100).span.bytes) }
                var received: Set<UInt8> = []
                // (On loopback, from one thread to another, none is lost.)
                while received.count < 50 { try await received.insert(session.readDatagram { $0.unsafeLoad(as: UInt8.self) }) }
            }
            try await group.waitForAll()
        }
        await session.close(code: 7, message: "enough")
        guard case .closed(7, "enough") = await session.waitUntilClosed() else { Issue.record("not closed"); return }
        await #expect(throws: WebTransportFailure.self) { try await session.openStream() }
        let client = try #require(server.stop().first)
        #expect(client.violations.isEmpty, "\(client.violations)")
        #expect(client.closeCode == 0x100)
    }

    /// Two tasks that wait for the same thing are cancelled by two threads at once: each handler wakes both, and mustn't have the session's lock then, as resuming a task takes a lock that
    /// cancelling it holds. (With it both threads stood still within the first pairs.)
    @Test(.ownThreads(timeLimit: .seconds(30))) func `cancelled by two threads`() async throws {
        let server = try Tests.server([Tests.accepts, .echo(skipping: 3)]), session = try await Self.connect(server), (turns, turn) = AsyncStream<Void>.makeStream()
        #expect(startDetachedThread {
            for index in 0..<2000 {
                let waiting = Atomic(0), ready = Atomic(0)
                let tasks = (0..<2).map { _ in
                    Task(executorPreference: OwnThreads.executor) {
                        waiting.add(1, ordering: .relaxed)
                        _ = try? await session.readDatagram()
                    }
                }
                // (Right as they begin to wait, and a while after.)
                while waiting.load(ordering: .relaxed) < 2 {}
                let until = now() + UInt64(index % 4) * 2000
                while now() < until {}
                func meet() {
                    ready.add(1, ordering: .relaxed)
                    while ready.load(ordering: .relaxed) < 2 {}
                }
                let first = tasks[0], other = JoinableThread {
                    meet()
                    first.cancel()
                }!
                meet()
                tasks[1].cancel()
                other.join()
            }
            turn.finish()
        })
        for await _ in turns {}
        #expect(!Task.isCancelled)
        await session.close()
        _ = server.stop()
    }

    /// Streams' ends that come at every moment, right between a reader's last look and its wait too.
    @Test(.ownThreads(timeLimit: .minutes(1))) func manyEnds() async throws {
        let server = try Tests.server([Tests.accepts, .echo(skipping: 3)]), session = try await Self.connect(server)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for index in 0..<10 {
                        let message = [UInt8](repeating: UInt8(index), count: 10), stream = try await session.openStream()
                        try await stream.write(message.span.bytes, isLast: true)
                        #expect(try await stream.readToEnd() == message)
                    }
                }
            }
            try await group.waitForAll()
        }
        await session.close()
        _ = server.stop()
    }

    /// Room that one task is told of and another takes: none sleeps through its turn.
    @Test(.ownThreads(timeLimit: .minutes(1))) func sharedRoom() async throws {
        let server = try Tests.server([Tests.accepts, .echo(skipping: 3)]), session = try await Self.connect(server), message = SampleBytes.random(1_500_000, seed: 5)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    let stream = try await session.openStream()
                    async let sent: Void = {
                        for start in stride(from: 0, to: message.count, by: 50_000) {
                            try await stream.write(message.span.bytes.extracting(start..<start + 50_000), isLast: start + 50_000 == message.count)
                        }
                    }()
                    #expect(try await stream.readToEnd() == message)
                    try await sent
                }
            }
            try await group.waitForAll()
        }
        await session.close()
        _ = server.stop()
    }

    /// The server's streams and its end, as sequences give them.
    @Test(.ownThreads(timeLimit: .minutes(1))) func sequences() async throws {
        let server = try Tests.server([
            Tests.accepts, .waitForDatagrams(1), .send([0x40, 0x54, 0] + Array("one".utf8), on: 7, isFinal: true), .datagram([0] + Array("two".utf8)),
            .waitForDelivery, .waitForDatagrams(2), Tests.capsule(0x78AE), .waitForDatagrams(3), Tests.capsule(0x2843, [0, 0, 0, 5] + Array("bye".utf8), isFinal: true),
        ])
        let session = try await Self.connect(server)
        async let datagrams = { var all: [String] = []; for try await bytes in session.datagrams { all.append(String(decoding: bytes, as: UTF8.self)) }; return all }()
        async let texts = { var all: [String] = []; for try await stream in session.streams { try await all.append(String(decoding: stream.readToEnd(), as: UTF8.self)) }; return all }()
        async let end = session.waitUntilClosed()
        #expect(!session.isDraining)
        try await session.sendDatagram(("go" as StaticString).bytes)
        try await session.sendDatagram(("on" as StaticString).bytes)
        try await session.waitUntilDraining()
        try await session.sendDatagram(("end" as StaticString).bytes)
        #expect(try await datagrams == ["two"])
        #expect(try await texts == ["one"])
        guard case .closed(5, "bye") = await end else { Issue.record("not closed"); return }
        _ = server.stop()
    }

    /// What ends a stream: each end's reset and stop, letting go of it, and the session's end.
    @Test(.ownThreads(timeLimit: .minutes(1))) func streamEnds() async throws {
        func code(_ value: UInt64) -> UInt64 { 0x52E4_A40F_A8DB + value + value / 0x1E }
        let server = try Tests.server([
            Tests.accepts, .waitForStream(4), .reset(on: 4, code: code(7), reliableSize: nil), .waitForStream(8), .stop(on: 8, code: code(9)),
            .waitForReset(on: 12), .waitForStream(16), .close(code: 0),
        ])
        let session = try await Self.connect(server)
        let first = try await session.openStream()
        try await first.write(("a" as StaticString).bytes)
        await #expect { try await first.read() } throws: { if case .reset(7) = $0 as? AsyncWebTransport.StreamFailure { true } else { false } }
        let second = try await session.openStream()
        try await second.write(("b" as StaticString).bytes)
        // (Until the stop is there, writes go on.)
        let more = SampleBytes.random(10_000, seed: 1)
        await #expect { while true { try await second.write(more.span.bytes) } } throws: { if case .stopped(9) = $0 as? AsyncWebTransport.StreamFailure { true } else { false } }
        do {
            let third = try await session.openStream()
            try await third.write(("c" as StaticString).bytes)
        }
        let fourth = try await session.openStream()
        try await fourth.write(("d" as StaticString).bytes)
        await #expect { try await fourth.read() } throws: { if case .session = $0 as? AsyncWebTransport.StreamFailure { true } else { false } }
        #expect(session.failure != nil)
        let client = try #require(server.stop().first)
        #expect(client.violations.isEmpty, "\(client.violations)")
        #expect(client.streams[12]?.resetCode == code(0) && client.streams[12]?.stopCode == code(0))
    }

    /// A cancelled task stops waiting, wherever it waits; the session goes on.
    @Test(.ownThreads(timeLimit: .minutes(1))) func cancellation() async throws {
        let server = try Tests.server([Tests.accepts, .echo(skipping: 3)])
        let session = try await Self.connect(server), stream = try await session.openStream()
        try await stream.write(("x" as StaticString).bytes)
        #expect(try await stream.read() == Array("x".utf8))
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await #expect { try await stream.read() } throws: { if case .session(.cancelled) = $0 as? AsyncWebTransport.StreamFailure { true } else { false } } }
            group.addTask { await #expect { try await session.readDatagram { _ in } } throws: { if case .cancelled = $0 as? WebTransportFailure { true } else { false } } }
            group.addTask { await #expect { try await session.acceptStream() } throws: { if case .cancelled = $0 as? WebTransportFailure { true } else { false } } }
            group.addTask { await #expect { try await session.waitUntilDraining() } throws: { if case .cancelled = $0 as? WebTransportFailure { true } else { false } } }
            group.cancelAll()
        }
        try await stream.write(("y" as StaticString).bytes, isLast: true)
        #expect(try await stream.readToEnd() == Array("y".utf8))
        await session.close()
        _ = server.stop()
    }

    /// Whoever waits with a deadline is woken at it, whatever it waits for, and those without one go on; the session and the stream can still be used.
    @Test(.ownThreads(timeLimit: .minutes(1))) func deadlines() async throws {
        let server = try Tests.server([Tests.accepts, .echo(skipping: 3)])
        let session = try await Self.connect(server), stream = try await session.openStream()
        try await stream.write("x")
        #expect(try await stream.read() == Array("x".utf8))
        func isOver(_ error: any Error) -> Bool {
            switch error {
            case WebTransportFailure.timedOut, AsyncWebTransport.StreamFailure.session(.timedOut): true
            default: false
            }
        }
        // One that waits without end, beside those that don't.
        async let datagram = session.readDatagram()
        for deadline in [Deadline(time: now()), .in(.milliseconds(1))] {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await #expect { try await stream.read(until: deadline) } throws: { isOver($0) } }
                group.addTask { await #expect { try await session.readDatagram(until: deadline) } throws: { isOver($0) } }
                group.addTask { await #expect { try await session.acceptStream(until: deadline) } throws: { isOver($0) } }
                group.addTask { await #expect { try await session.waitUntilDraining(until: deadline) } throws: { isOver($0) } }
            }
        }
        #expect(try await session.sendDatagram([1, 2, 3]))
        #expect(try await datagram == [1, 2, 3])
        try await stream.write("yz", isLast: true)
        // (What's there is given, however late it is.)
        #expect(try await stream.readToEnd(until: .in(.seconds(50))) == Array("yz".utf8))
        await session.close()
        _ = server.stop()
    }

    /// More than was to be read is another thing than this end having given up.
    @Test(.ownThreads(timeLimit: .minutes(1))) func tooLong() async throws {
        let server = try Tests.server([Tests.accepts, .echo(skipping: 3)])
        let session = try await Self.connect(server), stream = try await session.openStream()
        try await stream.write("four", isLast: true)
        await #expect { try await stream.readToEnd(atMost: 3) } throws: { if case .tooLong = $0 as? AsyncWebTransport.StreamFailure { true } else { false } }
        await session.close()
        _ = server.stop()
    }

    /// Much more each way than any buffer holds: whoever writes waits for whoever reads.
    @Test(.ownThreads(timeLimit: .minutes(1))) func backpressure() async throws {
        let server = try Tests.server([Tests.accepts, .echo(skipping: 3)])
        let session = try await Self.connect(server), stream = try await session.openStream(), message = SampleBytes.random(6_000_000, seed: 3)
        async let sent: Void = stream.write(message.span.bytes, isLast: true)
        let received = try await stream.readToEnd()
        try await sent
        #expect(received == message)
        await session.close()
        _ = server.stop()
    }

    /// Tasks on the thread that waits for the sockets: many streams at once, and much more than any buffer holds, which takes the session's own task too. None has another thread.
    @Test(.ownThreads(timeLimit: .minutes(1))) func onTheSharedThread() async throws {
        let server = try Tests.server([Tests.accepts, .echo(skipping: 3)])
        let threads = try await withTaskExecutorPreference(AsyncWebTransport.executor) {
            let session = try await Self.connect(server)
            let threads = try await withThrowingTaskGroup(of: Set<UInt>.self) { group in
                for index in 0..<20 {
                    group.addTask {
                        let message = SampleBytes.random(index == 0 ? 3_000_000 : index * 3_000, seed: UInt64(index)), stream = try await session.openStream()
                        async let sent: Void = stream.write(message.span.bytes, isLast: true)
                        #expect(try await stream.readToEnd() == message)
                        try await sent
                        return [UInt(bitPattern: pthread_self())]
                    }
                }
                return try await group.reduce(into: Set<UInt>()) { $0.formUnion($1) }
            }
            await session.close()
            return threads
        }
        #expect(threads.count == 1)
        let client = try #require(server.stop().first)
        #expect(client.violations.isEmpty, "\(client.violations)")
    }

    /// Letting go of a session closes it.
    @Test(.ownThreads(timeLimit: .minutes(1))) func letGo() async throws {
        let server = try Tests.server([Tests.accepts])
        do { _ = try await Self.connect(server) }
        let client = try #require(server.stop().first)
        #expect(client.streams[0]?.isComplete == true)
        #expect(client.closeCode == 0x100)
    }
}
