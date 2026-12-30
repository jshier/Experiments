import Bytes
import Darwin
import Foundation
import HTTPBytes
import SwurlCore
import Synchronization

// What an app that asks one server for small things gets from `AsyncClient`, by protocol, number of connections, and use of sockets: `../../../choices`.
//
//   ClientChoices ROOT.pem PORT PORT-HTTP1 SCENARIO CHOICE [COUNT]
//
// PORT speaks HTTP/1.1, HTTP/2, and HTTP/3 with TLS, PORT-HTTP1 only the first. A CHOICE is `h1x8` (HTTP/1.1 on at most 8 connections), `h2`, `h2x2`, or `h3`, `h3-handedOn`,
// `h3-sharedPerServer`, `h3-sharedByAll`; `any` (HTTP/3 if it answers, else HTTP/2); `urlsession-h2`, `urlsession-h3`; `+early` after it sends early data, `+api` begins with `TransferOptions.api`,
// `+256k` has a `bodyBufferSize` of so many KB (what else follows a `+` is for whoever chooses the server). A SCENARIO:
//
//   steady    one request after the other, on a connection that's there
//   screen    20 at once, again and again, on connections that are there
//   first     a client that knows nothing of the server: until its first response
//   launch    the same, until 20 are there
//   again     a client that has the TLS sessions of one before it: until its first response
//   relaunch  the same, until 20 are there
//   many      100 at a time, without a pause
//   beside    one request after the other, while 100 MB come by the same client
//   download  the first 10 MB of a body, on a connection that's there
//   megabyte  a body of 1 MB, and of 300 KB after it, in turn, on a connection that's there: how long that of 1 MB took
//   third     the same: how long that of 300 KB took
//   silent    a request on a connection that was good, and has died without a word, as when a phone changes networks: until its response, or 20 s
//
// Prints: scenario, choice, samples, the median and the 95th of 100 in µs, then for each request CPU in µs, thousands of instructions, and context
// switches; and in `beside` and `download` the Mbit/s that the large body came with, else a dash.

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments
guard arguments.count >= 6 else {
    print("usage: ClientChoices ROOT.pem PORT PORT-HTTP1 SCENARIO CHOICE [COUNT]")
    exit(2)
}

let root = Array(arguments[1].utf8), scenario = arguments[4], choice = arguments[5]
let parts = choice.split(separator: "+"), name = parts[0], sendsEarly = parts.contains("early")
/// How long a request may take where connections go silent, in seconds.
let silentTimeout = 20.0
let isHTTP1 = name.hasPrefix("h1"), isHTTP3 = name.hasPrefix("h3")

func url(_ path: String) -> HTTPURL { try! HTTPURL(parsing: Array("https://127.0.0.1:\(arguments[isHTTP1 ? 3 : 2])/\(path)".utf8).span.bytes) }
let small = url("api"), large = url("100m.txt")

let options = {
    var options = parts.contains("api") ? .api(http3: isHTTP3 || name == "any") : TransferOptions()
    options.request.userAgent = Array("bench".utf8)
    options.wantsHeadText = false
    options.tls.rootFiles = [root]
    options.tls.offersHTTP2 = !isHTTP1
    options.sendsEarlyData = sendsEarly
    if scenario == "silent" { options.connection.transferTimeout = .seconds(silentTimeout) }
    if isHTTP3 { options.http3 = .only } else if name == "any" { options.http3 = .preferred }
    options.connection.datagramSockets = switch name {
    case "h3-handedOn": .handedOn
    case "h3-sharedPerServer": .sharedPerServer
    case "h3-sharedByAll": .sharedByAll
    default: .own
    }
    return options
}()

func client(_ context: ConnectionContext = ConnectionContext()) -> any Asker {
    if name.hasPrefix("urlsession") {
        return Theirs("https://127.0.0.1:\(arguments[2])/api", root: arguments[1], isHTTP3: name.hasSuffix("h3"), timeout: silentTimeout)
    }
    var limits = AsyncClientLimits()
    if let count = parts.dropFirst().lazy.compactMap({ $0.hasSuffix("k") ? Int($0.dropLast()) : nil }).first { limits.bodyBufferSize = count << 10 }
    if let x = name.firstIndex(of: "x") { limits.maximumConnectionsPerHost = Int(name[name.index(after: x)...])! }
    return Ours(client: AsyncClient(context: context, limits: limits), url: small, options: options, version: isHTTP1 ? .http1_1 : isHTTP3 ? .http3 : name == "any" ? nil : .http2)
}

func ask(_ client: any Asker) async {
    let isAnswered = await client.ask()
    precondition(isAnswered, "no answer")
}

func ask(_ client: any Asker, times count: Int) async {
    await withDiscardingTaskGroup { group in for _ in 0..<count { group.addTask { await ask(client) } } }
}

