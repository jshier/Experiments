@unsafe @preconcurrency import Benchmark
import Bytes
import BytesBenchmarking
import CCurl
import Foundation
import HTTPBytes
import SwurlCore

/// Counts a response's body.
struct Counter: ~Copyable, ResponseHandler, TransferObserver {
    var byteCount = 0
    mutating func receiveField(_: HTTPFieldView) {}
    mutating func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .deliver }
    mutating func receiveBody(_ bytes: RawSpan) throws(TransferError) { byteCount &+= bytes.byteCount }
    mutating func receiveTrailer(_: HTTPFieldView) throws(TransferError) {}
    mutating func flush() throws(TransferError) {}
}

/// A client and the request it repeats.
final class Requester {
    var client = Client()
    let url: HTTPURL
    var options = TransferOptions()

    init(_ path: String, post body: [UInt8]? = nil) {
        url = try! HTTPURL(parsing: Array("http://127.0.0.1:\(Fixtures.server.port)\(path)".utf8).span.bytes)
        options.request.userAgent = Array("bench".utf8)
        if let body {
            options.request.kind = .post
            options.request.body = .bytes(body)
        }
    }

    func run() -> Int {
        var counter = Counter(), info = TransferInfo()
        try! client.perform(url, options, handler: &counter, info: &info)
        return counter.byteCount
    }
}

/// What the benchmarks share, each made the first time a setup asks for it.
enum Fixtures {
    static let megabytes = 100
    static let large = "/bytes/\(megabytes << 20)", chunked = "/chunked/\(megabytes << 20)"
    static let server = Server(["/small", large, chunked])
    static let upload = [UInt8](repeating: 0x61, count: megabytes << 20)
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    static func url(_ path: String) -> String { "http://127.0.0.1:\(server.port)\(path)" }

    /// Real responses' shape: 12 fields, 460 bytes, then a short body.
    static let response = Array("""
    HTTP/1.1 200 OK\r
    Date: Wed, 23 Dec 2026 06:00:00 GMT\r
    Content-Type: text/html; charset=utf-8\r
    Content-Length: 13\r
    Connection: keep-alive\r
    Cache-Control: private, max-age=0, must-revalidate\r
    ETag: W/"5f1b-18c9a4d2f00"\r
    Vary: Accept-Encoding\r
    X-Request-Id: 7f3c2a90-5b1e-4f0e-9d7a-2b8c1f6e4d53\r
    Strict-Transport-Security: max-age=31536000; includeSubDomains\r
    X-Content-Type-Options: nosniff\r
    Server: nginx\r
    Set-Cookie: session=abcdef0123456789; Path=/; HttpOnly\r
    \r
    hello, world!
    """.utf8)
}

