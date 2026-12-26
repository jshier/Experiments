import Bytes
import BytesJSON
import BytesSockets
import BytesTesting
import BytesTestSupport
import Darwin
import Dispatch
import Foundation
import SwerfCore
import SwerfTestSupport
import Synchronization
import Testing

/// Others that hang up, lie, or say nothing. After each the server takes the next test.
@Suite(.networkTurns, .ownThreads(timeLimit: .minutes(1)))
struct HostilePeerTests {
    private static let cookie = Array(String(repeating: "c", count: 36).utf8) + [0]
    private static let parameters: JSONValue = ["tcp": true, "omit": 0, "time": 0, "num": 1000, "blockcount": 0, "parallel": 1, "len": 1000, "client_version": "3.22.2"]

    private static func bytes(_ states: TestState...) -> [UInt8] { states.map { UInt8(bitPattern: $0.rawValue) } }

    private static func message(_ value: JSONValue) -> [UInt8] {
        let text = value.text(.compact)
        return (0..<4).map { UInt8(truncatingIfNeeded: text.count >> (24 - 8 * $0)) } + text
    }

    /// The server's failure code, as it tells it: `SERVER_ERROR` and two numbers.
    private static func code(_ bytes: [UInt8]) -> Int32? {
        guard let start = bytes.firstIndex(of: 0xFE), bytes.count >= start + 9 else { return nil }
        return bytes[(start + 1)..<(start + 5)].reduce(0) { $0 << 8 | Int32($1) }
    }

    /// How far a client gets before it does what it shouldn't.
    enum Stage: Int, CaseIterable {
        case connected, cookie, parameters, creatingStreams, running, ended, results
    }

    /// What a client of our own has open.
    private final class Peer {
        let control: Socket
        var streams: [Socket] = []

        init(_ port: Int, to stage: Stage, parameters: JSONValue = HostilePeerTests.parameters) throws {
            control = try #require(Socket.connected(SOCK_STREAM, to: UInt16(port)))
            guard stage.rawValue >= Stage.cookie.rawValue else { return }
            control.send(HostilePeerTests.cookie)
            #expect(control.receive(1) == HostilePeerTests.bytes(.exchangingParameters))
            guard stage.rawValue >= Stage.parameters.rawValue else { return }
            control.send(HostilePeerTests.message(parameters))
            #expect(control.receive(1) == HostilePeerTests.bytes(.creatingStreams))
            guard stage.rawValue >= Stage.creatingStreams.rawValue else { return }
            try streams.append(#require(Socket.connected(SOCK_STREAM, to: UInt16(port))))
            streams[0].send(HostilePeerTests.cookie)
            #expect(control.receive(2) == HostilePeerTests.bytes(.start, .running))
            guard stage.rawValue >= Stage.ended.rawValue else { return }
            streams[0].send([UInt8](repeating: 1, count: 1000))
            control.send(HostilePeerTests.bytes(.end))
            #expect(control.receive(1) == HostilePeerTests.bytes(.exchangingResults))
            guard stage.rawValue >= Stage.results.rawValue else { return }
            control.send(HostilePeerTests.message(HostilePeerTests.results(streamID: 1)))
            let size = control.receive(4).reduce(0) { $0 << 8 | Int($1) }
            #expect(control.receive(size + 1).last == HostilePeerTests.bytes(.displayingResults)[0])
        }
    }

    private static func results(streamID: Int64) -> JSONValue {
        [
            "cpu_util_total": 1, "cpu_util_user": 1, "cpu_util_system": 0, "sender_has_retransmits": 0,
            "streams": [["id": .integer(streamID), "bytes": 1000, "retransmits": 0, "jitter": 0, "errors": 0, "packets": 0, "start_time": 0, "end_time": 1]],
        ]
    }

    /// A test that's soon over.
    private static let small: TestSettings = {
        var settings = TestSettings()
        settings.duration = 0
        settings.byteCount = 1000
        settings.blockByteCount = 1000
        return settings
    }()