func usage() -> rusage_info_v4 {
    var info = rusage_info_v4()
    withUnsafeMutablePointer(to: &info) {
        // Unsafe: the structure is passed as the versioned one the call takes. Safe: it's told which.
        _ = unsafe UnsafeMutableRawPointer($0).withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { unsafe proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    return info
}

func switches() -> Int {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return usage.ru_nvcsw + usage.ru_nivcsw
}

let tick = {
    var info = mach_timebase_info()
    mach_timebase_info(&info)
    return Double(info.numer) / Double(info.denom) / 1000
}()

/// What was measured. (Not of the main actor: a task of its would wait for the main thread each time.)
struct Meter {
    var times: [Double] = [], requestCount = 0
    var before = (usage: usage(), switches: switches())

    /// Has what follows be measured.
    mutating func begin() { before = (usage(), switches()) }

    /// Times `body`, which makes `count` requests.
    mutating func measure(_ count: Int = 1, _ body: () async -> Void) async {
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        await body()
        times.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1000)
        requestCount += count
    }
}

func wanted(_ standard: Int) -> Int { arguments.count > 6 ? Int(arguments[6])! : standard }

/// How much of large bodies has come.
let downloaded = Atomic(0)

/// Reads a large body until `byteCount` of it are there.
@concurrent func download(_ client: any Asker, first byteCount: Int = .max) async {
    var buffer = ByteBuffer(capacity: 0), count = 0
    guard let response = try? await (client as! Ours).client.open(large, options) else { return }
    while count < byteCount, await (try? response.body.read(into: &buffer)) == true {
        count += buffer.unread.byteCount
        downloaded.add(buffer.unread.byteCount, ordering: .relaxed)
    }
}

/// Leaves what connections need after a request: tickets that come with it, and their closing.
func settle() { usleep(3000) }

@concurrent func run() async {
    var meter = Meter(), rate: Double?
    switch scenario {
    case "steady":
        let client = client()
        for _ in 0..<20 { await ask(client) }
        meter.begin()
        for _ in 0..<wanted(2000) { await meter.measure { await ask(client) } }
    case "screen":
        let client = client()
        for _ in 0..<3 { await ask(client, times: 20) }
        meter.begin()
        for _ in 0..<wanted(200) { await meter.measure(20) { await ask(client, times: 20) } }
    case "first", "launch":
        let count = scenario == "first" ? 1 : 20
        meter.begin()
        for _ in 0..<wanted(50) {
            let client = client()
            await meter.measure(count) { await ask(client, times: count) }
            settle()
        }
    case "again", "relaunch":
        let count = scenario == "again" ? 1 : 20, context = ConnectionContext()
        for _ in 0..<2 {
            await ask(client(context))
            settle()
        }
        meter.begin()
        for _ in 0..<wanted(50) {
            let client = client(context)
            await meter.measure(count) { await ask(client, times: count) }
            settle()
        }
    case "many":
        let client = client(), count = wanted(200)
        await ask(client, times: 100)
        meter.begin()
        await meter.measure(100 * count) {
            await withDiscardingTaskGroup { group in for _ in 0..<100 { group.addTask { for _ in 0..<count { await ask(client) } } } }
        }
        meter.times[0] /= Double(meter.requestCount)
    case "silent":
        // (The relay in front of the server has what connections there are fall silent.)
        let relay = pid_t(ProcessInfo.processInfo.environment["RELAY"] ?? "")!
        meter.begin()
        for _ in 0..<wanted(5) {
            let client = client()
            for _ in 0..<3 { await ask(client) }
            kill(relay, SIGUSR1)
            // (It has to hear of that before the request comes.)
            settle()
            await meter.measure { _ = await client.ask() }
        }
    case "beside":
        let client = client()
        for _ in 0..<20 { await ask(client) }
        let download = Task { while !Task.isCancelled { await download(client) } }
        // (By then it's nearly as fast as it gets, and what waits on its way does.)
        while downloaded.load(ordering: .relaxed) < 3 << 20 { try? await Task.sleep(for: .milliseconds(10)) }
        meter.begin()
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), count = downloaded.load(ordering: .relaxed)
        for _ in 0..<wanted(300) { await meter.measure { await ask(client) } }
        rate = Double(downloaded.load(ordering: .relaxed) - count) * 8000 / Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start)
        download.cancel()
    case "megabyte", "third":
        let client = client()
        for _ in 0..<3 { await ask(client) }
        meter.begin()
        for _ in 0..<wanted(20) {
            for (name, path) in [("megabyte", "1024k"), ("third", "300k")] {
                func ask() async {
                    let body = try? await (client as! Ours).client.response(to: url(path), options).body
                    precondition(body.map { $0.count > 300_000 } == true, "a body that's cut")
                }
                if name == scenario { await meter.measure { await ask() } } else { await ask() }
            }
        }
    case "download":
        let client = client(), byteCount = 10_000_000
        for _ in 0..<wanted(20) {
            // (It comes after what was still on its way of the one before.)
            for _ in 0..<3 { await ask(client) }
            await meter.measure { await download(client, first: byteCount) }
        }
        rate = Double(byteCount) * 8 / meter.times.sorted()[meter.times.count / 2]
    default:
        print("no scenario \(scenario)")
        exit(2)
    }

    let after = (usage: usage(), switches: switches())
    let (times, requestCount, before) = (meter.times.sorted(), meter.requestCount, meter.before)
    func each(_ value: Double) -> String { String((value / Double(requestCount) * 10).rounded() / 10) }
    let cpu = Double(after.usage.ri_user_time + after.usage.ri_system_time - before.usage.ri_user_time - before.usage.ri_system_time) * tick
    print([scenario, choice, String(times.count), String(Int(times[times.count / 2].rounded())), String(Int(times[min(times.count * 95 / 100, times.count - 1)].rounded())),
           each(cpu), each(Double(after.usage.ri_instructions - before.usage.ri_instructions) / 1000), each(Double(after.switches - before.switches)),
           rate.map { String(($0 * 10).rounded() / 10) } ?? "-"].joined(separator: "\t"))
}

await run()
