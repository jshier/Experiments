import Bytes
import BytesQUICTestSupport
import BytesSockets
import BytesTesting
import BytesTestSupport
import HTTP3
import SwurlCore
import Testing
import WebTransport

/// Who's told when something ends: a stream by this end's own doing, or the session, and what can still be read then.
@Suite struct WebTransportEndTests {
    private typealias Tests = WebTransportTests
    private typealias Step = ScriptedQUICServer.Step

    private static var options: WebTransportClientOptions {
        var options = WebTransportClientOptions()
        options.context = ConnectionContext()
        options.transfer.tls.verifies = false
        return options
    }

    private static func connect(_ server: ScriptedQUICServer, _ options: WebTransportClientOptions = options) async throws -> AsyncWebTransport {
        try await AsyncWebTransport.connect(to: "https://127.0.0.1:\(server.port)/", options)
    }

    private static func connectBlocking(_ server: ScriptedQUICServer) throws -> WebTransportClient {
        try WebTransportClient.connect(to: "https://127.0.0.1:\(server.port)/", options, until: Deadline(after: 20_000_000_000, from: now()))
    }

    private static func bytes(_ count: Int) -> [UInt8] { [UInt8](repeating: 1, count: count) }
    private static let bye = Tests.capsule(0x2843, [0, 0, 0, 5] + Array("bye".utf8), isFinal: true)

    private static func wait(until isDone: () -> Bool) async throws {
        while !isDone() {
            try Task.checkCancellation()
            await Task.yield()
        }
    }

    // MARK: - Streams

    /// A task waits to read or write a stream, and another stops, resets, or ends it.
    @Test(.ownThreads(timeLimit: .seconds(30)), arguments: ["stop", "reset", "finish"]) func givenUpWhileWaiting(how: String) async throws {
        var options = ScriptedQUICServer.Options()
        (options.takesDatagrams, options.unidirectionalStreamCount, options.streamWindow) = (true, 100, 5_000)
        let server = try ScriptedQUICServer([[Tests.settings, .waitForRequest, Tests.accepts]], options: options)
        let session = try await Self.connect(server), stream = try await session.openStream()
        async let end: AsyncWebTransport.StreamFailure? = {
            do throws(AsyncWebTransport.StreamFailure) {
                if how == "stop" { _ = try await stream.read() } else { try await stream.write(Self.bytes(40_000_000).span.bytes) }
                return nil
            } catch { return error }
        }()
        try await Self.wait { session.waits.tasks == 1 }
        switch how {
        case "stop": stream.stop()
        case "reset": stream.reset()
        default: stream.finish()
        }
        let failure = await end
        #expect({ if case .ended = failure { true } else { false } }(), "\(String(describing: failure))")
        await session.close()
        _ = server.stop()
    }

    /// What came of a stream before this end stopped it isn't all there was: no read says so.
    @Test(.ownThreads(timeLimit: .seconds(30))) func readAfterStop() async throws {
        let server = try Tests.server([Tests.accepts, .send([0x40, 0x54, 0] + Array("half of".utf8), on: 7, isFinal: false)]), session = try await Self.connect(server)
        let stream = try await session.acceptStream()
        stream.stop()
        await #expect { _ = try await stream.readToEnd() } throws: { if case .ended = $0 as? AsyncWebTransport.StreamFailure { true } else { false } }
        await session.close()
        _ = server.stop()
    }

    /// One stream has used the session's limit up, and what it never sent is free again once it's reset, for others that wait.
    @Test(.ownThreads(timeLimit: .seconds(30)), arguments: [true, false]) func resetMakesRoom(byServer: Bool) async throws {
        var options = ScriptedQUICServer.Options()
        (options.takesDatagrams, options.unidirectionalStreamCount, options.streamWindow) = (true, 100, 1_000)
        let limits: [(UInt64, UInt64)] = [(8, 1), (0x33, 1), (0x20B8_933B, 1), (0x2B61, 10_000), (0x2B64, 100), (0x2B65, 100)]
        let settings = Step.send([0] + Tests.frame(4, limits.flatMap { Tests.varint($0.0) + Tests.varint($0.1) }), on: 3, isFinal: false)
        let server = try ScriptedQUICServer([[settings, .waitForRequest, Tests.accepts] + (byServer ? [.waitForDatagrams(1), .stop(on: 4, code: 0x100)] : [])], options: options)
        var ours = Self.options
        (ours.session.maximumUnreadByteCount, ours.session.maximumBidirectionalStreamCount, ours.session.maximumUnidirectionalStreamCount) = (1 << 20, 10, 10)
        let session = try await Self.connect(server, ours), first = try await session.openStream(), second = try await session.openStream()
        try await first.write(Self.bytes(10_000).span.bytes)
        async let write: Void = second.write(Self.bytes(500).span.bytes)
        try await Self.wait { session.waits.tasks == 1 }
        if byServer { try await session.sendDatagram(("now" as StaticString).bytes) } else { first.reset() }
        try await write
        await session.close()
        _ = server.stop()
    }

