@unsafe @preconcurrency import Benchmark
import Bytes
import BytesBenchmarking
import HTTPBytes
import SwurlCore
import SwurlRequester

/// What the benchmarks share, each made the first time a setup asks for it.
enum Fixtures {
    static let megabytes = 100
    static let large = "/bytes/\(megabytes << 20)", chunked = "/chunked/\(megabytes << 20)"
    static let server = Server(["/small", large, chunked])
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
        metrics: [.wallClock, .instructions, .cycles, .mallocCountTotal, .syscalls, .throughput],
        warmupIterations: 1, maxDuration: .seconds(2), maxIterations: 20
    )

    // MARK: The engine alone

    let engine = Benchmark.Configuration(
        metrics: [.mallocCountTotal, .instructions, .syscalls], warmupIterations: 1, scalingFactor: .kilo, maxDuration: .seconds(1), maxIterations: 100,
        // (Instructions vary by a hundredth of a percent from run to run.)
        thresholds: [.mallocCountTotal: .init(absolute: [.p90: 0]), .syscalls: .init(absolute: [.p90: 0]), .instructions: .init(relative: [.p90: 1])]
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
            requester.make { Requester(Fixtures.url(path)) }
            precondition(requester.value.run() == count)
        }
    }

    // By tasks, on the client's own thread, with the options of who gives none: what those and a response are made of, and nothing to wake anybody. (Of the six system calls two are the
    // server's: the client waits, receives, looks whether the connection is still good, and sends.)
    let tasks = Lazy<AsyncClient>(), small = Lazy<HTTPURL>()
    Benchmark("Allocations:GET_small_tasks", configuration: .init(
        metrics: [.mallocCountTotal, .syscalls], warmupIterations: 1, scalingFactor: .kilo, maxDuration: .seconds(1), maxIterations: 20,
        // (Some few are the loop's own, now and then.)
        thresholds: [.mallocCountTotal: .init(relative: [.p90: 1]), .syscalls: .init(relative: [.p90: 1])]
    )) { benchmark in
        await withTaskExecutorPreference(tasks.value.executor) { for _ in benchmark.scaledIterations { await blackHole(try? tasks.value.response(to: small.value)) } }
    } setup: {
        tasks.make { AsyncClient() }
        small.make { try! HTTPURL(parsing: Array(Fixtures.url("/small").utf8).span.bytes) }
        let response = try? await tasks.value.response(to: small.value)
        precondition(response?.body.count == 13)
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
        options.userAgent = Array("swurl/1.0.0".utf8)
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
