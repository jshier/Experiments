@unsafe @preconcurrency import Benchmark
import BytesBenchmarking
import Dispatch

/// What a setup makes for the runs after it.
final class Lazy<Value>: @unchecked Sendable {
    private var stored: Value?
    var value: Value { stored! }
    func set(_ value: Value) { stored = value }
}

/// `width` clients on as many threads, each making its share of the exchange's requests; the sum of the bodies' sizes.
func runAtOnce(_ clients: [any BlockingClient], _ exchange: Exchange) {
    // Each client is used by one thread.
    nonisolated(unsafe) let clients = clients
    DispatchQueue.concurrentPerform(iterations: exchange.width) { index in
        for _ in 0..<exchange.count / exchange.width { blackHole(clients[index].run()) }
    }
}

func register(_ name: String, _ type: any BlockingClient.Type, _ exchange: Exchange, _ configuration: Benchmark.Configuration) {
    let clients = Lazy<[any BlockingClient]>()
    Benchmark("\(exchange.fullName): \(name)", configuration: configuration) { benchmark in
        if exchange.width == 1 {
            let client = clients.value[0]
            for _ in benchmark.scaledIterations { for _ in 0..<exchange.count { blackHole(client.run()) } }
        } else {
            for _ in benchmark.scaledIterations { runAtOnce(clients.value, exchange) }
        }
    } setup: {
        clients.set((0..<exchange.width).map { _ in type.init(exchange)! })
        for client in clients.value {
            let size = client.run()
            precondition(size == exchange.expected && client.isAsked(exchange), "\(name), \(exchange.fullName): \(size) bytes, or not by its protocol")
        }
    } teardown: {
        precondition(clients.value[0].run() == exchange.expected)
    }
}

func register(_ name: String, _ type: any Batch.Type, _ exchange: Exchange, _ configuration: Benchmark.Configuration) {
    let batch = Lazy<any Batch>()
    Benchmark("\(exchange.fullName): \(name)", configuration: configuration) { benchmark in
        for _ in benchmark.scaledIterations { blackHole(batch.value.run(exchange.count)) }
    } setup: {
        batch.set(type.init(exchange)!)
        let size = batch.value.run(exchange.width)
        precondition(size == exchange.expected * exchange.width && batch.value.isAsked(exchange), "\(name), \(exchange.fullName): \(size) bytes, or not by its protocol")
    } teardown: {
        precondition(batch.value.run(exchange.count) == exchange.expected * exchange.count)
    }
}

func register(_ name: String, _ type: any AsyncClient.Type, _ exchange: Exchange, _ configuration: Benchmark.Configuration) {
    let made = Lazy<any AsyncClient>()
    Benchmark("\(exchange.fullName): \(name)", configuration: configuration) { benchmark in
        let client = made.value
        if exchange.width == 1 {
            for _ in benchmark.scaledIterations { for _ in 0..<exchange.count { await blackHole(client.run()) } }
        } else {
            for _ in benchmark.scaledIterations {
                await withDiscardingTaskGroup { group in
                    for _ in 0..<exchange.width {
                        group.addTask { for _ in 0..<exchange.count / exchange.width { await blackHole(client.run()) } }
                    }
                }
            }
        }
    } setup: {
        let client = type.init(exchange)
        made.set(client)
        let size = await client.run()
        // (URLSession may need a request or two to find HTTP/3.)
        var isAsked = false
        for _ in 0..<5 where !isAsked { isAsked = await client.isAsked(exchange) }
        precondition(size == exchange.expected && isAsked, "\(name), \(exchange.fullName): \(size) bytes, or not by its protocol")
    } teardown: {
        let size = await made.value.run()
        precondition(size == exchange.expected)
    }
}

/// (Threads only where there's more than one request at a time.)
private let rustClients: [(String, RustClient.Type)] = [
    ("hyper", RustClient.self), ("hyper (threads)", HyperThreads.self), ("reqwest", Reqwest.self), ("reqwest (threads)", ReqwestThreads.self),
    ("ureq", Ureq.self), ("h3", H3.self), ("h3 (threads)", H3Threads.self),
]

let benchmarks: @Sendable () -> Void = {
    for exchange in Exchange.all {
        let configuration = Benchmark.Configuration(
            metrics: [.wallClock, .cpuTotal, .instructions, .cycles], warmupIterations: 1, maxDuration: .seconds(1),
            maxIterations: exchange.count == 100 ? 5 : 20
        )
        if exchange.width > 1 {
            register("swurl (parallel)", SwurlBatch.self, exchange, configuration)
            if exchange.transport != .http3 { register("libcurl (multi)", CurlBatch.self, exchange, configuration) }
            register("libcurl (brew, multi)", BrewCurlBatch.self, exchange, configuration)
        }
        register("swurl", Swurl.self, exchange, configuration)
        if exchange.transport != .http3 { register("libcurl", Curl.self, exchange, configuration) }
        register("libcurl (brew)", BrewCurl.self, exchange, configuration)
        for (name, type) in rustClients where type.canDo(exchange) && (exchange.width > 1 || !type.hasThreads) {
            if exchange.width > 1 {
                register(name, type as any Batch.Type, exchange, configuration)
            } else {
                register(name, type as any BlockingClient.Type, exchange, configuration)
            }
        }
        // (These two keep their connections; ending the client to close one is more than a request's work.)
        if exchange.isFresh { continue }
        register("swurl (tasks)", SwurlTasks.self, exchange, configuration)
        register("URLSession", Session.self, exchange, configuration)
        if exchange.transport != .http3 {
            register("AsyncHTTPClient", NIOClient.self, exchange, configuration)
            register("AsyncHTTPClient (POSIX)", NIOPosixClient.self, exchange, configuration)
        }
    }
    BenchmarkLimit.enforce()
}