    /// Streams the server opens and ends, thousands of them, and nobody takes them: they stay as few as may be open, and go on once somebody does.
    @Test(.ownThreads(timeLimit: .seconds(60))) func streamsNobodyTakes() async throws {
        let count = 1_000
        var steps = [Tests.accepts]
        for id in (0..<count).map({ UInt64(7 + 4 * $0) }) { steps += [.waitForRoom(id), .send([0x40, 0x54, 0], on: id, isFinal: true)] }
        let server = try Tests.server(steps + [.waitForDelivery, .datagram([0, 1])]), session = try await Self.connect(server)
        for index in 0..<count {
            // (128, and two of the three there's room for that are HTTP/3's own, which this server doesn't open.)
            #expect(session.untakenStreamCount <= 130)
            let stream = try await session.acceptStream(), text = try await stream.readToEnd()
            #expect(text.isEmpty && stream.id.rawValue == UInt64(7 + 4 * index))
        }
        // (The server has nothing left to send: it was never without room for good.)
        try await session.readDatagram { _ in }
        await session.close()
        _ = server.stop()
    }

    /// Nothing is kept of streams that are over, and a session with nothing to do has no turns but those that keep it alive.
    @Test(.ownThreads(timeLimit: .seconds(60))) func leavesNothing() async throws {
        let server = try Tests.server([Tests.accepts, .echo(skipping: 3)]), session = try await Self.connect(server)
        for _ in 0..<50 {
            let stream = try await session.openStream()
            try await stream.write(("x" as StaticString).bytes, isLast: true)
            #expect(try await stream.readToEnd() == [0x78])
        }
        #expect(session.waits.streams == 0)
        try await Self.wait { session.waits.nextTurn > now() + 1_000_000_000 }
        // A stream that's only opened is told of nonetheless: the server speaks first on it.
        await session.close()
        _ = server.stop()
    }

    @Test(.ownThreads(timeLimit: .seconds(30))) func serverSpeaksFirst() async throws {
        let server = try Tests.server([Tests.accepts, .waitForStream(4), .send(Array("hello".utf8), on: 4, isFinal: true)])
        let session = try await Self.connect(server)
        try await Self.wait { session.waits.nextTurn > now() + 1_000_000_000 }
        // (Before anything else would have had it look.)
        let turn = session.waits.nextTurn, text = try await session.openStream().readToEnd()
        #expect(text == Array("hello".utf8) && now() < turn)
        await session.close()
        _ = server.stop()
    }

    // MARK: - The session

    /// Datagrams from before the session's end, and streams, are read after it.
    @Test(.ownThreads(timeLimit: .seconds(30))) func lastWords() async throws {
        let server = try Tests.server([
            Tests.accepts, .datagram([0] + Array("one".utf8)), .datagram([0] + Array("two".utf8)), .send([0x40, 0x54, 0] + Array("result".utf8), on: 7, isFinal: true),
            .waitForDelivery, Self.bye,
        ])
        let session = try await Self.connect(server), end = await session.waitUntilClosed()
        #expect({ if case .closed(5, "bye") = end { true } else { false } }(), "\(end)")
        var datagrams: [String] = [], texts: [[UInt8]] = []
        for try await datagram in session.datagrams { datagrams.append(String(decoding: datagram, as: UTF8.self)) }
        for try await stream in session.streams { try await texts.append(stream.readToEnd()) }
        #expect(datagrams == ["one", "two"] && texts == [Array("result".utf8)])
        _ = server.stop()
    }

