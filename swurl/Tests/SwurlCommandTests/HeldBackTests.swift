import Bytes
import BytesQUICTestSupport
import BytesTesting
import BytesTestSupport
import Darwin
import HTTPBytes
import SwurlCore
import Synchronization
import Testing

/// Transfers of a ``ParallelClient`` that are held back (``ParallelTransfer/holdBack()``): their servers stop, and nobody else does. Nothing here waits for time: a
/// server that's stopped by mistake, or a transfer that isn't taken up again, waits for ever.
@Suite(.timeLimit(.minutes(1))) struct HeldBackTests {
    private static let window = 64 << 10

    /// Counts a body, and does what it's told when some of it comes.
    private final class Receiver: ParallelHandler {
        var byteCount = 0, heads: [String] = []
        /// Bytes given in a call that came while the transfer was held back already.
        var lateByteCount = 0
        var onHead: () -> Void = {}, onBody: () -> Void = {}, onSent: () -> Void = {}
        weak var transfer: ParallelTransfer?

        func receiveHead(_ head: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition {
            heads.append("\(head.status.code)")
            if !head.isFollowed { onHead() }
            return .deliver
        }

        func receiveBody(_ bytes: RawSpan) throws(TransferError) {
            if transfer?.isHeldBack == true { lateByteCount += bytes.byteCount }
            byteCount += bytes.byteCount
            onBody()
        }

        func didSend(_: TransferInfo) { onSent() }
    }

    private final class Supply: ParallelSupply {
        var receivers: [Receiver] = [], transfers: [ParallelTransfer] = []
        /// Which ended, in that order, and which of them failed.
        var ended: [Int] = [], failed: [Int] = []
        private var nextIndex = 0
        var onEnd: (Int) -> Void = { _ in }
        /// When it's asked for one more than it has.
        var onNone: () -> Void = {}

        init(_ requests: [(url: HTTPURL, options: TransferOptions)]) {
            for (url, options) in requests {
                receivers.append(Receiver())
                transfers.append(ParallelTransfer(url, options, handler: receivers.last!))
                receivers.last!.transfer = transfers.last!
            }
        }

        func nextTransfer() -> ParallelNext {
            guard nextIndex < transfers.count else {
                onNone()
                return .none
            }
            nextIndex += 1
            return .transfer(transfers[nextIndex - 1])
        }

        func didEnd(_ transfer: ParallelTransfer, failure: TransferError?) -> ParallelVerdict {
            let index = transfers.firstIndex { $0 === transfer }!
            ended.append(index)
            if failure != nil { failed.append(index) }
            onEnd(index)
            return .done
        }
    }

    private static func client(window: Int = window) throws -> ParallelClient {
        var limits = ParallelLimits()
        (limits.bodyWindow, limits.maximumCount) = (window, 100)
        return try #require(ParallelClient(Client(), limits))
    }

    private static func url(_ port: UInt16, _ path: String = "/", scheme: String = "http") throws -> HTTPURL { try HTTPURL(parsing: Array("\(scheme)://127.0.0.1:\(port)\(path)".utf8).span.bytes) }
    private static func text(_ byteCount: Int) -> [UInt8] { [UInt8](repeating: 0x61, count: byteCount) }

    // MARK: HTTP/1.1

    private static func head(_ byteCount: Int) -> [UInt8] { Array("HTTP/1.1 200 OK\r\nContent-Length: \(byteCount)\r\n\r\n".utf8) }

    /// The socket isn't read, though more is in it before the other answers.
    @Test func overHTTP1() throws {
        let gates = ScriptedServer.Gates(), held = try ScriptedServer(gates: gates), other = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        held.start([[.readRequest, .send(Self.head(3_050_010) + Self.text(10)), .wait(1), .send(Self.text(50000)), .open(2), .send(Self.text(3_000_000))]])
        other.start([[.readRequest, .wait(2), .send(Self.head(1) + Self.text(1))]])
        let client = try Self.client(), supply = try Supply([(Self.url(held.port), TransferOptions()), (Self.url(other.port), TransferOptions())])
        supply.receivers[0].onBody = { [unowned supply] in
            guard supply.ended.isEmpty else { return }
            supply.transfers[0].holdBack()
            gates.open(1)
        }
        supply.onEnd = { [unowned supply] index in
            guard index == 1 else { return }
            #expect(supply.receivers[0].byteCount == 10)
            client.goOn(with: supply.transfers[0])
        }
        client.run(supply)
        #expect(supply.ended == [1, 0] && supply.failed.isEmpty && supply.receivers[0].byteCount == 3_050_010 && supply.receivers[0].lateByteCount == 0)
    }

    /// What TLS holds already wakes nobody: it's looked for when a transfer goes on. Nor does another one that its end releases.
    ///
    /// The one over TLS is held at its head until all of its body is there, and at the first of that again, with the rest read from the socket.
    @Test(.enabled(if: ProxyHTTP2.isRunning, "The servers aren't running (mise run test starts them)")) func overTLS() throws {
        let gates = ScriptedServer.Gates(), servers = try (0..<4).map { _ in try ScriptedServer(gates: gates) }, size = 200_000
        defer { gates.openAll() }
        servers[0].start([[.readRequest, .send(Self.head(size)), .wait(1), .send(Self.text(size)), .open(2)]])
        for index in 1...2 { servers[index].start([[.readRequest, .wait(index + 1), .send(Self.head(1) + Self.text(1))]]) }
        servers[3].start([[.readRequest, .send(Self.head(10)), .wait(4), .send(Self.text(10))]])
        var options = TransferOptions()
        (options.tls.verifies, options.tls.offersHTTP2) = (false, false)
        let secure = try HTTPURL(parsing: Array("https://p\(servers[0].port).localhost:\(ProxyHTTP2.port)/".utf8).span.bytes)
        let client = try Self.client(), supply = try Supply([(secure, options)] + servers[1...].map { try (Self.url($0.port), TransferOptions()) })
        for (index, gate) in [(0, 1), (3, 4)] {
            supply.receivers[index].onHead = { [unowned supply] in
                supply.transfers[index].holdBack()
                gates.open(gate)
            }
        }
        supply.receivers[0].onBody = { [unowned supply] in
            guard supply.ended == [1] else { return }
            supply.transfers[0].holdBack()
            gates.open(3)
        }
        supply.onEnd = { [unowned supply] index in if index < 3 { client.goOn(with: supply.transfers[index == 0 ? 3 : 0]) } }
        client.run(supply)
        #expect(supply.ended.count == 4 && supply.failed.isEmpty && supply.receivers[0].byteCount == size)
    }

    /// TLS's goodbye, which came with the last bytes: the socket says nothing of it again when the server leaves the connection open.
    @Test(.enabled(if: ProxyHTTP2.isRunning, "The servers aren't running (mise run test starts them)")) func goodbyeWithTheLastBytes() throws {
        let gates = ScriptedServer.Gates(), servers = try (0..<3).map { _ in try ScriptedServer(gates: gates) }, relay = try LoopbackServer()
        defer { gates.openAll() }
        servers[0].start([[.readRequest, .send(Array("HTTP/1.1 200 OK\r\n\r\n".utf8)), .wait(1), .send(Self.text(10)), .close]])
        for index in 1...2 { servers[index].start([[.readRequest, .wait(index + 1), .send(Self.head(1) + Self.text(1))]]) }
        // Passes on all but the end of what the server says.
        relay.start { client, _ in
            guard let server = try? Self.connect(to: ProxyHTTP2.port) else { return }
            LoopbackServer.detach {
                Self.passOn(from: server, to: client)
                gates.open(2)
            }
            Self.passOn(from: client, to: server)
            shutdown(server, SHUT_RDWR)
        }
        var options = TransferOptions()
        (options.tls.verifies, options.tls.offersHTTP2) = (false, false)
        let secure = try HTTPURL(parsing: Array("https://p\(servers[0].port).localhost:\(relay.port)/".utf8).span.bytes)
        let client = try Self.client(), supply = try Supply([(secure, options)] + servers[1...].map { try (Self.url($0.port), TransferOptions()) })
        for (event, gate) in [(\Receiver.onHead, 1), (\Receiver.onBody, 3)] {
            supply.receivers[0][keyPath: event] = { [unowned supply] in
                supply.transfers[0].holdBack()
                gates.open(gate)
            }
        }
        supply.onEnd = { [unowned supply] index in if index > 0 { client.goOn(with: supply.transfers[0]) } }
        client.run(supply)
        #expect(supply.ended == [1, 2, 0] && supply.failed.isEmpty && supply.receivers[0].byteCount == 10)
    }

    private static func connect(to port: UInt16) throws -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        (address.sin_family, address.sin_port, address.sin_addr.s_addr) = (sa_family_t(AF_INET), port.bigEndian, UInt32(0x7F00_0001).bigEndian)
        let result = withUnsafePointer(to: &address) { address in
            address.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(result == 0)
        return descriptor
    }

    private static func passOn(from source: Int32, to destination: Int32) {
        var bytes = [UInt8](repeating: 0, count: 64 << 10)
        while case let count = recv(source, &bytes, bytes.count, 0), count > 0 { guard send(destination, bytes, count, 0) == count else { return } }
    }

    /// One that's released once the loop has seen to those: there's nothing else its wait would end for.
    @Test func releasedLate() throws {
        let gates = ScriptedServer.Gates(), held = try ScriptedServer(gates: gates), other = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        held.start([[.readRequest, .send(Self.head(3_000_010) + Self.text(10)), .wait(1), .send(Self.text(3_000_000)), .open(2)]])
        other.start([[.readRequest, .wait(1), .send(Self.head(1) + Self.text(1)), .readRequest, .wait(2), .send(Self.head(1) + Self.text(1))]])
        var limits = ParallelLimits()
        // (The held one doesn't count: the others come one after the other.)
        (limits.bodyWindow, limits.maximumCount) = (Self.window, 1)
        let client = try #require(ParallelClient(Client(), limits))
        let supply = try Supply([held, other, other].map { try (Self.url($0.port), TransferOptions()) })
        supply.receivers[0].onHead = { [unowned supply] in
            supply.transfers[0].holdBack()
            gates.open(1)
        }
        // (After the last has started, on the connection of the one before it.)
        supply.onNone = { [unowned supply] in client.goOn(with: supply.transfers[0]) }
        client.run(supply)
        // (The last is answered once the held one's server has sent all of it, read or not.)
        #expect(supply.ended.first == 1 && supply.ended.count == 3 && supply.failed.isEmpty && supply.receivers[0].byteCount == 3_000_010)
    }

    /// `-Y` and `-y` don't count the time in which nothing was wanted.
    @Test func speedWithoutTheTimeHeld() {
        var options = PacingOptions()
        (options.minimumRate, options.slowSeconds) = (1000, 2)
        let second: UInt64 = 1_000_000_000
        var pacing = Pacing(options, started: second), others = pacing
        // Too slow for a second, held for a minute, and slow for a second more; or fast enough after it.
        var answers = [2, 3].map { pacing.isTooSlow(byteCount: 10, now: $0 * second) }
        pacing.leaveOut(60 * second)
        answers += [127, 128].map { pacing.isTooSlow(byteCount: 10, now: $0 * second / 2) }
        #expect(answers == [false, false, false, true])
        answers = [others.isTooSlow(byteCount: 5000, now: 2 * second)]
        others.leaveOut(60 * second)
        answers += (1...8).map { others.isTooSlow(byteCount: 5000 + 2000 * $0, now: UInt64(62 + $0) * second) }
        #expect(!answers.contains(true))
    }

    /// A body on its way out goes on. (The server reads it only once we've been held back, and says the rest only once it has all of it.)
    @Test(arguments: [false, true]) func uploadGoesOn(overHTTP2: Bool) throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates), size = 900_000
        defer { gates.openAll() }
        // (HTTP/2's windows for it: all of it at once.)
        let settings = HTTP2Script.frame(4, 0, 0, [0, 4, 0, 0x7F, 0xFF, 0xFF]), room = HTTP2Script.frame(8, 0, 0, [0, 0x7F, 0, 0])
        server.start([overHTTP2
                ? [.readHead, .send(settings + room + HTTP2Script.head(1) + HTTP2Script.data(1, "a", ends: false)), .wait(1), .readStream(1), .send(HTTP2Script.data(1, "b"))]
                : [.readHead, .send(Self.head(2) + Self.text(1)), .wait(1), .readBody, .send(Self.text(1))]])
        var options = TransferOptions()
        options.assumesHTTP2 = overHTTP2
        options.request.kind = .post
        options.request.body = .bytes(Self.text(size))
        let client = try Self.client(), supply = try Supply([(Self.url(server.port), options)]), receiver = supply.receivers[0]
        var isSent = false
        receiver.onBody = { [unowned supply] in
            supply.transfers[0].holdBack()
            gates.open(1)
            // (The system's buffers may have had room for all of it.)
            if isSent { client.goOn(with: supply.transfers[0]) }
        }
        receiver.onSent = { [unowned supply] in
            isSent = true
            client.goOn(with: supply.transfers[0])
        }
        client.run(supply)
        #expect(supply.failed.isEmpty && receiver.byteCount == 2 && supply.transfers[0].info.uploaded == size)
    }

    // MARK: HTTP/2

    /// DATA frames for so many bytes.
    private static func frames(_ stream: UInt32, _ byteCount: Int, ends: Bool = false) -> [UInt8] {
        stride(from: 0, to: byteCount, by: 16384).flatMap { start in
            HTTP2Script.frame(0, ends && start + 16384 >= byteCount ? 1 : 0, stream, text(min(16384, byteCount - start)))
        }
    }

    private static var prior: TransferOptions {
        var options = TransferOptions()
        options.assumesHTTP2 = true
        return options
    }

    /// A stream's window stays shut until its reader goes on, and the other's opens.
    @Test func overHTTP2() throws {
        let server = try ScriptedServer(), window = Self.window
        server.start([[
            .readHead, .readStream(3), .send(HTTP2Script.settings + HTTP2Script.head(1) + HTTP2Script.head(3) + Self.frames(1, window) + Self.frames(3, window)),
            .readWindowUpdate(3), .send(Self.frames(3, window / 2, ends: true)), .readWindowUpdate(1), .send(Self.frames(1, window / 2, ends: true)),
        ]])
        let client = try Self.client(), supply = try Supply([(Self.url(server.port, "/a"), Self.prior), (Self.url(server.port, "/b"), Self.prior)])
        supply.receivers[0].onBody = { [unowned supply] in if supply.ended.isEmpty { supply.transfers[0].holdBack() } }
        supply.onEnd = { [unowned supply] index in
            guard index == 1 else { return }
            #expect(supply.receivers[0].byteCount == window)
            client.goOn(with: supply.transfers[0])
        }
        client.run(supply)
        #expect(supply.ended == [1, 0] && supply.failed.isEmpty && supply.receivers.allSatisfy { $0.byteCount == window * 3 / 2 })
    }

    /// What no reader gets is done with as it comes: a followed redirect's body, and that of a 401 that's answered.
    @Test(arguments: [302, 401]) func bodiesNobodyReads(_ status: Int) throws {
        let server = try ScriptedServer(), window = Self.window
        let field = status == 302 ? ("location", "/b") : ("www-authenticate", #"Digest realm="r", nonce="abc", qop="auth""#)
        server.start([[
            .readHead, .send(HTTP2Script.settings + HTTP2Script.head(1, status, [field]) + Self.frames(1, window)), .readWindowUpdate(1), .send(Self.frames(1, window / 2)),
            .readWindowUpdate(1), .send(Self.frames(1, window / 2)), .readWindowUpdate(1), .send(Self.frames(1, window / 2, ends: true)), .readStream(3), .send(HTTP2Script.head(3) + HTTP2Script.data(3, "ok")),
        ]])
        var options = Self.prior
        options.redirects.follows = true
        options.request.schemes = .digest
        let supply = try Supply([(HTTPURL(parsing: Array("http://u:p@127.0.0.1:\(server.port)/".utf8).span.bytes), options)])
        try Self.client().run(supply)
        #expect(supply.failed.isEmpty && supply.receivers[0].heads == ["\(status)", "200"] && supply.receivers[0].byteCount == 2)
    }

    // MARK: HTTP/3

    private typealias Step = ScriptedQUICServer.Step
    private static let settings = Step.send([0, 4, 0], on: 3, isFinal: false)
    /// HEADERS (200), and DATA of any size with its length in four bytes.
    private static let answer: [UInt8] = [1, 3, 0, 0, 0xC0 | 25]
    private static func data(_ byteCount: Int) -> [UInt8] { [0] + (0..<4).map { UInt8(truncatingIfNeeded: byteCount >> (24 - 8 * $0)) | ($0 == 0 ? 0x80 : 0) } + text(byteCount) }

    private static var overQUIC: TransferOptions {
        var options = TransferOptions()
        options.tls.verifies = false
        options.http3 = .only
        return options
    }

    /// 99 bodies that nobody reads, and one that's read, much of it before the others stop: just less than what the connection's window is opened again for.
    /// It has room for that one whatever they hold.
    @Test func overHTTP3() throws {
        let window = 16 << 10, count = 100, part = 100 * window, rest = 3 * window
        var steps: [Step] = [Self.settings] + (0..<count).map { .waitForStreamEnd(UInt64($0) * 4) }
        steps += (0..<count).map { .send(Self.answer, on: UInt64($0) * 4, isFinal: false) }
        steps += [.send(Self.data(part), on: 0, isFinal: false), .waitForDelivery]
        steps += (1..<count).map { .send(Self.data(rest), on: UInt64($0) * 4, isFinal: true) }
        steps += [.send(Self.data(part), on: 0, isFinal: true)]
        let server = try ScriptedQUICServer([steps]), client = try Self.client(window: window)
        let supply = try Supply((0..<count).map { _ in try (Self.url(server.port, scheme: "https"), Self.overQUIC) })
        for index in 1..<count { supply.receivers[index].onHead = { [unowned supply] in supply.transfers[index].holdBack() } }
        supply.onEnd = { [unowned supply] index in
            guard index == 0 else { return }
            #expect(supply.receivers[1...].allSatisfy { $0.byteCount == 0 })
            for transfer in supply.transfers[1...] { client.goOn(with: transfer) }
        }
        client.run(supply)
        #expect(supply.ended.first == 0 && supply.failed.isEmpty && supply.receivers[0].byteCount == 2 * part && supply.receivers[1...].allSatisfy { $0.byteCount == rest })
    }

    /// One that goes on is asked after each piece whether that's enough.
    @Test func piecesOverHTTP3() throws {
        let size = 900_000
        let server = try ScriptedQUICServer([[
            Self.settings, .waitForStreamEnd(0), .waitForStreamEnd(4), .send(Self.answer + Self.data(size), on: 0, isFinal: true), .waitForDelivery,
            .send(Self.answer + Self.data(1), on: 4, isFinal: true),
        ]])
        let client = try Self.client(window: 1 << 20), supply = try Supply((0..<2).map { _ in try (Self.url(server.port, scheme: "https"), Self.overQUIC) }), receiver = supply.receivers[0]
        var last = 0, largest = 0
        receiver.onHead = { [unowned supply] in supply.transfers[0].holdBack() }
        receiver.onBody = { [unowned supply, unowned receiver] in
            // (Before the other's end, what came along with the head.)
            guard supply.ended == [1] else { return }
            largest = max(largest, receiver.byteCount - last)
            last = receiver.byteCount
            supply.transfers[0].holdBack()
            client.goOn(with: supply.transfers[0])
        }
        supply.onEnd = { [unowned supply, unowned receiver] index in
            guard index == 1 else { return }
            last = receiver.byteCount
            client.goOn(with: supply.transfers[0])
        }
        client.run(supply)
        #expect(supply.ended == [1, 0] && supply.failed.isEmpty && receiver.byteCount == size)
        #expect(largest > 0 && largest <= 256 << 10, "\(largest)")
    }

    /// The connection goes while one is held back: it has what came before that, and then it fails, unless that was all.
    @Test(arguments: [false, true]) func closedOverHTTP3(isWhole: Bool) throws {
        let size = 900_000, body = isWhole ? Self.data(size) : Self.data(size + 1).dropLast()
        let server = try ScriptedQUICServer([[Self.settings, .waitForStreamEnd(0), .send(Self.answer + body, on: 0, isFinal: isWhole), .waitForDelivery, .close(code: 0)]])
        let supply = try Supply([(Self.url(server.port, scheme: "https"), Self.overQUIC)]), receiver = supply.receivers[0]
        receiver.onHead = { [unowned supply] in supply.transfers[0].holdBack() }
        receiver.onBody = receiver.onHead
        try Self.client(window: 1 << 20).run(supply)
        #expect(receiver.byteCount == size && supply.failed == (isWhole ? [] : [0]))
    }

    /// A connection that takes no third request, of whose two one is held back when the other ends: nobody will make room for the one that waits, which goes to a connection of its own.
    @Test func waitingBesideAHeldBackOne() throws {
        var serverOptions = ScriptedQUICServer.Options()
        serverOptions.streamCount = 2
        let server = try ScriptedQUICServer([
            [Self.settings, .waitForStreamEnd(0), .waitForStreamEnd(4), .send(Self.answer + Self.data(1), on: 0, isFinal: false), .waitForDelivery,
             .send(Self.answer + Self.data(1), on: 4, isFinal: true), .send(Self.data(1), on: 0, isFinal: true)],
            [Self.settings, .waitForStreamEnd(0), .send(Self.answer + Self.data(1), on: 0, isFinal: true)],
        ], options: serverOptions)
        let client = try Self.client(), supply = try Supply((0..<3).map { _ in try (Self.url(server.port, scheme: "https"), Self.overQUIC) })
        supply.receivers[0].onBody = { [unowned supply] in
            guard supply.ended.isEmpty else { return }
            supply.transfers[0].holdBack()
        }
        supply.onEnd = { [unowned supply] index in
            guard index == 2 else { return }
            client.goOn(with: supply.transfers[0])
        }
        client.run(supply)
        #expect(supply.ended == [1, 2, 0] && supply.failed.isEmpty && supply.receivers[0].byteCount == 2)
    }
}
