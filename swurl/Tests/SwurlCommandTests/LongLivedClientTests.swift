import Bytes
import BytesTesting
import HTTPBytes
import SwurlCore
import Synchronization
import Testing

/// What a ``ParallelClient`` needs to live as long as its program: looking again only for who can go on, and letting go of what has served its time.
@Suite struct LongLivedClientTests {
    private static let ok = ScriptedServer.Step.send(Array("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\na".utf8))
    private static func answers(_ count: Int) -> [ScriptedServer.Step] { Array(repeating: [.readRequest, ok], count: count).flatMap(\.self) }

    private static func url(_ port: UInt16, scheme: String = "http") throws -> HTTPURL { try HTTPURL(parsing: Array("\(scheme)://127.0.0.1:\(port)/".utf8).span.bytes) }

    private final class Receiver: ParallelHandler {
        private let onSent: () -> Void

        init(onSent: @escaping () -> Void) { self.onSent = onSent }

        func receiveBody(_: RawSpan) throws(TransferError) {}
        func didSend(_: TransferInfo) { onSent() }
    }

    private final class Supply: ParallelSupply {
        var requests: [(url: HTTPURL, options: TransferOptions)]
        var failures: [TransferError] = [], endedCount = 0
        /// What's looked at after each end, and at each tick.
        var onEnd: (Int) -> Void = { _ in }, onTick: () -> Void = {}
        /// After each request, with how many had ended by then.
        var onSent: (Int) -> Void = { _ in }

        init(_ requests: [(url: HTTPURL, options: TransferOptions)]) { self.requests = requests.reversed() }
        convenience init(_ urls: [HTTPURL]) { self.init(urls.map { ($0, TransferOptions()) }) }

        func nextTransfer() -> ParallelNext { requests.popLast().map { .transfer(ParallelTransfer($0.url, $0.options, handler: Receiver { [unowned self] in onSent(endedCount) })) } ?? .none }

        func didEnd(_: ParallelTransfer, failure: TransferError?) -> ParallelVerdict {
            if let failure { failures.append(failure) }
            endedCount += 1
            onEnd(endedCount)
            return .done
        }

        func tick(_: ParallelProgress) { onTick() }
    }

    /// Requests that wait for a host are looked at again when it has a place, one for each: not all of them at every turn, some 3,000 times here.
    @Test(.timeLimit(.minutes(1))) func placesAreFoundOnce() throws {
        let server = try ScriptedServer(), count = 100
        server.start([Self.answers(count), Self.answers(count)])
        var limits = ParallelLimits()
        (limits.maximumCount, limits.maximumConnectionsPerHost) = (count, 2)
        let client = try #require(ParallelClient(Client(), limits)), supply = try Supply(Array(repeating: Self.url(server.port), count: count))
        client.run(supply)
        #expect(supply.failures.isEmpty && supply.endedCount == count)
        // Once at the start; and at an end one that goes, and one that finds that there's no other place.
        #expect(client.placingCount <= 4 * count)
    }

    /// Who waits for one host keeps nobody waiting who goes to another.
    @Test(.timeLimit(.minutes(1))) func otherHostsGoOn() throws {
        let gates = ScriptedServer.Gates(), busy = try ScriptedServer(gates: gates), other = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        busy.start([[.readRequest, .wait(1), Self.ok] + Self.answers(1)])
        other.start([Self.answers(1) + [.open(1)]])
        var limits = ParallelLimits()
        limits.maximumConnectionsPerHost = 1
        let supply = try Supply([Self.url(busy.port), Self.url(busy.port), Self.url(other.port)])
        try #require(ParallelClient(Client(), limits)).run(supply)
        #expect(supply.failures.isEmpty && supply.endedCount == 3)
    }