/// What a setup makes for the runs after it.
final class Lazy<Value>: @unchecked Sendable {
    private var stored: Value?
    var value: Value { stored! }
    func make(_ body: () -> Value) { if stored == nil { stored = body() } }
}

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = .init(
        metrics: [.wallClock, .instructions, .mallocCountTotal, .syscalls, .throughput],
        warmupIterations: 1, maxDuration: .seconds(2), maxIterations: 20
    )

    // MARK: One connection, small responses

    let small: [(String, @Sendable () -> () -> Int)] = [
        ("swurl", { let requester = Requester("/small"); return { requester.run() } }),
        ("libcurl", { let handle = ccurl_make()!, url = Fixtures.url("/small"); return { ccurl_get(handle, url, 0, nil, 0) } }),
    ]
    for (name, make) in small {
        let request = Lazy<() -> Int>()
        Benchmark("GET small ×1000: \(name)", configuration: .init(scalingFactor: .kilo)) { benchmark in
            for _ in benchmark.scaledIterations { blackHole(request.value()) }
        } setup: {
            request.make(make)
            precondition(request.value() == 13)
        }
    }
    Benchmark("GET small ×1000: URLSession", configuration: .init(scalingFactor: .kilo, maxIterations: 5)) { benchmark in
        let session = Fixtures.session, url = URL(string: Fixtures.url("/small"))!
        for _ in benchmark.scaledIterations { await blackHole(try! session.data(from: url)) }
    }

    // MARK: Large bodies

    for (what, path) in [("GET 100 MB", Fixtures.large), ("GET 100 MB chunked", Fixtures.chunked)] {
        let requester = Lazy<Requester>(), handle = Lazy<OpaquePointer>()
        Benchmark("\(what): swurl") { benchmark in
            for _ in benchmark.scaledIterations { blackHole(requester.value.run()) }
        } setup: {
            requester.make { Requester(path) }
            precondition(requester.value.run() == Fixtures.megabytes << 20)
        }
        Benchmark("\(what): libcurl") { benchmark in
            for _ in benchmark.scaledIterations { blackHole(ccurl_get(handle.value, Fixtures.url(path), 0, nil, 0)) }
        } setup: {
            handle.make { ccurl_make() }
            precondition(ccurl_get(handle.value, Fixtures.url(path), 0, nil, 0) == Fixtures.megabytes << 20)
        }
        Benchmark("\(what): URLSession", configuration: .init(maxIterations: 5)) { benchmark in
            for _ in benchmark.scaledIterations { await blackHole(try! Fixtures.session.data(from: URL(string: Fixtures.url(path))!)) }
        }
    }

    do {
        let requester = Lazy<Requester>(), handle = Lazy<OpaquePointer>()
        Benchmark("POST 100 MB: swurl") { benchmark in
            for _ in benchmark.scaledIterations { blackHole(requester.value.run()) }
        } setup: {
            requester.make { Requester("/post", post: Fixtures.upload) }
            precondition(requester.value.run() == 13)
        }
        Benchmark("POST 100 MB: libcurl") { benchmark in
            for _ in benchmark.scaledIterations {
                Fixtures.upload.withUnsafeBytes { blackHole(ccurl_get(handle.value, Fixtures.url("/post"), 0, $0.baseAddress, $0.count)) }
            }
        } setup: {
            handle.make { ccurl_make() }
        }
    }

    // MARK: The engine alone

    let engine = Benchmark.Configuration(
        metrics: [.mallocCountTotal, .instructions, .syscalls], warmupIterations: 1, scalingFactor: .kilo, maxDuration: .seconds(1), maxIterations: 100,
        thresholds: [.mallocCountTotal: .init(absolute: [.p90: 0]), .syscalls: .init(absolute: [.p90: 0])]
    )
    let exchange = Lazy<EngineExchange>()
    Benchmark("Allocations:Response", configuration: engine) { benchmark in
        for _ in benchmark.scaledIterations { exchange.value.readResponse() }
    } setup: {
        exchange.make { EngineExchange() }
        exchange.value.readResponse()
    }
    Benchmark("Allocations:Request_head", configuration: engine) { benchmark in
        for _ in benchmark.scaledIterations { exchange.value.writeHead() }
    } setup: {
        exchange.make { EngineExchange() }
        exchange.value.writeHead()
    }

    // Whole requests on a kept connection. (Only mallocs are gated: the server's work, in this process, is in every
    // other count.)
    for (name, path, count, factor) in [
        ("GET_small", "/small", 13, BenchmarkScalingFactor.kilo), ("GET_100_MB", Fixtures.large, Fixtures.megabytes << 20, .one),
        ("GET_100_MB_chunked", Fixtures.chunked, Fixtures.megabytes << 20, .one),
    ] {
        let requester = Lazy<Requester>()
        Benchmark("Allocations:\(name)", configuration: .init(
            metrics: [.mallocCountTotal], warmupIterations: 1, scalingFactor: factor, maxDuration: .seconds(1), maxIterations: 20,
            thresholds: [.mallocCountTotal: .init(absolute: [.p90: 0])]
        )) { benchmark in
            for _ in benchmark.scaledIterations { blackHole(requester.value.run()) }
        } setup: {
            requester.make { Requester(path) }
            precondition(requester.value.run() == count)
        }
    }

    BenchmarkLimit.enforce()
}

/// A request's head written, and a response read, in memory.
final class EngineExchange {
    var reader = ResponseReader(), buffer = ByteBuffer(capacity: 16 << 10), counter = Counter(), info = TransferInfo()
    var head: [UInt8] = []
    let writer: RequestHeadWriter
    let url = try! HTTPURL(parsing: Array("http://example.com/a/path/to/something?with=a&query=1".utf8).span.bytes)

    init() {
        var options = RequestOptions()
        options.userAgent = Array("swurl/0.1.0".utf8)
        options.headers = [CustomHeader(Array("X-Custom: value".utf8))!, CustomHeader(Array("Accept: application/json".utf8))!]
        writer = RequestHeadWriter(options: options, kind: .get, body: .none)
    }

    func readResponse() {
        info.headerByteCount = 0
        reader.reset(.init())
        buffer.append(copying: Fixtures.response.span.bytes)
        try! reader.process(&buffer, handler: &counter, info: &info)
        precondition(reader.isDone)
    }

    func writeHead() { _ = writer.write(url, to: &head) }
}
