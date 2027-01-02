import Bytes
import BytesQUICTestSupport
import BytesTesting
import Foundation
import HTTPBytes
import SwurlCore
import Testing

/// ``AsyncClient/open(_:_:)``: bodies read as they come, or not at all. Servers wait for each other by gates, never for time.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct ResponseBodyTests {
    enum Version: CaseIterable { case http1, http2, http3 }

    private static func url(_ port: UInt16, _ path: String = "/", scheme: String = "http") throws -> HTTPURL { try HTTPURL(parsing: Array("\(scheme)://127.0.0.1:\(port)\(path)".utf8).span.bytes) }
    private static func head(_ byteCount: Int, _ fields: String = "") -> [UInt8] { Array("HTTP/1.1 200 OK\r\n\(fields)Content-Length: \(byteCount)\r\n\r\n".utf8) }
    private static func text(_ byteCount: Int) -> [UInt8] { [UInt8](repeating: 0x61, count: byteCount) }
    private static func wait(for gate: Int, _ gates: ScriptedServer.Gates) async { gates.wait(gate) }

    private static func options(_ version: Version) -> TransferOptions {
        var options = TransferOptions()
        options.assumesHTTP2 = version == .http2
        options.tls.verifies = false
        options.http3 = version == .http3 ? .only : .never
        return options
    }

    /// HEADERS (200), and DATA of any size with its length in four bytes.
    private static let answer: [UInt8] = [1, 3, 0, 0, 0xC0 | 25]
    private static func data(_ byteCount: Int) -> [UInt8] { [0] + (0..<4).map { UInt8(truncatingIfNeeded: byteCount >> (24 - 8 * $0)) | ($0 == 0 ? 0x80 : 0) } + text(byteCount) }
    private static func frames(_ stream: UInt32, _ byteCount: Int) -> [UInt8] {
        stride(from: 0, to: byteCount, by: 16384).flatMap { HTTP2Script.frame(0, $0 + 16384 >= byteCount ? 1 : 0, stream, text(min(16384, byteCount - $0))) }
    }

    /// How many bytes come until the end.
    private static func count(_ body: ResponseBody) async throws(TransferError) -> Int {
        var buffer = ByteBuffer(capacity: 0), count = 0
        while try await body.read(into: &buffer) { count += buffer.unreadByteCount }
        return count
    }

    /// What `body` does in a task that was cancelled before.
    private static func cancelled<Value: Sendable>(_ body: @escaping @Sendable () async throws -> Value) async -> Result<Value, any Error> {
        await Task(executorPreference: OwnThreads.executor) {
            withUnsafeCurrentTask { $0!.cancel() }
            return try await body()
        }.result
    }

    private static func isCancelled(_ result: Result<some Any, any Error>) -> Bool { if case let .failure(error) = result { (error as? TransferError)?.code == .cancelled } else { false } }

    // MARK: Reading

    /// All that's asked for is there already, or the next piece is: a cancelled reader gets none of it all the same, and the request ends. What's over is over.
    @Test(arguments: [false, true]) func cancelledWithMoreToRead(isOver: Bool) async throws {
        let server = try ScriptedServer(), url = try Self.url(server.port)
        server.start([[.readRequest, .send(Self.head(6) + Self.text(isOver ? 6 : 3)), .waitForClose], [.readRequest, .send(Self.head(1) + Self.text(1)), .waitForClose]])
        // (A client each: what's over keeps its connection, whose server has no more to say.)
        do {
            let body = try await AsyncClient().open(url).body
            if isOver { while body.metrics == nil { await Task.yield() } }
            let result = await Self.cancelled {
                var buffer = ByteBuffer(capacity: 0)
                return try await body.read(into: &buffer)
            }
            #expect(Self.isCancelled(result))
            let next = await Self.cancelled {
                var iterator = body.makeAsyncIterator()
                return try await iterator.next()
            }
            #expect(Self.isCancelled(next))
        }
        do {
            let body = try await AsyncClient().open(url).body
            #expect(try await Self.count(body) == 1)
            let end = await Self.cancelled {
                var iterator = body.makeAsyncIterator()
                return try await iterator.next()
            }
            #expect(try end.get() == nil)
        }
        _ = server.stop()
    }

    /// What has come is there before the rest is sent; and in an array each, the same.
    @Test(arguments: [false, true]) func asItComes(isIterated: Bool) async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        server.start([[.readRequest, .send(Self.head(6, "X: y\r\n")), .wait(1), .send(Self.text(1)), .wait(2), .send(Self.text(5))]])
        let response = try await AsyncClient().open(Self.url(server.port)), body = response.body
        #expect(response.status == .ok && response.version == .http1_1 && response.fields.count == 2)
        gates.open(1)
        if isIterated {
            var iterator = body.makeAsyncIterator()
            #expect(try await iterator.next() == Self.text(1))
            gates.open(2)
            var rest: [UInt8] = []
            while let piece = try await iterator.next() { rest += piece }
            #expect(rest == Self.text(5))
            #expect(try await iterator.next() == nil)
        } else {
            var buffer = ByteBuffer(capacity: 100)
            buffer.append(copying: Self.text(100).span.bytes)
            #expect(try await body.read(into: &buffer))
            #expect(buffer.unreadByteCount == 1)
            gates.open(2)
            #expect(try await Self.count(body) == 5)
            #expect(try await Self.count(body) == 0)
        }
    }

    /// Compressed, it's decoded as it's read, a piece at a time, whatever a few bytes make; and one that ends too early says so after what came.
    @Test(arguments: [false, true]) func compressed(isCutShort: Bool) async throws {
        let size = 20_000_000, whole = try [UInt8]((Data(Self.text(size)) as NSData).compressed(using: .zlib) as Data), server = try ScriptedServer()
        let sent = whole.prefix(isCutShort ? whole.count / 2 : whole.count)
        server.start([[.readRequest, .send(Self.head(sent.count, "Content-Encoding: deflate\r\n") + sent)]])
        var options = TransferOptions()
        options.request.acceptsCompression = true
        let client = AsyncClient(), body = try await client.open(Self.url(server.port), options).body
        var buffer = ByteBuffer(capacity: 0), count = 0, largest = 0, code: TransferErrorCode?
        do throws(TransferError) {
            while try await body.read(into: &buffer) {
                count += buffer.unreadByteCount
                largest = max(largest, buffer.unreadByteCount)
            }
        } catch { code = error.code }
        #expect(code == (isCutShort ? .badContentEncoding : nil) && largest <= 512 << 10)
        #expect(isCutShort ? count > size / 4 && count < size : count == size)
    }

    /// The most a body may have holds for what's made of it, too.
    @Test func decodedTooLarge() async throws {
        let whole = try [UInt8]((Data(Self.text(1_000_000)) as NSData).compressed(using: .zlib) as Data), server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.head(whole.count, "Content-Encoding: deflate\r\n") + whole)]])
        var options = TransferOptions()
        options.request.acceptsCompression = true
        options.maximumBodyByteCount = 900_000
        let body = try await AsyncClient().open(Self.url(server.port), options).body
        let error = await #expect(throws: TransferError.self) { _ = try await Self.count(body) }
        #expect(whole.count < 900_000 && error?.code == .fileSizeExceeded)
    }

    /// The bytes before a failure come first.
    @Test func cutShort() async throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.head(10) + Self.text(4)), .close]])
        let body = try await AsyncClient().open(Self.url(server.port)).body
        var buffer = ByteBuffer(capacity: 0), count = 0
        let error = await #expect(throws: TransferError.self) { while try await body.read(into: &buffer) { count += buffer.unreadByteCount } }
        #expect(error?.code == .partialFile && count == 4)
    }

    // MARK: Ends

    /// A body that's let go of, and a reader that's cancelled: the server hears of both.
    @Test(arguments: [false, true]) func letGo(isRead: Bool) async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        server.start([[.readHead, .send(HTTP2Script.settings), .readStream(1), .send(HTTP2Script.head(1) + HTTP2Script.data(1, "a", ends: false)), .readReset(1), .open(1)]])
        let client = AsyncClient(), url = try Self.url(server.port)
        if isRead {
            let body = try await client.open(url, Self.options(.http2)).body
            var iterator = body.makeAsyncIterator()
            #expect(try await iterator.next() == [0x61])
            let task = Task.immediate(executorPreference: OwnThreads.executor) { () -> TransferErrorCode? in
                do throws(TransferError) { _ = try await Self.count(body) } catch { return error.code }
                return nil
            }
            task.cancel()
            #expect(await task.value == .cancelled)
        } else {
            #expect(try await client.open(url, Self.options(.http2)).status == .ok)
        }
        await Self.wait(for: 1, gates)
    }

    /// The client stays as long as a body of its that's read.
    @Test func bodyKeepsTheClient() async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        server.start([[.readRequest, .send(Self.head(2) + Self.text(1)), .wait(1), .send(Self.text(1))]])
        var response: StreamingResponse? = try await AsyncClient(context: ConnectionContext(), limits: AsyncClientLimits()) { gates.open(2) }.open(Self.url(server.port))
        gates.open(1)
        #expect(try await Self.count(response!.body) == 2)
        response = nil
        await Self.wait(for: 2, gates)
        #expect(server.stop().count == 1)
    }

    // MARK: Bodies nobody reads

    /// 60 of them, by a client that has room for four, over connections of which each host may have four; and a 61st that's read. Then the readers come back, and each has it all.
    @Test(arguments: Version.allCases) func manyUnread(_ version: Version) async throws {
        let count = 60, size = 400_000, gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        switch version {
        case .http1: server.start((0...count).map { _ in [.readRequest, .send(Self.head(size) + Self.text(size))] })
        case .http2:
            // (All that the windows allow at first; the rest once there's room.)
            let window = 64 << 10
            server.start([[.readHead, .send(HTTP2Script.settings)] + (0...count).flatMap { index -> [ScriptedServer.Step] in
                let stream = UInt32(2 * index + 1)
                return [.readStream(stream), .send(HTTP2Script.head(stream) + Self.frames(stream, window))]
            }])
        case .http3: break
        }
        let quicServer = try ScriptedQUICServer([[.send([0, 4, 0], on: 3, isFinal: false)] + (0...count).flatMap { index -> [ScriptedQUICServer.Step] in
            [.waitForStreamEnd(UInt64(4 * index)), .send(Self.answer + Self.data(size), on: UInt64(4 * index), isFinal: true)]
        }])
        var limits = AsyncClientLimits()
        (limits.maximumCount, limits.maximumConnectionsPerHost, limits.bodyBufferSize) = (4, 4, 64 << 10)
        let client = AsyncClient(limits: limits), options = Self.options(version)
        let url = try version == .http3 ? Self.url(quicServer.port, scheme: "https") : Self.url(server.port), expected = version == .http2 ? 64 << 10 : size
        var bodies: [ResponseBody] = []
        for _ in 0..<count { try await bodies.append(client.open(url, options).body) }
        #expect(try await Self.count(client.open(url, options).body) == expected)
        for body in bodies { #expect(try await Self.count(body) == expected) }
    }

    /// 20 that nobody reads, each with all that its window lets the server send, and a large one that's read, on the same connection: it goes on as if it were alone.
    @Test(arguments: [Version.http2, .http3]) func largeOneBesideUnread(_ version: Version) async throws {
        let count = 20, size = 300_000, largeSize = 2 << 20, window = 256 << 10, server = try ScriptedServer()
        server.start([[.readHead, .send(HTTP2Script.settings)] + (0...count).flatMap { index -> [ScriptedServer.Step] in
            let stream = UInt32(2 * index + 1)
            guard index == count else { return [.readStream(stream), .send(HTTP2Script.head(stream) + Self.frames(stream, window))] }
            // (Half a window more each time it's told of room: that's the least there is.)
            let piece = HTTP2Script.frame(0, 0, stream, Self.text(16384)), half = [UInt8]([[UInt8]](repeating: piece, count: window / 32768).joined())
            return [.readStream(stream), .send(HTTP2Script.head(stream) + half + half)]
                + (0..<(largeSize - window) / (window / 2)).flatMap { _ in [.readWindowUpdate(stream), .send(half)] } + [.send(HTTP2Script.data(stream, ""))]
        }])
        let quicServer = try ScriptedQUICServer([[.send([0, 4, 0], on: 3, isFinal: false)] + (0...count).flatMap { index -> [ScriptedQUICServer.Step] in
            [.waitForStreamEnd(UInt64(4 * index)), .send(Self.answer + Self.data(index == count ? largeSize : size), on: UInt64(4 * index), isFinal: true)]
        }])
        var limits = AsyncClientLimits()
        limits.bodyBufferSize = window
        let client = AsyncClient(limits: limits), options = Self.options(version)
        let url = try version == .http3 ? Self.url(quicServer.port, scheme: "https") : Self.url(server.port), expected = version == .http2 ? window : size
        var bodies: [ResponseBody] = []
        for _ in 0..<count { try await bodies.append(client.open(url, options).body) }
        #expect(try await Self.count(client.open(url, options).body) == largeSize)
        for body in bodies { #expect(try await Self.count(body) == expected) }
    }

    /// Small ones that nobody has read yet, more than may wait: their servers aren't asked to, and none counts.
    @Test func smallOnesUnreadOverHTTP3() async throws {
        let size = 100_000, count = 8, server = try ScriptedQUICServer([[.send([0, 4, 0], on: 3, isFinal: false)] + (0..<count).flatMap { index -> [ScriptedQUICServer.Step] in
            [.waitForStreamEnd(UInt64(4 * index)), .send(Self.answer + Self.data(size), on: UInt64(4 * index), isFinal: true), .waitForDelivery]
        }])
        var limits = AsyncClientLimits(), bodies: [ResponseBody] = []
        limits.maximumPausedCount = 4
        let client = AsyncClient(limits: limits), url = try Self.url(server.port, scheme: "https")
        for _ in 0..<count { try await bodies.append(client.open(url, Self.options(.http3)).body) }
        for body in bodies { #expect(try await Self.count(body) == size) }
    }

    /// All that a host may have is taken by one that nobody reads: the one connection, or the one stream on it. The next gets a connection of its own, whether it waited for that
    /// already when nobody read any more, or comes later.
    @Test(arguments: [Version.http1, .http3], [false, true]) func besideUnread(_ version: Version, isWaiting: Bool) async throws {
        let size = 40000, gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        server.start([[.readRequest, .send(Self.head(2 * size)), .wait(1), .send(Self.text(size))], [.readRequest, .send(Self.head(1) + Self.text(1))]])
        var serverOptions = ScriptedQUICServer.Options()
        serverOptions.streamCount = 1
        let settings = ScriptedQUICServer.Step.send([0, 4, 0], on: 3, isFinal: false)
        let quicServer = try ScriptedQUICServer([
            [settings, .waitForStreamEnd(0), .send(Self.answer, on: 0, isFinal: false), .waitForDelivery, .call { gates.wait(1) }, .send(Self.data(size), on: 0, isFinal: false)],
            [settings, .waitForStreamEnd(0), .send(Self.answer + Self.data(1), on: 0, isFinal: true)],
        ], options: serverOptions)
        var limits = AsyncClientLimits()
        (limits.maximumCount, limits.bodyBufferSize) = (isWaiting ? 3 : 1, 64 << 10)
        if version == .http1 { limits.maximumConnectionsPerHost = 1 }
        let client = AsyncClient(limits: limits), options = Self.options(version), url = try version == .http3 ? Self.url(quicServer.port, scheme: "https") : Self.url(server.port)
        let first = try await client.open(url, options).body
        func start() -> Task<Int?, Never> { Task.immediate(executorPreference: OwnThreads.executor) { try? await Self.count(client.open(url, options).body) } }
        let second = start()
        // (Once this one is seen to, so has the one before it.)
        let third = start()
        third.cancel()
        #expect(await third.value == nil)
        gates.open(1)
        #expect(await second.value == 1)
        var buffer = ByteBuffer(capacity: 0)
        #expect(try await first.read(into: &buffer))
    }

    /// One more than may wait for their readers fails, and says why; the others are as they were.
    @Test func tooManyPaused() async throws {
        let server = try ScriptedServer(), size = 1_000_000
        // (The last goes on the first's connection.)
        let answer: [ScriptedServer.Step] = [.readRequest, .send(Self.head(size) + Self.text(size))]
        server.start([answer + answer, answer])
        var limits = AsyncClientLimits()
        (limits.maximumPausedCount, limits.maximumCount, limits.bodyBufferSize) = (1, 1, 64 << 10)
        let client = AsyncClient(limits: limits), url = try Self.url(server.port), first = try await client.open(url).body
        // (It starts once the first is held back.)
        let error = await #expect(throws: TransferError.self) { _ = try await client.open(url) }
        #expect(error?.code == .outOfMemory)
        #expect(try await Self.count(first) == size)
        #expect(try await Self.count(client.open(url).body) == size)
    }
}