    /// At most so many connections are made at once, whichever hosts they lead to.
    @Test(.timeLimit(.minutes(1))) func connectionsBeingMade() throws {
        let gates = ScriptedServer.Gates(), servers = try (0..<5).map { _ in try ScriptedServer(gates: gates) }
        defer { gates.openAll() }
        // (They read a client's hello, and say nothing.)
        for server in servers { server.start([[.read(5), .wait(1), .reset]]) }
        var limits = ParallelLimits()
        (limits.maximumConnecting, limits.ticks) = (2, true)
        let supply = try Supply(servers.map { try Self.url($0.port, scheme: "https") }), client = try #require(ParallelClient(Client(), limits))
        var seen: [Int] = []
        supply.onTick = { [unowned client] in
            seen.append(client.connectingCount)
            gates.open(1)
        }
        client.run(supply)
        #expect(supply.endedCount == 5 && seen.first == 2 && seen.allSatisfy { $0 <= 2 })
        #expect(servers.allSatisfy { $0.stop().count == 1 })
    }

    /// How often the first of three servers was connected to, when it's asked again at last.
    private func connectionCount(_ order: [Int], _ limits: ParallelLimits, advancing seconds: UInt64 = 0) throws -> Int {
        let servers = try (0..<3).map { _ in try ScriptedServer() }
        for server in servers { server.start([Self.answers(3), Self.answers(3)]) }
        var limits = limits
        limits.maximumCount = 1
        do {
            let supply = try Supply(order.map { try Self.url(servers[$0].port) }), time = Mutex<UInt64>(1), client = try #require(ParallelClient(Client(), limits, clock: { time.withLock { $0 } }))
            supply.onEnd = { _ in time.withLock { $0 += seconds * 1_000_000_000 } }
            client.run(supply)
            #expect(supply.failures.isEmpty && supply.endedCount == order.count)
        }
        return servers[0].stop().count
    }

    /// No more idle ones than allowed: the one that's been idle for longest goes.
    @Test(.timeLimit(.minutes(1)), arguments: [(nil, [0, 1, 2, 0], 1), (1, [0, 1, 2, 0], 2), (2, [0, 1, 0, 2, 0], 1), (2, [0, 1, 2, 0], 2)] as [(Int?, [Int], Int)])
    func idleCount(_ count: Int?, _ order: [Int], _ expected: Int) throws {
        var limits = ParallelLimits()
        limits.maximumIdleCount = count
        #expect(try connectionCount(order, limits, advancing: 1) == expected)
    }

    /// Nor any that's been idle for too long. (Between two requests to it there's one to another: twice the time.)
    @Test(.timeLimit(.minutes(1)), arguments: [(0, 100, 1), (90, 44, 1), (90, 45, 2)] as [(UInt64, UInt64, Int)]) func idleAge(_ age: UInt64, _ seconds: UInt64, _ expected: Int) throws {
        var limits = ParallelLimits()
        limits.maximumIdleAge = age * 1_000_000_000
        #expect(try connectionCount([0, 1, 0], limits, advancing: seconds) == expected)
    }

