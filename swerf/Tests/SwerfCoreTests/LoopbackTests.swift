import BytesJSON
import BytesTesting
import BytesTestSupport
import Foundation
import SwerfCore
import SwerfTestSupport
import Testing

/// Whole tests, client and server in this process.
@Suite(.networkTurns, .ownThreads(timeLimit: .minutes(1)))
struct LoopbackTests {
    /// One test; both ends' records.
    private func run(
        _ settings: TestSettings, client changeClient: (inout ClientOptions) -> Void = { _ in }, server changeServer: (inout ServerOptions) -> Void = { _ in },
        prepare: @escaping (Recorder) -> Void = { _ in }
    ) throws -> (client: Recorder, server: Recorder) {
        let server = try RunningServer(changeServer, prepare: { recorder, _ in prepare(recorder) }), client = Recorder()
        defer { server.finish() }
        try runClient(server.port, settings, client, changeClient)
        server.finish()
        #expect(server.results == [.success(.finished)])
        #expect(client.messages.isEmpty && server.recorders[0].messages.isEmpty)
        return (client, server.recorders[0])
    }

    private static func settings(_ change: (inout TestSettings) -> Void) -> TestSettings {
        var settings = TestSettings()
        settings.duration = 0
        change(&settings)
        return settings
    }

    /// `-n` over TCP: every byte asked for, rounded up to blocks, sent and received, and both ends agree.
    @Test(arguments: [TestSettings.Direction.forward, .reverse, .bidirectional], [1, 3]) func `so many bytes`(direction: TestSettings.Direction, streamCount: Int) throws {
        let (client, server) = try run(Self.settings {
            $0.byteCount = 3_000_001
            $0.blockByteCount = 1000
            $0.direction = direction
            $0.streamCount = streamCount
        })
        #expect(client.names == ["connected", "agreed"] + Array(repeating: "stream", count: direction == .bidirectional ? 2 * streamCount : streamCount) + ["started", "finished"])
        #expect(server.names == ["listening", "agreed"] + Array(repeating: "stream", count: direction == .bidirectional ? 2 * streamCount : streamCount) + ["started", "ended", "finished"])
        #expect(client.hasResults && server.hasResults && server.settings.direction == direction && server.settings.streamCount == streamCount)
        // iperf3's numbers: 1, 3, 4, …
        #expect(client.streams.map(\.id) == [1] + (3..<(client.streams.count + 2)).map(\.self) && client.streams.map(\.id) == server.streams.map(\.id))
        for (own, other) in zip(client.streams, server.streams) {
            #expect(own.isSender != other.isSender)
            #expect(own.sent == other.sent && own.received == other.received, "\(own) \(other)")
            #expect(own.seconds > 0 && other.seconds > 0)
        }
        let sending = client.streams.filter(\.isSender), receiving = client.streams.filter { !$0.isSender }
        if direction == .forward { #expect(client.sent == 3_001_000 && client.received == 3_001_000) }
        #expect(sending.count == (direction == .reverse ? 0 : streamCount) && receiving.count == (direction == .forward ? 0 : streamCount))
        // The server sends as much as the client would, and no more. (The client is there with the last byte asked for, in the middle of a block.)
        if direction != .forward { #expect(receiving.reduce(0) { $0 + $1.sent } == 3_001_000 && 3_000_001...3_001_000 ~= receiving.reduce(0) { $0 + $1.received }) }
        if direction == .bidirectional { #expect(sending.allSatisfy { $0.sent == $0.received } && sending.reduce(0) { $0 + $1.sent } == 3_001_000) }
    }

    /// Both ways, with a thread for each of many streams: what the first of them have taken when the last are started isn't given out again.
    @Test(arguments: 0..<4) func `both ways, exactly`(_: Int) throws {
        let (client, server) = try run(Self.settings {
            $0.blockCount = 400
            $0.streamCount = 8
            $0.direction = .bidirectional
        }, client: { $0.local.threadCount = 8 }, server: { $0.local.threadCount = 8 })
        for recorder in [client, server] {
            for isSender in [true, false] {
                let own = recorder.streams.filter { $0.isSender == isSender }
                #expect(own.reduce(0) { $0 + $1.sent } == 400 * 128 << 10 && own.reduce(0) { $0 + $1.received } == 400 * 128 << 10)
            }
        }
    }

    /// Streams that can go on don't keep the others waiting: none has less than half of its share.
    @Test(arguments: [TestSettings.Direction.forward, .reverse]) func `every stream has its turn`(direction: TestSettings.Direction) throws {
        let (client, _) = try run(Self.settings {
            $0.duration = 1
            $0.streamCount = 16
            $0.direction = direction
        }), counts = client.streams.map(\.received)
        #expect(counts.min()! >= client.received / 32, "\(counts)")
    }

    /// A server's file that's shorter than what was asked for: with its end no more can come, which is an error, with results.
    @Test func `less than so many bytes`() throws {
        let directory = try TemporaryDirectory(prefix: "swerf")
        defer { directory.remove() }
        let file = directory.path("short")
        try Data(count: 300_000).write(to: file)
        let server = try RunningServer { $0.local.file = file.path }, client = Recorder()
        let error = failure { () throws(TestFailure) in
            try runClient(server.port, Self.settings {
                $0.byteCount = 1 << 30
                $0.direction = .reverse
            }, client)
        }
        server.finish()
        #expect(error.code == .streamClosed && client.hasResults && client.received == 300_000 && server.recorders[0].sent == 300_000)
    }

    /// `-n` and `-k` with more than one thread end when every one of them is done, not the first.
    @Test(arguments: 0..<4) func `several threads`(_: Int) throws {
        let (client, server) = try run(Self.settings {
            $0.blockCount = 2000
            $0.streamCount = 8
        }, client: { $0.local.threadCount = 4 }, server: { $0.local.threadCount = 3 })
        #expect(client.sent == 2000 * 128 << 10)
        #expect(server.received == client.sent)
    }

    @Test(arguments: [1, 1448, 8192, 100_000, 1 << 20]) func `so many blocks`(block: Int) throws {
        let (client, server) = try run(Self.settings {
            $0.blockCount = 77
            $0.blockByteCount = block
        })
        #expect(client.sent == 77 * block && server.received == 77 * block)
    }

    /// By time, with intervals: they add up to the whole.
    @Test(arguments: [TestSettings.Direction.forward, .reverse]) func `a second, in intervals`(direction: TestSettings.Direction) throws {
        let (client, server) = try run(Self.settings {
            $0.duration = 1
            $0.direction = direction
            $0.rate = 400_000_000
        }, client: { $0.local.interval = 0.25 }, server: { $0.local.interval = 0.25 })
        for recorder in [client, server] {
            #expect(3...4 ~= recorder.intervals.count && recorder.intervals.allSatisfy { !$0.isOmitted && abs($0.seconds - 0.25) < 0.2 && $0.byteCount > 0 })
            #expect(abs(recorder.streams[0].seconds - 1) < 0.5)
            #expect(recorder.intervals.reduce(0) { $0 + $1.byteCount } <= recorder.streams[0].received + recorder.streams[0].sent)
        }
        // 50 MB a second.
        #expect(abs(Double(client.sent) / client.streams[0].seconds - 50e6) < 10e6)
        #expect(client.processorUse.total > 0)
    }

    /// Datagrams at a rate, each counted at both ends.
    @Test(arguments: [TestSettings.Direction.forward, .reverse, .bidirectional], [false, true]) func datagrams(direction: TestSettings.Direction, uses64Bits: Bool) throws {
        let (client, server) = try run(Self.settings {
            $0.isDatagrams = true
            $0.blockByteCount = uses64Bits ? 0 : 1000
            $0.blockCount = 500
            $0.rate = 200_000_000
            $0.direction = direction
            $0.streamCount = 2
            $0.uses64BitCounters = uses64Bits
        })
        // (0 is for what the path takes: the loopback interface's 16 KB.)
        let block = client.settings.blockByteCount
        #expect(uses64Bits ? block > 10000 : block == 1000)
        #expect(server.settings.blockByteCount == block && server.settings.uses64BitCounters == uses64Bits)
        for (own, other) in zip(client.streams, server.streams) {
            let (sender, receiver) = own.isSender ? (own, other) : (other, own)
            #expect(sender.sent == sender.packets * block && receiver.received == (receiver.packets - receiver.errors) * block)
            #expect(receiver.packets <= sender.packets && receiver.packets > 0 && receiver.jitter < 0.1)
            #expect(sender.received == receiver.received && receiver.sent == sender.sent && sender.errors == receiver.errors && sender.peerPackets == receiver.packets)
        }
        if direction == .forward { #expect(client.sent == 500 * block) }
    }

    /// What's omitted is moved and not counted, and `-k` counts from there.
    @Test(arguments: [false, true]) func omission(isDatagrams: Bool) throws {
        let (client, server) = try run(Self.settings {
            $0.omission = 1
            $0.blockCount = 300
            $0.blockByteCount = 1000
            $0.rate = 40_000_000
            $0.isDatagrams = isDatagrams
        }, client: { $0.local.interval = 0.5 })
        #expect(client.names.contains("omission ended") && server.names.contains("omission ended"))
        #expect(client.streams[0].omittedBytes > 4_000_000 && server.streams[0].omittedBytes > 4_000_000)
        #expect(client.intervals.contains { $0.isOmitted })
        // (Blocks taken before the end of the omitted part was seen may count.)
        #expect(300_000...500_000 ~= client.sent && client.streams[0].seconds < 0.9)
        if isDatagrams { #expect(client.streams[0].omittedPackets > 4000) }
    }

    /// `-F` at both ends: the same bytes come out.
    @Test(arguments: [0, 1, 131_073, 5_000_000]) func files(count: Int) throws {
        let directory = try TemporaryDirectory(prefix: "swerf")
        defer { directory.remove() }
        let source = directory.path("source"), destination = directory.path("destination"), contents = Data(SampleBytes.random(count, seed: 3))
        try contents.write(to: source)
        let (client, server) = try run(Self.settings { $0.byteCount = max(count, 1) }, client: { $0.local.file = source.path }, server: { $0.local.file = destination.path })
        #expect(try Data(contentsOf: destination) == contents)
        #expect(client.sent == count && server.received == count)
        // Reports say how much of the file that is.
        #expect(client.streams[0].fileByteCount == count)
        #expect(server.fileByteCounts == [count])
    }

    /// From a pipe, whose bytes come in pieces of their own.
    @Test func `a file that's a pipe`() throws {
        let directory = try TemporaryDirectory(prefix: "swerf")
        defer { directory.remove() }
        let pipe = directory.path("pipe").path, destination = directory.path("destination"), contents = Data(SampleBytes.random(700_001, seed: 4))
        #expect(mkfifo(pipe, 0o600) == 0)
        Thread.detachNewThread { try? contents.write(to: URL(filePath: pipe)) }
        let (client, _) = try run(Self.settings { $0.byteCount = 1 << 30 }, client: { $0.local.file = pipe }, server: { $0.local.file = destination.path })
        #expect(try Data(contentsOf: destination) == contents)
        #expect(client.sent == contents.count)
    }

    @Test func `a file that isn't there`() throws {
        let server = try RunningServer(), client = Recorder()
        let error = failure { () throws(TestFailure) in try runClient(server.port, Self.settings { $0.byteCount = 1 }, client) { $0.local.file = "/nope/nope" } }
        #expect(error == TestFailure(.file, systemError: ENOENT))
        server.finish()
        #expect(server.results.count == 1 && server.results[0] != .success(.finished))
    }

    @Test(arguments: [false, true]) func `without copies, and what's repeated`(repeats: Bool) throws {
        let (client, server) = try run(Self.settings {
            $0.byteCount = 20_000_000
            $0.blockByteCount = 50000
            $0.isZeroCopy = true
            $0.repeatsPayload = repeats
        })
        #expect(client.sent == 20_000_000 && server.received == 20_000_000 && server.settings.isZeroCopy)
    }

    /// Options of the sockets.
    @Test func `windows, segments, and classes`() throws {
        let (client, server) = try run(Self.settings {
            $0.byteCount = 1_000_000
            $0.windowByteCount = 200_000
            $0.segmentByteCount = 500
            $0.hasNoDelay = true
            $0.trafficClass = 0x20
            $0.title = "a title"
        })
        #expect(client.sent == server.received && client.sent >= 1_000_000 && server.settings.title == "a title" && server.settings.windowByteCount == 200_000)
    }

    /// One after the other, of different kinds, on one server.
    @Test func `one test after the other`() throws {
        let server = try RunningServer(tests: 4)
        for index in 0..<4 {
            let client = Recorder()
            try runClient(server.port, Self.settings {
                $0.byteCount = 100_000
                $0.blockByteCount = 1000
                $0.isDatagrams = index == 1
                $0.hasNoDelay = index == 2
            }, client)
            #expect(client.sent == 100_000)
        }
        server.finish()
        #expect(server.results == Array(repeating: .success(.finished), count: 4))
        #expect(server.recorders.map(\.sent) == Array(repeating: 100_000, count: 4))
    }

    /// Somebody else is told to come again later, over TCP and UDP, and the test goes on.
    @Test(arguments: [false, true]) func busy(isDatagrams: Bool) throws {
        let server = try RunningServer(tests: 2), client = Recorder(), port = server.port
        var refusal: TestFailure?
        client.onEvent = { name, _ in
            guard name == "started" else { return }
            refusal = failure { () throws(TestFailure) in try runClient(port, Self.settings { $0.byteCount = 1 }, Recorder()) }
        }
        try runClient(port, Self.settings {
            $0.isDatagrams = isDatagrams
            $0.duration = 1
            $0.rate = 1_000_000
            $0.blockByteCount = 1000
        }, client)
        #expect(refusal?.code == .accessDenied)
        #expect(client.hasResults && client.sent > 100_000)
        // And later it may.
        try runClient(port, Self.settings { $0.byteCount = 1 }, Recorder())
        server.finish()
        #expect(server.results == [.success(.finished), .success(.finished)])
    }

    @Test func `nobody comes`() throws {
        let server = try RunningServer { $0.idleTimeout = 1 }
        server.finish()
        #expect(server.results == [.success(.idle)])
    }

    @Test func `the server's own output`() throws {
        for output in [TestOutput.text("one\ntwo"), .json(["a": 1])] {
            let (client, _) = try run(Self.settings {
                $0.byteCount = 1
                $0.getsServerOutput = true
            }, prepare: { $0.ownOutput = output })
            switch (output, client.output) {
            case let (.text(text), .text(other)): #expect(text == other)
            case let (.json(value), .json(other)): #expect(value == other)
            default: Issue.record("another kind")
            }
        }
        let (client, _) = try run(Self.settings { $0.byteCount = 1 }, prepare: { $0.ownOutput = .text("x") })
        #expect(client.output == nil)
    }

    /// What a server refuses is said at both ends, in the same words.
    @Test func `a server's limits`() throws {
        let cases: [(TestFailure.Code, (inout ServerOptions) -> Void, (inout TestSettings) -> Void)] = [
            (.durationExceedsServers, { $0.maximumDuration = 5 }, { $0.duration = 6 }),
            (.totalRate, { $0.maximumRate = 1000 }, { $0.rate = 1001 }),
        ]
        for (code, changeServer, changeSettings) in cases {
            let server = try RunningServer(changeServer), client = Recorder()
            let error = failure { () throws(TestFailure) in try runClient(server.port, Self.settings(changeSettings), client) }
            server.finish()
            #expect(error.code == code && server.results == [.failure(TestFailure(code))])
            #expect(client.messages == ["SERVER ERROR - \(TestFailure(code).message)"])
        }
    }

    /// A client that sends faster than it may is stopped.
    @Test func `the rate that's measured`() throws {
        let server = try RunningServer {
            $0.maximumRate = 1_000_000
            $0.rateInterval = 0.1
            $0.local.interval = 0.1
        }
        let error = failure { () throws(TestFailure) in try runClient(server.port, Self.settings { $0.duration = 20 }, Recorder()) }
        server.finish()
        #expect(error.code == .totalRate && server.results == [.failure(TestFailure(.totalRate))])
    }

    @Test func authorization() throws {
        let server = try RunningServer(tests: 2, authorize: { token, _ in token == "right" })
        let error = failure { () throws(TestFailure) in try runClient(server.port, Self.settings { $0.byteCount = 1 }, Recorder(), token: "wrong") }
        #expect(error.code == .authorization)
        try runClient(server.port, Self.settings { $0.byteCount = 1 }, Recorder(), token: "right")
        server.finish()
        #expect(server.results == [.failure(TestFailure(.authorization)), .success(.finished)])
    }

    @Test func `nobody listens`() throws {
        let port = try #require(Socket.freePort())
        let error = failure { () throws(TestFailure) in try runClient(port, TestSettings(), Recorder()) }
        #expect(error == TestFailure(.connecting, systemError: ECONNREFUSED))
    }

    @Test func `a name that isn't one`() {
        let error = failure { () throws(TestFailure) in try runClient(1, TestSettings(), Recorder()) { $0.host = "no.such.name.invalid" } }
        #expect(error.code == .connecting && error.lookupError == EAI_NONAME)
    }

    /// `-B` and `--cport`: where streams come from.
    @Test func `the client's own ports`() throws {
        // (Below those that the system gives away.)
        let first = try #require(Socket.freePort(4))
        let server = try RunningServer(), client = Recorder()
        nonisolated(unsafe) var ports: [Int] = []
        client.onEvent = { name, test in if name == "started" { ports = test.streams.map(\.localPort) } }
        try runClient(server.port, Self.settings {
            $0.byteCount = 1000
            $0.streamCount = 2
            $0.direction = .bidirectional
        }, client) {
            $0.end.host = "127.0.0.1"
            $0.end.port = first
        }
        server.finish()
        #expect(ports == Array(first..<(first + 4)))
    }

    /// Programs started meanwhile don't get the sockets: the listener's, the control connection's, or the stream's, at either end.
    @Test(arguments: [false, true]) func `sockets stay in the process`(isDatagrams: Bool) throws {
        let server = try RunningServer(), client = Recorder(), type = isDatagrams ? SOCK_DGRAM : SOCK_STREAM, port = UInt16(server.port)
        nonisolated(unsafe) var control: [Bool] = [], own: [Bool] = [], others: [Bool] = []
        client.onEvent = { name, _ in
            guard name == "started" else { return }
            control = OpenSockets.closedOnExec(SOCK_STREAM, localPort: port) + OpenSockets.closedOnExec(SOCK_STREAM, peerPort: port)
            (own, others) = (OpenSockets.closedOnExec(type, peerPort: port), OpenSockets.closedOnExec(type, localPort: port))
        }
        try runClient(server.port, Self.settings {
            $0.isDatagrams = isDatagrams
            $0.blockByteCount = 1000
            $0.blockCount = 1
        }, client)
        server.finish()
        #expect(control.count >= 3 && control.allSatisfy(\.self))
        #expect(!own.isEmpty && own.allSatisfy(\.self) && !others.isEmpty && others.allSatisfy(\.self))
    }

    /// By IPv6, and by a listener for both families.
    @Test func families() throws {
        for (host, listener) in [("::1", "::1"), ("127.0.0.1", nil), ("::1", nil), ("localhost", nil)] as [(String, String?)] {
            let (client, server) = try run(Self.settings { $0.byteCount = 10000 }, client: { $0.host = host }, server: { $0.end.host = listener })
            #expect(client.sent == server.received && client.sent >= 10000)
        }
    }
}