    /// Has `body` misbehave, and then somebody else do a whole test.
    ///
    /// - Returns: How the first one ended, and what the server said of it.
    private func afterwards(_ change: (inout ServerOptions) -> Void = { _ in }, _ body: (Int) throws -> Void) throws -> (Result<Server.Outcome, TestFailure>, [String]) {
        let server = try RunningServer(tests: 2, change), client = Recorder()
        try body(server.port)
        // (While the server is still busy with the first one's end, it sends others away.)
        while true {
            do throws(TestFailure) {
                try runClient(server.port, Self.small, client)
                break
            } catch { guard error.code == .accessDenied else { throw error } }
        }
        server.finish()
        #expect(client.received == 1000 && server.results.last == .success(.finished))
        return (server.results[0], server.recorders[0].messages)
    }

    private static func code(of result: Result<Server.Outcome, TestFailure>) -> TestFailure.Code? {
        if case let .failure(failure) = result { failure.code } else { nil }
    }

    @Test(arguments: Stage.allCases, [false, true]) func `a client that hangs up`(stage: Stage, resets: Bool) throws {
        let (result, _) = try afterwards { port in
            let peer = try Peer(port, to: stage)
            guard resets else { return }
            // Without a goodbye.
            for socket in [peer.control] + peer.streams { SocketOptions.setValue(socket.descriptor, SOL_SOCKET, SO_LINGER, bytesOf: linger(l_onoff: 1, l_linger: 0)) }
        }
        let expected: [TestFailure.Code] = switch stage {
        case .connected: [.receivingCookie]
        case .cookie: [.receivingParameters]
        case .parameters, .creatingStreams, .running, .results: [.controlClosed, .receivingMessage]
        case .ended: [.receivingResults]
        }
        #expect(Self.code(of: result).map(expected.contains) == true, "\(result)")
    }

    /// In the test, and after it.
    @Test(arguments: [Stage.parameters, .running, .results], [0, 3, 5, 99, -100, 13, 15] as [Int8]) func `states that don't exist, or don't belong there`(stage: Stage, state: Int8) throws {
        var answer: [UInt8] = []
        let (result, _) = try afterwards { port in
            let peer = try Peer(port, to: stage)
            peer.control.send([UInt8(bitPattern: state)])
            answer = peer.control.receive()
        }
        #expect(Self.code(of: result) == .unknownMessage && Self.code(answer) == TestFailure.Code.unknownMessage.rawValue)
    }