    /// The loop wakes for it, with nothing else to wake it: the second server answers once the first's connection is closed. (Its time is over after the second
    /// request, when the loop goes to wait: at the first look after that it isn't yet, for the one that closes what's old.)
    @Test(.timeLimit(.minutes(1))) func idleAgeEndsAWait() throws {
        let gates = ScriptedServer.Gates(), first = try ScriptedServer(gates: gates), second = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        first.start([Self.answers(1) + [.read(1), .open(1)]])
        second.start([[.readRequest, .wait(1), Self.ok]])
        var limits = ParallelLimits()
        (limits.maximumCount, limits.maximumIdleAge) = (1, 1_000_000_000)
        let supply = try Supply([Self.url(first.port), Self.url(second.port)]), looksLeft = Mutex<Int?>(nil)
        supply.onSent = { endedCount in if endedCount == 1 { looksLeft.withLock { $0 = 1 } } }
        let client = try #require(ParallelClient(Client(), limits, clock: {
            looksLeft.withLock { left in
                defer { left = left.map { max($0 - 1, 0) } }
                return left == 0 ? 2_000_000_000 : 1
            }
        }))
        client.run(supply)
        #expect(supply.failures.isEmpty && supply.endedCount == 2)
    }

    /// Hosts whose connections can't be shared are remembered, the last so many of them.
    @Test(.timeLimit(.minutes(1))) func unsharedRoutes() throws {
        let servers = try (0..<4).map { _ in try ScriptedServer() }
        for server in servers { server.start([Self.answers(1)]) }
        var limits = ParallelLimits()
        limits.maximumUnsharedRouteCount = 2
        let client = try #require(ParallelClient(Client(), limits)), supply = try Supply(servers.map { try Self.url($0.port) })
        client.run(supply)
        #expect(supply.failures.isEmpty && client.unsharedRouteCount == 2)
    }

    /// Once nothing has a time limit, or a speed to keep to, any more, no turn goes through all of them for it.
    @Test(.timeLimit(.minutes(1))) func limitsFallBack() throws {
        let server = try ScriptedServer()
        server.start([Self.answers(4)])
        var limited = TransferOptions(), paced = TransferOptions(), limits = ParallelLimits()
        limited.connection.transferTimeout = .seconds(60)
        paced.pacing.maximumDownloadRate = 1 << 30
        limits.maximumCount = 1
        let url = try Self.url(server.port), client = try #require(ParallelClient(Client(), limits)), supply = Supply([(url, limited), (url, TransferOptions()), (url, paced), (url, TransferOptions())])
        var seen: [Bool] = []
        supply.onEnd = { [unowned client] _ in seen += [client.hasDeadlines, client.hasPacing] }
        client.run(supply)
        #expect(supply.failures.isEmpty && seen == [true, false, false, false, false, true, false, false])
    }

    // MARK: 417

    private final class Heads: ParallelHandler {
        var seen: [String] = []
        func receiveHead(_ head: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition {
            seen.append("\(head.status.code)\(head.isFollowed ? " followed" : "")")
            return .deliver
        }

        func receiveBody(_ bytes: RawSpan) throws(TransferError) { seen.append(String(decoding: [UInt8](copying: bytes), as: UTF8.self)) }
    }

    private struct Relay: ~Copyable, ResponseHandler, TransferObserver {
        let heads: Heads
        mutating func receiveHead(_ head: ResponseHead, bytes: RawSpan) throws(TransferError) -> BodyDisposition { try heads.receiveHead(head, bytes: bytes) }
        mutating func receiveBody(_ bytes: RawSpan) throws(TransferError) { try heads.receiveBody(bytes) }
    }

    /// A refused `Expect` is asked again without, and its head says so: one that isn't followed is the last. (Of a body that's out already it's the answer.)
    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true]) func refusedExpectation(inParallel: Bool, isSent: Bool) throws {
        let server = try ScriptedServer(), refusal = ScriptedServer.Step.send(Array("HTTP/1.1 417 No\r\nContent-Length: 2\r\n\r\nno".utf8))
        server.start([isSent ? [.readRequest, refusal] : [.readHead, refusal, .readRequest, Self.ok]])
        var options = TransferOptions()
        options.request.kind = .post
        // (So large that `Expect` goes with it unasked: one that's asked for goes with the next try, too, as curl does it.)
        options.request.body = .bytes([UInt8](repeating: 1, count: 1_200_000))
        options.request.expectTimeout = isSent ? .zero : .seconds(60)
        let heads = Heads(), url = try Self.url(server.port)
        if inParallel {
            final class One: ParallelSupply {
                var transfer: ParallelTransfer?
                var failure: TransferError?
                func nextTransfer() -> ParallelNext {
                    defer { transfer = nil }
                    return transfer.map { .transfer($0) } ?? .none
                }

                func didEnd(_: ParallelTransfer, failure: TransferError?) -> ParallelVerdict {
                    self.failure = failure
                    return .done
                }
            }
            let supply = One()
            supply.transfer = ParallelTransfer(url, options, handler: heads)
            try #require(ParallelClient(Client(), ParallelLimits())).run(supply)
            #expect(supply.failure == nil)
        } else {
            var client = Client(), relay = Relay(heads: heads), info = TransferInfo()
            try client.perform(url, options, handler: &relay, info: &info)
        }
        #expect(heads.seen == (isSent ? ["417", "no"] : ["417 followed", "200", "a"]))
    }
}
