import Bytes
import BytesTesting
import BytesTestSupport
import Foundation
import HTTPBytes
import SwurlCore
import Synchronization
import Testing

/// What an ``AsyncClient`` offers beside requests: its defaults, cookies, ways of reading a body and of giving one, and what its errors say.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct AsyncClientAPITests {
    private typealias Gates = ScriptedServer.Gates
    private typealias Step = ScriptedServer.Step

    private static func url(_ port: UInt16, _ path: String = "/") throws -> HTTPURL { try HTTPURL("http://127.0.0.1:\(port)\(path)") }
    private static func answer(_ body: String, _ status: String = "200 OK", _ fields: String = "") -> [UInt8] {
        Array("HTTP/1.1 \(status)\r\n\(fields)Content-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)
    }

    private static func chunk(_ text: String) -> [UInt8] { Array("\(String(text.utf8.count, radix: 16))\r\n\(text)\r\n".utf8) }
    private static let chunkedHead = Array("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
    private static func text(_ records: [[UInt8]]) -> String { records.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "|") }

    /// The error that `body` ends with.
    private static func failure<Value>(_ body: () async throws(TransferError) -> Value) async -> TransferError? {
        do throws(TransferError) { _ = try await body() } catch { return error }
        return nil
    }

    private static var prior: TransferOptions {
        var options = TransferOptions()
        options.assumesHTTP2 = true
        return options
    }

    // MARK: Defaults

    /// A request that brings no options has the client's, and one that does has its own.
    @Test func defaults() async throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.answer("a")), .readRequest, .send(Self.answer("b")), .readRequest, .send(Self.answer("c", "200 OK", "Connection: close\r\n")), .close]])
        var defaults = TransferOptions.api()
        defaults.request.userAgent = Array("app/1".utf8)
        let client = AsyncClient(defaults), url = try Self.url(server.port)
        #expect(try await client.response(to: url).text == "a")
        #expect(try await client.response(to: url, TransferOptions()).text == "b")
        #expect(try await client.open(url).body.collect() == Array("c".utf8))
        let heads = try #require(server.stop().first.map { String(decoding: $0, as: UTF8.self).components(separatedBy: "GET / ") }).dropFirst()
        #expect(heads.map { $0.contains("User-Agent: app/1") } == [true, false, true])
        #expect(heads.map { $0.contains("Accept-Encoding: ") } == [true, false, true])
        // What it does unless it's told otherwise.
        let usual = AsyncClient().defaults
        #expect(usual.tls.offersHTTP2 && usual.request.acceptsCompression && usual.connection.connectTimeout == .seconds(10) && !usual.redirects.follows)
    }

    // MARK: Cookies

    /// A login that sets one and redirects arrives with it; and it's there for whoever looks, and gone for whoever logs out.
    @Test func login() async throws {
        let server = try ScriptedServer()
        server.start([[
            .readRequest, .send(Self.answer("", "302 Found", "Set-Cookie: session=1; Path=/\r\nLocation: /home\r\n")), .readRequest, .send(Self.answer("home")),
            .readRequest, .send(Self.answer("out")), .readRequest, .send(Self.answer("none", "200 OK", "Connection: close\r\n")), .close,
        ]])
        let client = AsyncClient(cookies: CookieJar()), url = try Self.url(server.port, "/login")
        var options = client.defaults
        options.redirects.follows = true
        #expect(try await client.response(to: url, options).text == "home")
        #expect(await client.withCookies(\.count) == 1)
        options.usesCookies = false
        #expect(try await client.response(to: Self.url(server.port, "/apart"), options).text == "out")
        await client.withCookies { $0 = CookieJar() }
        #expect(try await client.response(to: Self.url(server.port, "/after")).text == "none")
        let heads = Self.text(server.stop()).components(separatedBy: "GET ").dropFirst()
        #expect(heads.map { $0.contains("Cookie: session=1") } == [false, true, false, false])
        // One that has none says so.
        #expect(await AsyncClient().withCookies(\.count) == nil)
    }

    /// A cookie that comes with a body that goes on and on is there as soon as its head is.
    @Test func cookiesBeforeTheBody() async throws {
        let gates = Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        server.start([
            [.readRequest, .send(Array("HTTP/1.1 200 OK\r\nSet-Cookie: a=b\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)), .wait(1), .send(Array("0\r\n\r\n".utf8)), .close],
            [.readRequest, .send(Self.answer("ok", "200 OK", "Connection: close\r\n")), .close],
        ])
        let client = AsyncClient(cookies: CookieJar()), url = try Self.url(server.port), stream = try await client.open(url)
        #expect(try await client.response(to: url).text == "ok")
        gates.open(1)
        #expect(try await stream.body.collect().isEmpty)
        #expect(Self.text(server.stop()).components(separatedBy: "Cookie: a=b").count == 2)
    }

    /// Who logs out while a stream goes on stays logged out when that ends: what its head set was stored once.
    @Test func cookiesOnce() async throws {
        let gates = Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        server.start([[.readRequest, .send(Array("HTTP/1.1 200 OK\r\nSet-Cookie: session=a\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)), .wait(1), .send(Array("0\r\n\r\n".utf8))]])
        let client = AsyncClient(cookies: CookieJar()), stream = try await client.open(Self.url(server.port))
        #expect(await client.withCookies(\.count) == 1)
        await client.withCookies { $0 = CookieJar() }
        gates.open(1)
        #expect(try await stream.body.collect().isEmpty)
        #expect(await client.withCookies(\.count) == 0)
    }

    /// Looked at while many requests are under way.
    @Test func cookiesMeanwhile() async throws {
        let server = try ScriptedServer(), count = 50
        server.start(Array(repeating: (0..<count).flatMap { _ in [Step.readRequest, .send(Self.answer("a", "200 OK", "Set-Cookie: a=b\r\n"))] }, count: 4))
        var limits = AsyncClientLimits()
        limits.maximumConnectionsPerHost = 4
        let client = AsyncClient(limits: limits, cookies: CookieJar()), url = try Self.url(server.port)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<count {
                group.addTask {
                    let text = try await client.response(to: url).text
                    #expect(text == "a")
                }
                group.addTask { #expect(await client.withCookies { jar in index + jar.count - jar.count } == index) }
            }
            try await group.waitForAll()
        }
        #expect(await client.withCookies(\.count) == 1)
    }

    // MARK: Reading a body

    /// However it's cut, a line is a line; what follows those that were read is the next reader's.
    @Test func lines() async throws {
        let server = try ScriptedServer(), whole = "one\r\n\ntw\ro\nthree\nrest\nand more"
        let pieces = whole.utf8.map { Self.chunk(String(decoding: [$0], as: UTF8.self)) }
        server.start([
            [.readRequest, .send(Self.chunkedHead)] + pieces.map { .send($0) } + [.send(Array("0\r\n\r\n".utf8)), .readRequest, .send(Self.answer(whole)), .readRequest, .send(Self.answer(whole))],
        ])
        let client = AsyncClient(), url = try Self.url(server.port)
        for _ in 0..<2 {
            var found: [String] = []
            for try await line in try await client.open(url).body.lines { found.append(line) }
            #expect(found == ["one", "", "tw\ro", "three", "rest", "and more"])
        }
        let body = try await client.open(url).body
        var lines = body.lines.makeAsyncIterator()
        for expected in ["one", "", "tw\ro", "three"] { #expect(try await lines.next() == expected) }
        #expect(try await body.collect() == Array("rest\nand more".utf8))
        #expect(try await lines.next() == nil)
    }

    /// A line without an end isn't kept without one; and one that's as long as it may be is taken.
    @Test func longLines() async throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.answer("abcd\nabcde\n"))]])
        let body = try await AsyncClient().open(Self.url(server.port)).body
        var lines = body.lines(ofAtMost: 4).makeAsyncIterator()
        #expect(try await lines.next() == "abcd")
        #expect(await Self.failure { () throws(TransferError) in try await lines.next() }?.code == .fileSizeExceeded)
    }

    @Test func wholeBodies() async throws {
        let server = try ScriptedServer(), directory = try TemporaryDirectory(prefix: "swurl")
        defer { directory.remove() }
        server.start(Array(repeating: [.readRequest, .send(Self.answer("0123456789", "200 OK", "Connection: close\r\n")), .close], count: 4))
        let client = AsyncClient(), url = try Self.url(server.port)
        #expect(try await client.open(url).body.collect(atMost: 10).count == 10)
        #expect(await Self.failure { () throws(TransferError) in try await client.open(url).body.collect(atMost: 9) }?.code == .fileSizeExceeded)
        let path = directory.path("body").path, file = open(path, O_WRONLY | O_CREAT, 0o600)
        defer { close(file) }
        #expect(try await client.open(url).body.write(to: file) == 10)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "0123456789")
        // (Open for reading only.)
        let unwritable = open(path, O_RDONLY)
        defer { close(unwritable) }
        let failure = try await client.open(url)
        let error = await Self.failure { () throws(TransferError) in try await failure.body.write(to: unwritable) }
        #expect(error?.code == .writeError && error?.systemError == EBADF)
    }

    /// Somebody else ends it while it's read: the reader hears so, the server too, and whoever comes later.
    @Test func ended() async throws {
        let gates = Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        // (There's no more to read once the connection is closed.)
        server.start([[.readRequest, .send(Self.chunkedHead + Self.chunk("first\n")), .readHead, .open(1)]])
        let client = AsyncClient(), body = try await client.open(Self.url(server.port)).body
        var lines = body.lines.makeAsyncIterator()
        #expect(try await lines.next() == "first")
        async let next = Self.failure { () throws(TransferError) in try await body.collect() }
        body.cancel()
        #expect(await next?.code == .cancelled)
        gates.wait(1)
        #expect(await Self.failure { () throws(TransferError) in try await lines.next() }?.code == .cancelled)
        #expect(await Self.failure { () throws(TransferError) in try await body.collect() }?.code == .cancelled)
    }

    /// One that was read to its end stays what it was; one that's whole and unread is dropped.
    @Test func endedAtItsEnd() async throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.answer("a")), .readRequest, .send(Self.answer("b"))]])
        let client = AsyncClient(), url = try Self.url(server.port), read = try await client.open(url).body
        #expect(try await read.collect() == [0x61])
        read.cancel()
        #expect(try await read.collect() == [])
        let unread = try await client.open(url).body
        // (Its end has come.)
        while unread.metrics == nil { await Task.yield() }
        unread.cancel()
        #expect(await Self.failure { () throws(TransferError) in try await unread.collect() }?.code == .cancelled)
    }

    /// What was read past a line is dropped with the rest, though all of it has come.
    @Test func endedBetweenLines() async throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.answer("a\nb\nc\n"))]])
        let body = try await AsyncClient().open(Self.url(server.port)).body
        var lines = body.lines.makeAsyncIterator()
        while body.metrics == nil { await Task.yield() }
        #expect(try await lines.next() == "a")
        body.cancel()
        #expect(await Self.failure { () throws(TransferError) in try await lines.next() }?.code == .cancelled)
    }

    /// The second of two readers hears that there's another, which goes on.
    @Test func twoReaders() async throws {
        let gates = Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        server.start([[.readRequest, .send(Self.chunkedHead), .wait(1), .send(Self.chunk("late") + Array("0\r\n\r\n".utf8))]])
        let body = try await AsyncClient().open(Self.url(server.port)).body
        let first = Task.immediate(executorPreference: OwnThreads.executor) { try await body.collect() }
        #expect(await Self.failure { () throws(TransferError) in try await body.collect() }?.code == .badArgument)
        var buffer = ByteBuffer(capacity: 0)
        do throws(TransferError) {
            _ = try await body.read(into: &buffer)
            Issue.record("no error")
        } catch { #expect(error.code == .badArgument) }
        gates.open(1)
        #expect(try await first.value == Array("late".utf8))
    }

    @Test func statuses() async throws {
        let server = try ScriptedServer()
        server.start([[.readRequest, .send(Self.answer("gone", "404 Not Found", "Retry-After: 7\r\n")), .readRequest, .send(Self.answer("as it was", "399 Odd")), .readRequest, .send(Self.answer("x", "500 No"))]])
        let client = AsyncClient(), url = try Self.url(server.port), answer = try await client.response(to: url)
        #expect(answer.header(.retryAfter) == "7" && answer.header(.server) == nil && answer.text == "gone")
        let error = await Self.failure { () throws(TransferError) in try answer.checkingStatus() }
        #expect(error?.code == .httpError && error?.status?.code == 404 && error?.systemError == 0 && error?.mayHaveReachedServer == true)
        #expect(error?.message == "The requested URL returned error: 404")
        #expect(try await client.response(to: url).checkingStatus().text == "as it was")
        #expect(await Self.failure { () throws(TransferError) in try await client.open(url).checkingStatus() }?.status?.code == 500)
        #expect(TransferError(.couldNotConnect, "", systemError: ECONNREFUSED).systemError == ECONNREFUSED && TransferError(.couldNotConnect, "", systemError: 404).status == nil)
        // (Four words are thrown in registers.)
        #expect(MemoryLayout<TransferError>.size == 32)
    }

    // MARK: Giving a body

    /// From a stream, in chunks or of a known size, and from another response.
    @Test(arguments: [nil, 6]) func pieces(byteCount: Int?) async throws {
        let server = try ScriptedServer()
        server.start(["abcdef", "ok", "ok"].map { [.readRequest, .send(Self.answer($0, "200 OK", "Connection: close\r\n")), .close] })
        let client = AsyncClient(), url = try Self.url(server.port)
        let (pieces, continuation) = AsyncStream.makeStream(of: [UInt8].self)
        let source = try await client.open(url)
        var options = client.defaults
        (options.request.kind, options.request.expectTimeout) = (.post, .zero)
        options.request.body = .pieces(source.body, byteCount: byteCount)
        #expect(try await client.response(to: url, options).text == "ok")
        options.request.body = .pieces(pieces, byteCount: byteCount)
        async let answer = client.response(to: url, options)
        for piece in ["ab", "", "cdef"] { continuation.yield(Array(piece.utf8)) }
        continuation.finish()
        #expect(try await answer.text == "ok")
        let posts = server.stop().dropFirst().map { String(decoding: $0, as: UTF8.self) }
        #expect(posts.count == 2)
        for post in posts {
            #expect(post.hasSuffix(byteCount == nil ? "0\r\n\r\n" : "\r\n\r\nabcdef") && post.contains(byteCount == nil ? "Transfer-Encoding: chunked" : "Content-Length: 6"))
        }
    }

    /// Its own error is the request's. It's let go of when the request is over, and never begun if there's no connection.
    @Test func piecesAndTheirEnds() async throws {
        struct Broken: Error {}
        let server = try ScriptedServer(), client = AsyncClient(), url = try Self.url(server.port)
        server.start([[.readHead, .waitForClose], [.readHead, .send(Self.answer("no", "413 Too Large", "Connection: close\r\n")), .close]])
        var options = client.defaults
        (options.request.kind, options.request.expectTimeout) = (.post, .zero)
        options.request.body = .pieces(AsyncThrowingStream<[UInt8], any Error> { continuation in
            continuation.yield([1, 2, 3])
            continuation.finish(throwing: Broken())
        })
        let error = await Self.failure { () throws(TransferError) in try await client.response(to: url, options) }
        #expect(error?.code == .readError && error?.underlying is Broken && error?.mayHaveReachedServer == true)
        // An answer that needs no more of it.
        let isEnded = Mutex(false), end = DispatchSemaphore(value: 0)
        let (endless, continuation) = AsyncStream.makeStream(of: [UInt8].self)
        continuation.onTermination = { _ in
            isEnded.withLock { $0 = true }
            end.signal()
        }
        continuation.yield([1])
        options.request.body = .pieces(endless)
        #expect(try await client.response(to: url, options).status.code == 413)
        Self.wait(end)
        #expect(isEnded.withLock { $0 })
        // Nobody listens at port 1.
        let isAsked = Mutex(false)
        options.request.body = .pieces(AsyncStream<[UInt8]> {
            isAsked.withLock { $0 = true }
            return nil
        })
        let nobody = try Self.url(1), refused = await Self.failure { () throws(TransferError) in try await client.response(to: nobody, options) }
        #expect(refused?.code == .couldNotConnect && refused?.mayHaveReachedServer == false)
        #expect(!isAsked.withLock { $0 })
    }

    private static func wait(_ end: DispatchSemaphore) { end.wait() }

    /// Cancelled along with whoever writes it: that's what the request says, whichever it hears of first.
    @Test func cancelledUpload() async throws {
        let gates = Gates(), server = try ScriptedServer(gates: gates), client = AsyncClient(), url = try Self.url(server.port)
        defer { gates.openAll() }
        server.start([[.readHead, .open(1), .waitForClose]])
        let body = AsyncBody()
        var options = client.defaults
        (options.request.kind, options.request.expectTimeout, options.request.body) = (.post, .zero, .source(body, byteCount: nil))
        let request = Task(executorPreference: OwnThreads.executor) { [options] in await Self.failure { () throws(TransferError) in try await client.response(to: url, options) } }
        gates.wait(1)
        // (The writer alone: the request hears of it from there, and isn't cancelled itself.)
        body.fail(CancellationError())
        let error = await request.value
        #expect(error?.code == .cancelled && error?.underlying is CancellationError && error?.message == "Cancelled")
        #expect("\(AsyncBody.Failure.notWanted)".contains("its response"))
    }

    // MARK: What errors say

    /// Whether a request may have been acted on: what a caller may do about it hangs on that.
    @Test func whetherItArrived() async throws {
        let gates = Gates(), server = try ScriptedServer(gates: gates), other = try ScriptedServer(), client = AsyncClient(), url = try Self.url(server.port)
        defer { gates.openAll() }
        // A kept connection that takes a request along, and then nobody's there; and a redirect to nobody.
        server.start([
            [.readRequest, .close],
            [.readRequest, .send(Self.answer("", "307 There", "Connection: close\r\nLocation: http://127.0.0.1:1/\r\n")), .close],
            [.readRequest, .open(1), .waitForClose],
        ])
        var post = client.defaults
        (post.request.kind, post.request.body, post.redirects.follows) = (.post, .bytes([1]), true)
        func failure(_ url: HTTPURL, _ options: TransferOptions) async -> TransferError? { await Self.failure { () throws(TransferError) in try await client.response(to: url, options) } }
        let nobody = try Self.url(1), others = try Self.url(other.port), unsent = await failure(nobody, post)
        #expect(unsent?.code == .couldNotConnect && unsent?.mayHaveReachedServer == false)
        let cut = await failure(url, post), redirected = await failure(url, post)
        #expect(cut?.code == .gotNothing && cut?.mayHaveReachedServer == true)
        #expect(redirected?.code == .couldNotConnect && redirected?.mayHaveReachedServer == true)
        // In time it had its turn and a connection; it never had those of another.
        let waiting = Task(executorPreference: OwnThreads.executor) { [post] in await failure(url, post) }
        gates.wait(1)
        waiting.cancel()
        #expect(await waiting.value?.mayHaveReachedServer == true)
        let early = Task { [post] in
            withUnsafeCurrentTask { $0?.cancel() }
            return await failure(url, post)
        }
        let never = await early.value
        #expect(never?.code == .cancelled && never?.mayHaveReachedServer == false && never?.isTimeout == false)
        // A stream that's refused each time was never acted on.
        let refusals = (0..<8).flatMap { [Step.readStream($0 * 2 + 1), .send(HTTP2Script.reset($0 * 2 + 1, 7))] }
        other.start(Array(repeating: [.readHead, .send(HTTP2Script.settings)] + refusals, count: 8))
        var prior = Self.prior
        (prior.request.kind, prior.request.body) = (.post, .bytes([1]))
        let refused = await failure(others, prior)
        #expect(refused?.code == .http2Stream, "\(String(describing: refused))")
        #expect(refused?.mayHaveReachedServer == false)
    }

    /// A time that's up before its turn came is a time all the same, and nothing went out.
    @Test func timeBeforeItsTurn() async throws {
        let gates = Gates(), server = try ScriptedServer(gates: gates)
        defer { gates.openAll() }
        server.start([[.readRequest, .open(1), .wait(2), .send(Self.answer("a"))]])
        var limits = AsyncClientLimits()
        limits.maximumCount = 1
        let client = AsyncClient(limits: limits), url = try Self.url(server.port)
        async let first = client.response(to: url)
        gates.wait(1)
        var options = client.defaults
        options.connection.transferTimeout = .milliseconds(1)
        let late = await Self.failure { [options] () throws(TransferError) in try await client.response(to: url, options) }
        #expect(late?.isTimeout == true && late?.mayHaveReachedServer == false)
        gates.open(2)
        #expect(try await first.text == "a")
    }
}