    @Test func `a client that gives up`() throws {
        for (stage, code) in [(Stage.parameters, TestFailure.Code.clientTerminated), (.running, .controlClosed)] {
            let (result, messages) = try afterwards { port in
                let peer = try Peer(port, to: stage)
                peer.control.send(Self.bytes(.clientTerminates))
                _ = peer.control.receive()
            }
            #expect(Self.code(of: result) == code)
            if stage == .running { #expect(messages == ["the client has terminated"]) }
        }
    }

    /// Parameters that say they're longer than any, aren't JSON, or are cut off.
    @Test(arguments: [
        [0xFF, 0xFF, 0xFF, 0xFF], [0x7F, 0xFF, 0xFF, 0xFF], [0, 0, 0x20, 0x01], [0, 0, 0, 0], [0, 0, 0, 4] + Array("nope".utf8), [0, 0, 0, 2] + Array("[]".utf8),
        [0, 0, 0, 6] + Array("{\"a\":".utf8) + [0], [0, 0, 0x20, 0] + [UInt8](repeating: UInt8(ascii: "["), count: 8192),
    ] as [[UInt8]]) func `messages that aren't`(message: [UInt8]) throws {
        var answer: [UInt8] = []
        let (result, _) = try afterwards { port in
            let peer = try Peer(port, to: .cookie)
            peer.control.send(message)
            answer = peer.control.receive()
        }
        #expect(Self.code(of: result) == .receivingParameters && Self.code(answer) == TestFailure.Code.receivingParameters.rawValue)
    }

    /// A message of which only a part comes, before the connection's end.
    @Test func `messages that are cut off`() throws {
        let whole = Self.message(Self.parameters)
        for count in [1, 3, 4, 5, whole.count - 1] {
            let (result, _) = try afterwards { port in
                let peer = try Peer(port, to: .cookie)
                peer.control.send(Array(whole[..<count]))
            }
            #expect(Self.code(of: result) == .receivingParameters)
        }
    }

    /// A byte at a time is as good as at once.
    @Test func `trickled messages`() throws {
        let (result, _) = try afterwards { port in
            let peer = try Peer(port, to: .connected)
            SocketOptions.set(peer.control.descriptor, IPPROTO_TCP, TCP_NODELAY, true)
            for byte in Self.cookie { peer.control.send([byte]) }
            #expect(peer.control.receive(1) == Self.bytes(.exchangingParameters))
            for byte in Self.message(Self.parameters) { peer.control.send([byte]) }
            #expect(peer.control.receive(1) == Self.bytes(.creatingStreams))
        }
        #expect(Self.code(of: result) == .controlClosed)
    }

    @Test(arguments: [
        ([:], .receivingResults), (["cpu_util_total": "x"], .receivingResults), (results(streamID: 2), .streamID), (results(streamID: .max), .streamID), ([1, 2], .receivingResults),
    ] as [(JSONValue, TestFailure.Code)]) func `results that aren't`(results: JSONValue, code: TestFailure.Code) throws {
        var answer: [UInt8] = []
        let (result, _) = try afterwards { port in
            let peer = try Peer(port, to: .ended)
            peer.control.send(Self.message(results))
            answer = peer.control.receive()
        }
        #expect(Self.code(of: result) == code && Self.code(answer) == code.rawValue)
    }

    /// Numbers that overflow what's computed with them.
    @Test func `results out of all proportion`() throws {
        for number in [JSONValue.integer(.max), .integer(.min), 1e308, -1e308] {
            let (result, _) = try afterwards { port in
                let peer = try Peer(port, to: .ended)
                peer.control.send(Self.message([
                    "cpu_util_total": number, "cpu_util_user": number, "cpu_util_system": number, "sender_has_retransmits": number,
                    "streams": [["id": 1, "bytes": number, "retransmits": number, "jitter": number, "errors": number, "omitted_errors": number, "packets": number, "omitted_packets": number, "start_time": number, "end_time": number]],
                ]))
                let size = peer.control.receive(4).reduce(0) { $0 << 8 | Int($1) }
                _ = peer.control.receive(size + 1)
                peer.control.send(Self.bytes(.done))
                _ = peer.control.receive()
            }
            #expect(result == .success(.finished))
        }
    }

    /// Somebody without the cookie isn't a stream; the test waits for the one who has it.
    @Test func `the wrong cookie`() throws {
        let (result, _) = try afterwards { port in
            let peer = try Peer(port, to: .parameters)
            for wrong in [[UInt8](repeating: UInt8(ascii: "x"), count: 37), Array(Self.cookie.dropLast()) + [1]] {
                let other = try #require(Socket.connected(SOCK_STREAM, to: UInt16(port)))
                other.send(wrong)
                #expect(other.receive() == Self.bytes(.accessDenied))
            }
            // One that hangs up in the middle of it.
            let other = try #require(Socket.connected(SOCK_STREAM, to: UInt16(port)))
            other.send(Array(Self.cookie[..<20]))
            shutdown(other.descriptor, SHUT_WR)
            #expect(other.receive().isEmpty)
            let right = try #require(Socket.connected(SOCK_STREAM, to: UInt16(port)))
            right.send(Self.cookie)
            #expect(peer.control.receive(2) == Self.bytes(.start, .running))
        }
        #expect(Self.code(of: result) == .controlClosed)
    }

    /// Every stream is there, and nothing comes.
    @Test func `a client that stalls`() throws {
        var answer: [UInt8] = []
        let (result, _) = try afterwards({ $0.local.receiveTimeout = 200_000_000 }) { port in
            let peer = try Peer(port, to: .running)
            answer = peer.control.receive()
        }
        #expect(result == .failure(TestFailure(.nothingReceived)) && Self.code(answer) == TestFailure.Code.nothingReceived.rawValue)
    }

    /// Its stream ends early, and it keeps quiet about it: once the server has nothing left to send either, it waits as long as for one that stalls.
    @Test(arguments: [false, true]) func `a client that ends its stream and says nothing`(isBidirectional: Bool) throws {
        let parameters: JSONValue = [
            "tcp": true, "bidirectional": .bool(isBidirectional), "omit": 0, "time": 0, "num": 100_000, "blockcount": 0, "parallel": 1, "len": 1000, "client_version": "3.22.2",
        ]
        var received = 0, answer: [UInt8] = []
        let (result, _) = try afterwards({ $0.local.receiveTimeout = 200_000_000 }) { port in
            let control = try #require(Socket.connected(SOCK_STREAM, to: UInt16(port)))
            control.send(Self.cookie)
            #expect(control.receive(1) == Self.bytes(.exchangingParameters))
            control.send(Self.message(parameters))
            #expect(control.receive(1) == Self.bytes(.creatingStreams))
            let streams = try (0..<(isBidirectional ? 2 : 1)).map { _ in
                let stream = try #require(Socket.connected(SOCK_STREAM, to: UInt16(port)))
                stream.send(Self.cookie)
                return stream
            }
            #expect(control.receive(2) == Self.bytes(.start, .running))
            streams[0].send([UInt8](repeating: 0, count: 1000))
            shutdown(streams[0].descriptor, SHUT_WR)
            if isBidirectional { received = streams[1].receive(100_000).count }
            answer = control.receive()
        }
        #expect(received == (isBidirectional ? 100_000 : 0))
        #expect(result == .failure(TestFailure(.nothingReceived)) && Self.code(answer) == TestFailure.Code.nothingReceived.rawValue)
    }

    /// Datagrams are sent to somebody whose sockets are gone: the streams end, and the server is free for the next test.
    @Test(arguments: [1, 2]) func `a client that vanishes`(streamCount: Int) throws {
        let areOver = DispatchSemaphore(value: 0), server = try RunningServer(tests: 2, prepare: { recorder, index in
            guard index == 0 else { return }
            recorder.onEvent = { name, _ in if name == "warning" { areOver.signal() } }
        })
        let control = try #require(Socket.connected(SOCK_STREAM, to: UInt16(server.port)))
        control.send(Self.cookie)
        #expect(control.receive(1) == Self.bytes(.exchangingParameters))
        // (At a rate: without one the loopback interface would be so full that others' greetings get lost.)
        control.send(Self.message([
            "udp": true, "reverse": true, "omit": 0, "time": 30, "num": 0, "blockcount": 0, "parallel": .integer(Int64(streamCount)), "len": 1000, "bandwidth": 10_000_000,
            "client_version": "3.22.2",
        ]))
        #expect(control.receive(1) == Self.bytes(.creatingStreams))
        var streams = try (0..<streamCount).map { _ in
            let stream = try #require(Socket.connected(SOCK_DGRAM, to: UInt16(server.port)))
            // The greeting, and its answer.
            stream.send([0x39, 0x38, 0x37, 0x36])
            // (Which the first of the server's datagrams can overtake.)
            #expect(stream.receive(4).count == 4)
            return stream
        }
        #expect(control.receive(2) == Self.bytes(.start, .running))
        streams.removeAll()
        // (The control connection is still there: only the streams can tell.)
        for _ in 0..<streamCount { #expect(areOver.wait(timeout: .now() + 20) == .success) }
        control.send(Self.bytes(.clientTerminates))
        _ = control.receive()
        try runClient(server.port, Self.small, Recorder())
        server.finish()
        #expect(server.results.last == .success(.finished))
        #expect(server.recorders[0].warnings.allSatisfy { $0.hasSuffix("failed: \(TestFailure.describe(ECONNREFUSED))") })
    }

    // MARK: One direction over long before the other

    /// 40 blocks at 1 Mbit/s, a third of a second, and a timeout of a tenth.
    private static let slowly: TestSettings = {
        var settings = small
        (settings.byteCount, settings.blockCount) = (0, 40)
        settings.rate = 1_000_000
        settings.direction = .bidirectional
        return settings
    }()

    private static let shortTimeout: UInt64 = 100_000_000

    /// Nothing more is to come from a stream that has ended, and that's no failure while the server still sends.
    @Test func `a client that's done, and a server that isn't`() throws {
        let server = try RunningServer { $0.local.receiveTimeout = Self.shortTimeout }
        let control = try #require(Socket.connected(SOCK_STREAM, to: UInt16(server.port)))
        control.send(Self.cookie)
        #expect(control.receive(1) == Self.bytes(.exchangingParameters))
        control.send(Self.message(Self.slowly.message))
        #expect(control.receive(1) == Self.bytes(.creatingStreams))
        let streams = try (0..<2).map { _ in
            let stream = try #require(Socket.connected(SOCK_STREAM, to: UInt16(server.port)))
            stream.send(Self.cookie)
            return stream
        }
        #expect(control.receive(2) == Self.bytes(.start, .running))
        shutdown(streams[0].descriptor, SHUT_WR)
        // The server sends what was asked for, and then waits: neither its stream nor the test has ended.
        #expect(streams[1].receive(40000).count == 40000)
        control.send(Self.bytes(.end))
        #expect(control.receive(1) == Self.bytes(.exchangingResults))
        control.send(Self.message([
            "cpu_util_total": 1, "cpu_util_user": 1, "cpu_util_system": 0, "sender_has_retransmits": 0,
            "streams": .array([1, 3].map { ["id": $0, "bytes": 1000, "retransmits": 0, "jitter": 0, "errors": 0, "packets": 0, "start_time": 0, "end_time": 1] }),
        ]))
        let size = control.receive(4).reduce(0) { $0 << 8 | Int($1) }
        #expect(control.receive(size + 1).last == Self.bytes(.displayingResults)[0])
        control.send(Self.bytes(.done))
        #expect(streams[1].receive().isEmpty)
        server.finish()
        #expect(server.results == [.success(.finished)] && server.recorders[0].streams.first { $0.isSender }?.sent == 40000)
    }

    /// What was asked for has come, or its stream has ended, and the client still sends.
    @Test(arguments: [40000, 1000, 0]) func `a server that's done, and a client that isn't`(byteCount: Int) throws {
        let listener = try #require(Socket.bound(SOCK_STREAM)), descriptor = listener.descriptor, client = Recorder()
        #expect(listen(descriptor, 8) == 0)
        let received = Atomic(0)
        let finish = try #require(startThread {
            let control = Socket(owning: accept(descriptor, nil, nil))
            _ = control.receive(37)
            control.send(Self.bytes(.exchangingParameters))
            _ = control.receive(control.receive(4).reduce(0) { $0 << 8 | Int($1) })
            control.send(Self.bytes(.creatingStreams))
            let streams = (0..<2).map { _ in Socket(owning: accept(descriptor, nil, nil)) }
            for stream in streams { _ = stream.receive(37) }
            control.send(Self.bytes(.start, .running))
            streams[1].send([UInt8](repeating: 0, count: byteCount))
            // (One that has everything is told by its size, the others by the end.)
            if byteCount < 40000 { shutdown(streams[1].descriptor, SHUT_WR) }
            received.store(streams[0].receive().count, ordering: .relaxed)
            guard control.receive(1) == Self.bytes(.end) else { return }
            control.send(Self.bytes(.exchangingResults))
            _ = control.receive(control.receive(4).reduce(0) { $0 << 8 | Int($1) })
            control.send(Self.message([
                "cpu_util_total": 1, "cpu_util_user": 1, "cpu_util_system": 0, "sender_has_retransmits": 0,
                "streams": .array([1, 3].map { ["id": $0, "bytes": 40000, "retransmits": 0, "jitter": 0, "errors": 0, "packets": 0, "start_time": 0, "end_time": 1] }),
            ]) + Self.bytes(.displayingResults))
            _ = control.receive(1)
        })
        var code: TestFailure.Code?
        do throws(TestFailure) { try runClient(Int(listener.port), Self.slowly, client) { $0.local.receiveTimeout = Self.shortTimeout } } catch { code = error.code }
        finish()
        // (There are results, but not of what was asked for.)
        #expect(code == (byteCount < 40000 ? .streamClosed : nil) && client.hasResults)
        #expect(received.load(ordering: .relaxed) == 40000 && client.streams.first { !$0.isSender }?.received == byteCount)
    }

