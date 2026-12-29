import Bytes
import BytesSockets
import BytesTesting
import BytesTestSupport
import Dispatch
import SwurlCore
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
