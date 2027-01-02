import Bytes
import BytesSockets
import BytesTesting
import BytesTestSupport
import Dispatch
import SwurlCore
import Synchronization
import Testing
import WebSocket

/// Tasks that wait for one WebSocket together, for as long as they should and no longer.
@Suite struct AsyncWebSocketWaitingTests {
    private static let words = [0x81, 3] + Array("one".utf8) + [0x81, 3] + Array("two".utf8)

    /// Two messages that come together are two tasks', whichever of them is woken.
    @Test(.ownThreads(timeLimit: .seconds(30))) func `messages for several`() async throws {
        let server = try WebSocketScript.serve { descriptor in while WebSocketScript.hear(7, from: descriptor) != nil { WebSocketScript.say(Self.words, to: descriptor) } }
        do {
            let socket = try await AsyncWebSocket.connect(to: "ws://127.0.0.1:\(server.port)/")
            for _ in 0..<500 {
                async let first = socket.receive()
                async let second = socket.receive()
                try await socket.send("a")
                #expect(try await Set([#require(first).text, #require(second).text]) == ["one", "two"])
            }
        }
        server.stop()
    }

    /// A message is there: a task that was cancelled doesn't get it, so that a loop over a busy WebSocket ends. Another does.
    @Test(.ownThreads(timeLimit: .seconds(30))) func `cancelled with a message there`() async throws {
        let server = try WebSocketScript.serve(following: Self.words) { WebSocketScript.hearAll(from: $0) }
        do {
            let socket = try await AsyncWebSocket.connect(to: "ws://127.0.0.1:\(server.port)/")
            #expect(try await socket.receive()?.text == "one")
            let result = await Task(executorPreference: OwnThreads.executor) {
                withUnsafeCurrentTask { $0!.cancel() }
                return try await socket.receive()
            }.result
            if case .failure(WebSocketFailure.cancelled) = result {} else { Issue.record("\(result)") }
            #expect(try await socket.receive()?.text == "two")
        }
        server.stop()
    }