    /// A stream that breaks takes what was under way with it: nothing is waited for that can't come.
    ///
    /// The results that were agreed on are there, but the test has failed.
    @Test func `a server whose stream breaks`() throws {
        let listener = try #require(Socket.bound(SOCK_STREAM)), descriptor = listener.descriptor, client = Recorder()
        #expect(listen(descriptor, 8) == 0)
        let hasEnded = Atomic(false)
        let finish = try #require(startThread {
            let control = Socket(owning: accept(descriptor, nil, nil))
            _ = control.receive(37)
            control.send(Self.bytes(.exchangingParameters))
            _ = control.receive(control.receive(4).reduce(0) { $0 << 8 | Int($1) })
            control.send(Self.bytes(.creatingStreams))
            var streams = (0..<2).map { _ in Socket(owning: accept(descriptor, nil, nil)) }
            for stream in streams { _ = stream.receive(37) }
            control.send(Self.bytes(.start, .running))
            SocketOptions.setValue(streams[1].descriptor, SOL_SOCKET, SO_LINGER, bytesOf: linger(l_onoff: 1, l_linger: 0))
            // The other one stays, and says nothing.
            streams.removeLast()
            guard control.receive(1) == Self.bytes(.end) else { return }
            hasEnded.store(true, ordering: .relaxed)
            control.send(Self.bytes(.exchangingResults))
            _ = control.receive(control.receive(4).reduce(0) { $0 << 8 | Int($1) })
            control.send(Self.message([
                "cpu_util_total": 1, "cpu_util_user": 1, "cpu_util_system": 0, "sender_has_retransmits": 0,
                "streams": .array([1, 3].map { ["id": $0, "bytes": 0, "retransmits": 0, "jitter": 0, "errors": 0, "packets": 0, "start_time": 0, "end_time": 1] }),
            ]) + Self.bytes(.displayingResults))
            _ = control.receive(1)
            withExtendedLifetime(streams) {}
        })
        var settings = Self.small
        settings.direction = .reverse
        settings.streamCount = 2
        let error = failure { () throws(TestFailure) in try runClient(Int(listener.port), settings, client) }
        finish()
        #expect(error == TestFailure(.streamRead, systemError: ECONNRESET) && client.warnings.count == 1 && client.hasResults && hasEnded.load(ordering: .relaxed))
    }

    /// A file that's written to is no goal: a test by time goes on with the streams that are left.
    @Test func `a stream that breaks, and a file`() throws {
        let directory = try TemporaryDirectory(prefix: "swerf")
        defer { directory.remove() }
        let listener = try #require(Socket.bound(SOCK_STREAM)), descriptor = listener.descriptor, isEarly = Atomic(false), client = Recorder()
        #expect(listen(descriptor, 8) == 0)
        // (The client tells of the broken stream, and only then would it see that it's done.)
        let isBroken = DispatchSemaphore(value: 0)
        client.onEvent = { name, _ in if name == "warning" { isBroken.signal() } }
        let finish = try #require(startThread {
            let control = Socket(owning: accept(descriptor, nil, nil))
            _ = control.receive(37)
            control.send(Self.bytes(.exchangingParameters))
            _ = control.receive(control.receive(4).reduce(0) { $0 << 8 | Int($1) })
            control.send(Self.bytes(.creatingStreams))
            var streams = (0..<2).map { _ in Socket(owning: accept(descriptor, nil, nil)) }
            for stream in streams { _ = stream.receive(37) }
            let start = now()
            control.send(Self.bytes(.start, .running))
            SocketOptions.setValue(streams[1].descriptor, SOL_SOCKET, SO_LINGER, bytesOf: linger(l_onoff: 1, l_linger: 0))
            streams.removeLast()
            #expect(isBroken.wait(timeout: .now() + 20) == .success)
            #expect(control.receive(1) == Self.bytes(.end))
            isEarly.store(now() - start < 900_000_000, ordering: .relaxed)
            withExtendedLifetime(streams) {}
        })
        var settings = TestSettings()
        settings.duration = 1
        settings.direction = .reverse
        settings.streamCount = 2
        let error = failure { () throws(TestFailure) in try runClient(Int(listener.port), settings, client) { $0.local.file = directory.path("file").path } }
        finish()
        #expect(error.code == .controlClosed && !isEarly.load(ordering: .relaxed))
    }

    // MARK: Servers

    /// Has a client meet a server that only has `script`: what it reads, and then says.
    private func client(_ script: [(reads: Int, says: [UInt8])], direction: TestSettings.Direction = .forward, isDatagrams: Bool = false) throws -> (TestFailure, Recorder) {
        let listener = try #require(Socket.bound(SOCK_STREAM))
        #expect(listen(listener.descriptor, 8) == 0)
        let port = Int(listener.port), recorder = Recorder()
        let steps = script
        let descriptor = listener.descriptor
        let thread = try #require(startThread {
            let control = Socket(owning: accept(descriptor, nil, nil))
            for step in steps {
                _ = control.receive(step.reads)
                control.send(step.says)
            }
            shutdown(control.descriptor, SHUT_WR)
            _ = control.receive()
        })
        var settings = TestSettings()
        settings.direction = direction
        settings.isDatagrams = isDatagrams
        settings.duration = 1
        let error = failure { () throws(TestFailure) in try runClient(port, settings, recorder) }
        thread()
        withExtendedLifetime(listener) {}
        return (error, recorder)
    }

    @Test func `servers that hang up, and say what they shouldn't`() throws {
        #expect(try client([(37, [])]).0.code == .controlClosed)
        #expect(try client([(37, Self.bytes(.accessDenied))]).0.code == .accessDenied)
        #expect(try client([(37, Self.bytes(.serverTerminates))]).0.code == .serverTerminated)
        for state in [0, 3, 77, 12, 15, 4] as [UInt8] { #expect(try client([(37, [state])]).0.code == .unknownMessage) }
        #expect(try client([(37, Self.bytes(.exchangingParameters)), (4, [])]).0.code == .controlClosed)
        // It begins before there are streams.
        #expect(try client([(37, Self.bytes(.running))]).0.code == .unknownMessage)
    }

    @Test func `servers that tell of an error`() throws {
        let (error, recorder) = try client([(37, Self.bytes(.serverError) + [0, 0, 0, 142, 0, 0, 0, 0])])
        #expect(error.code == .authorization && recorder.messages == ["SERVER ERROR - test authorization failed"])
        #expect(try client([(37, Self.bytes(.serverError) + [0, 0, 0])]).0.code == .controlRead)
        // Numbers nobody knows, and none that crash.
        for numbers in [[0x7F, 0xFF, 0xFF, 0xFF, 0x7F, 0xFF, 0xFF, 0xFF], [0x80, 0, 0, 0, 0x80, 0, 0, 0], [UInt8](repeating: 0xFF, count: 8)] as [[UInt8]] {
            let (error, recorder) = try client([(37, Self.bytes(.serverError) + numbers)])
            #expect(!error.message.isEmpty && recorder.messages.count == 1)
        }
    }
}