    /// The same by calls that wait, and with a server that's gone by the time this end sends something: it refuses that, but what it had said is there.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func lastWordsOfServerThatLeft(saysBye: Bool) throws {
        // (A stream that comes with the session's end comes too late: that's the draft's rule.)
        let words = saysBye ? Self.bye : .send([0x40, 0x54, 0] + Array("result".utf8), on: 7, isFinal: true)
        let server = try Tests.server([Tests.accepts, .waitForDatagrams(1), .datagram([0] + Array("one".utf8)), words])
        var datagrams: [String] = [], text = "", end: WebTransportFailure?
        do {
            var session = try Self.connectBlocking(server)
            for index in 0..<3 {
                session.sendDatagram(("go" as StaticString).bytes)
                try session.flush()
                if index == 0 { _ = server.stop() }
            }
            do throws(WebTransportFailure) {
                while true {
                    switch try session.next() {
                    case .datagrams: while session.readDatagram({ datagrams.append(String(copying: UTF8Span(validating: $0)!)) }) {}
                    case let .streamOpened(id), let .readable(id):
                        while session.read(from: id, { text += String(copying: UTF8Span(validating: $0)!); return $0.byteCount }) > 0 {}
                    default: break
                    }
                }
            } catch { end = error }
        }
        #expect(datagrams == ["one"] && text == (saysBye ? "" : "result"), "\(datagrams) \(text)")
        switch end {
        case .closed(5, "bye"): #expect(saysBye)
        case .cut: #expect(!saysBye)
        default: Issue.record("\(String(describing: end))")
        }
    }

    /// This end's reason is the reason, whatever the server answers; also for whoever still wants to send.
    @Test(.ownThreads(timeLimit: .seconds(30)), arguments: ["close", "stop", "vanish"]) func ownReason(answer: String) async throws {
        let step: Step = answer == "close" ? .close(code: 0) : answer == "stop" ? .stopSending(0, code: 0) : .vanish
        let server = try Tests.server([Tests.accepts, .waitForRequestEnd, step]), session = try await Self.connect(server)
        async let end = session.waitUntilClosed(), closing: Void = session.close(code: 7, message: "enough", until: answer == "vanish" ? .in(.milliseconds(50)) : nil)
        do throws(WebTransportFailure) { while true { try await session.sendDatagram(("x" as StaticString).bytes, dropsOldest: true) } } catch {
            #expect({ if case .closed(7, "enough") = error { true } else { false } }(), "sending: \(error)")
        }
        let reason = await end
        #expect({ if case .closed(7, "enough") = reason { true } else { false } }(), "\(reason)")
        await closing
        for try await _ in session.datagrams {}
        _ = server.stop()
    }

    /// A datagram that breaks the rules ends the session for all who wait, though it's found by one that reads.
    @Test(.ownThreads(timeLimit: .seconds(30))) func violation() async throws {
        let server = try Tests.server([Tests.accepts, .waitForDatagrams(1), .datagram([])]), session = try await Self.connect(server)
        async let end = session.waitUntilClosed()
        try await session.sendDatagram(("go" as StaticString).bytes)
        await #expect(throws: WebTransportFailure.self) { try await session.readDatagram { _ in } }
        let reason = await end
        #expect({ if case .violation = reason { true } else { false } }(), "\(reason)")
        _ = server.stop()
    }

    /// The time is over, though a datagram that was told of wasn't read.
    @Test(.timeLimit(.minutes(1))) func deadlineWithUnreadDatagram() throws {
        let server = try Tests.server([Tests.accepts, .datagram([0, 1])])
        do {
            var session = try Self.connectBlocking(server), isTold = false
            if case .datagrams = try session.next() { isTold = true }
            #expect(isTold)
            do throws(WebTransportFailure) {
                _ = try session.next(until: Deadline(time: now()))
                Issue.record("something else")
            } catch { if case .timedOut = error {} else { Issue.record("\(error)") } }
        }
        _ = server.stop()
    }

    /// Taken over from calls that wait, which the server had already asked to finish.
    @Test(.ownThreads(timeLimit: .seconds(30))) func drainingWhenTakenOver() async throws {
        let server = try Tests.server([Tests.accepts, Tests.capsule(0x78AE)])
        func takeOver() throws -> AsyncWebTransport {
            var client = try Self.connectBlocking(server)
            while try client.next() != .draining {}
            return try AsyncWebTransport(client)
        }
        let session = try takeOver()
        try await session.waitUntilDraining()
        #expect(session.isDraining)
        await session.close()
        _ = server.stop()
    }
}