    /// What was sent before gets there, though the task was cancelled before it closes: more than the system takes at once, and a server that begins to read only then.
    @Test(.ownThreads(timeLimit: .seconds(30))) func `closed by a cancelled task`() async throws {
        let count = 900_000, isClosing = Atomic(false), (results, result) = AsyncStream<Bool>.makeStream()
        let server = try WebSocketScript.serve { descriptor in
            while !isClosing.load(ordering: .relaxed) { sched_yield() }
            // (The message under a head of fourteen bytes, then a masked Close with its code.)
            let isWhole = WebSocketScript.hear(count + 14, from: descriptor) != nil && WebSocketScript.hear(8, from: descriptor)?.first == 0x88
            WebSocketScript.say([0x88, 2, 0x03, 0xE8], to: descriptor)
            result.yield(isWhole)
            result.finish()
            WebSocketScript.hearAll(from: descriptor)
        }
        do {
            let socket = try await AsyncWebSocket.connect(to: "ws://127.0.0.1:\(server.port)/")
            try await socket.send([UInt8](repeating: 1, count: count).span.bytes, as: .binary)
            await Task(executorPreference: OwnThreads.executor) {
                withUnsafeCurrentTask { $0!.cancel() }
                isClosing.store(true, ordering: .relaxed)
                await socket.close(until: .in(.seconds(20)))
            }.value
            #expect(socket.closeCode == .normal)
            for await isWhole in results { #expect(isWhole) }
        }
        server.stop()
    }

    /// (With a sanitizer the other tests keep every core busy, and as many yields take half a minute.)
    private static let turns = isSanitizedBuild ? 300 : 3000

    /// One who comes by without having waited, and finds nothing more, doesn't take it from another that waits: what comes next is told to that one.
    @Test(.ownThreads(timeLimit: .seconds(30))) func `one waits and another comes by`() async throws {
        let server = try WebSocketScript.serve { descriptor in while WebSocketScript.hear(7, from: descriptor) != nil { WebSocketScript.say([0x81, 1, 0x61], to: descriptor) } }
        do {
            let socket = try await AsyncWebSocket.connect(to: "ws://127.0.0.1:\(server.port)/")
            for turn in 0..<Self.turns {
                let waiting = Task(executorPreference: OwnThreads.executor) { try await socket.receive()?.text }
                // (At every moment of the other's wait.)
                for _ in 0..<(turn % 50) { sched_yield() }
                try await socket.send("a")
                let other = Task(executorPreference: OwnThreads.executor) { try await socket.receive()?.text }
                try await socket.send("a")
                #expect(try await [waiting.value, other.value] == ["a", "a"])
            }
        }
        server.stop()
    }

    /// Closing ends every wait, whether or not the server answers.
    @Test(.ownThreads(timeLimit: .seconds(30)), arguments: [false, true]) func `closed while others wait`(answers: Bool) async throws {
        let server = try WebSocketScript.serve { descriptor in
            // (A masked Close with its code.)
            if answers, WebSocketScript.hear(8, from: descriptor) != nil { WebSocketScript.say([0x88, 2, 0x03, 0xE8], to: descriptor) }
            WebSocketScript.hearAll(from: descriptor)
        }
        do {
            let socket = try await AsyncWebSocket.connect(to: "ws://127.0.0.1:\(server.port)/")
            let waiting = (0..<3).map { _ in Task(executorPreference: OwnThreads.executor) { try await socket.receive() } }
            while socket.waitingReceiverCount < 3 { await Task.yield() }
            await socket.close(until: answers ? nil : WebSocketScript.past)
            for task in waiting {
                switch await task.result {
                case let .success(message): #expect(message == nil && answers)
                case let .failure(error): if case .closing = error as? WebSocketFailure {} else { Issue.record(error) }
                }
            }
            await #expect(throws: WebSocketFailure.self) { try await socket.send("a") }
        }
        // (It has heard the end, though `socket` may still be there.)
        server.stop()
    }

    /// Whoever waits for less to be queued goes on when there is, or in time.
    @Test(.ownThreads(timeLimit: .seconds(30))) func `sending more than the server takes`() async throws {
        let isOver = DispatchSemaphore(value: 0)
        // (It takes the four messages and no more: one that went on reading would make room for the ping now and then.)
        let server = try WebSocketScript.serve { descriptor in
            guard WebSocketScript.hear(4 * 16 << 20, from: descriptor) != nil else { return }
            isOver.wait()
            WebSocketScript.hearAll(from: descriptor)
        }
        do {
            defer { isOver.signal() }
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            let socket = try await AsyncWebSocket.connect(to: "ws://127.0.0.1:\(server.port)/"), message = [UInt8](repeating: 1, count: 16 << 20)
            // The first may go in part; it isn't taken any sooner for being asked by several.
            let senders = (0..<4).map { _ in
                Task(executorPreference: OwnThreads.executor) {
                    continuation.yield()
                    try await socket.send(message.span.bytes, as: .binary)
                }
            }
            for await _ in stream.prefix(4) {}
            for sender in senders { try await sender.value }
            await #expect(throws: WebSocketFailure.self) { while true { try await socket.send(message.span.bytes, as: .binary, until: WebSocketScript.past) } }
            // A ping waits as a message does, and no longer.
            await #expect { try await socket.sendPing(until: WebSocketScript.past) } throws: { if case .timedOut = $0 as? WebSocketFailure { true } else { false } }
        }
        server.stop()
    }

    /// What's given a message can't use what gives it: nothing is known there of its pings, rather than it waiting for itself.
    @Test(.ownThreads(timeLimit: .seconds(30))) func `used from its own closure`() async throws {
        let server = try WebSocketScript.serve(following: Self.words) { WebSocketScript.hearAll(from: $0) }
        do {
            let socket = try await AsyncWebSocket.connect(to: "ws://127.0.0.1:\(server.port)/")
            let isUnknown = try await socket.receive { _ in socket.roundTrip == nil }
            #expect(isUnknown == true)
            // Afterwards it can.
            try await socket.sendPing()
            #expect(try await socket.receive()?.text == "two")
        }
        server.stop()
    }

    @Test(.ownThreads(timeLimit: .seconds(30))) func `memory after a large message`() async throws {
        let large = [0x82, 127, 0, 0, 0, 0, 0, 0x10, 0, 0] + [UInt8](repeating: 1, count: 1 << 20)
        let server = try WebSocketScript.serve(following: large) { WebSocketScript.hearAll(from: $0) }
        do {
            let socket = try await AsyncWebSocket.connect(to: "ws://127.0.0.1:\(server.port)/")
            #expect(try await socket.receive()?.bytes.count == 1 << 20)
            socket.rest(at: now())
            #expect(socket.messageCapacity >= 1 << 20)
            socket.rest(at: now() + 10_000_000_000)
            #expect(socket.messageCapacity <= 128 << 10)
        }
        server.stop()
    }
}
