import Bytes
import BytesQUICTestSupport
import BytesSockets
import Darwin
import SwurlCore
import Synchronization
import WebSocketDeflate

// What a connection costs in memory, and a message in instructions: `mise run footprint` runs every kind, each in a process of its own, and compares with
// `../footprint.tsv` and `../work.tsv`.
//
//   Footprint KIND COUNT PORT      connections of a kind to an echo server on that port: a line `kind state KB` for each state
//   Footprint serve                our loop's echo server: prints its port; "footprint N" as a text message has it answer with its KB for each of N
//   Footprint serve-http3          a server for WebTransport that echoes, likewise
//   Footprint work                 a server and its client in one loop, on one thread: a line `work SIZE INSTRUCTIONS` for a message there and back,
//                                  and one for a compressed message to 200 at once, for each of them
//
// The number is the process's physical footprint, what the system charges it for, less that after one connection, by connections.

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments, kind = arguments.dropFirst().first ?? ""
let count = arguments.count > 2 ? Int(arguments[2]) ?? 0 : 0, port = arguments.count > 3 ? arguments[3] : ""
let small = [UInt8](repeating: 0x61, count: 100), large = [UInt8](repeating: 0x61, count: 1 << 20)

func usage() -> rusage_info_v4 {
    var info = rusage_info_v4()
    withUnsafeMutablePointer(to: &info) {
        // Unsafe: the structure is passed as the versioned one the call takes. Safe: it's told which.
        _ = unsafe UnsafeMutableRawPointer($0).withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { unsafe proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    return info
}

func footprint() -> Int { Int(usage().ri_phys_footprint) }

// (One thread uses it.)
nonisolated(unsafe) var baseline = footprint()
/// A tenth of a KB each.
func each(_ count: Int) -> String {
    let tenths = max(0, footprint() - baseline) * 10 / 1024 / max(count, 1)
    return "\(tenths / 10).\(tenths % 10)"
}

func show(_ state: String) { print("\(kind)\t\(state)\t\(each(count))") }

/// What the program holds, not what `malloc` keeps of what was freed for whoever asks next.
func heldByteCount() -> Int {
    var statistics = malloc_statistics_t()
    // Unsafe: the call writes the structure. Safe: it's one of those.
    unsafe malloc_zone_statistics(nil, &statistics)
    return statistics.size_in_use
}

func check(_ isRight: Bool, _ what: String) {
    guard !isRight else { return }
    print("Footprint \(kind): \(what)")
    exit(2)
}

extension AsyncWebSocket {
    // (In a function within the program itself the compiler warns, wrongly, that nothing is awaited at the end.)
    func trip(_ message: [UInt8], _ times: Int = 1) async throws {
        async let sent: Void = { for _ in 0..<times { try await send(message.span.bytes, as: .binary) } }()
        for _ in 0..<times { try await check(receive() != nil, "the server closed a connection") }
        try await sent
    }
}

let webSocketOptions = {
    var options = WebSocketClientOptions()
    options.context = ConnectionContext()
    options.transfer.tls.verifies = false
    // (Each message begins anew, as a server of many would have it.)
    if kind.hasSuffix("-deflate") { options.compression = .withoutHistory }
    return options
}()

let webTransportOptions = {
    var options = WebTransportClientOptions()
    options.context = ConnectionContext()
    options.transfer.tls.verifies = false
    return options
}()

let isSecure = kind.hasSuffix("-tls")
let url = isSecure ? "wss://127.0.0.1:\(port)/websocket/echo" : "ws://127.0.0.1:\(port)/"
/// 1 MB: Firewalk, the server with TLS, takes 16 KB at a time.
let burst = isSecure ? (message: Array(large[..<16_000]), count: 65) : (message: large, count: 1)

struct Echo: WebSocketHandler {
    mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet) {
        guard message.kind == .text else {
            _ = sockets.send(message.bytes, as: message.kind, to: id)
            return
        }
        let words = String(decoding: [UInt8](copying: message.bytes), as: UTF8.self).split(separator: " ")
        if words[0] == "start" { baseline = footprint() }
        sockets.send(each(Int(words[1]) ?? 1).utf8Span.span.bytes, as: .text, to: id)
    }
}

struct Counter: WebSocketHandler {
    var count = 0
    mutating func didReceive(_: WebSocketMessage, from _: WebSocketID, _: inout WebSocketSet) { count += 1 }
}

/// The client's end sends one for each that comes back; the server's end is an ``Echo``.
struct Trips: WebSocketHandler {
    var client: WebSocketID?, unsent = 0, unreturned = 0

    mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet) {
        if id == client {
            unreturned -= 1
            guard unsent > 0 else { return }
            unsent -= 1
        }
        sockets.send(message.bytes, as: message.kind, to: id)
    }
}

/// What it costs a server to send all its peers a compressed message, for each: the peers' own work isn't counted.
func broadcast(to peerCount: Int) throws {
    var options = WebSocketLoopOptions(), clientOptions = WebSocketClientOptions()
    (options.compression, clientOptions.compression) = (.withoutHistory, .withoutHistory)
    var server = try WebSocketLoop(options), clients = try WebSocketLoop(), received = Counter()
    let address = try "ws://127.0.0.1:\(server.listen(on: .loopback(v6: false, port: 0)))/", mailbox = server.mailbox, offer = clientOptions
    for _ in 0..<peerCount {
        let handover = Handover()
        Task.detached {
            handover.make(address, offer)
            mailbox.stop()
        }
        server.run(&received)
        guard let client = handover.take() else { fatalError("no connection") }
        _ = clients.adopt(client)
    }
    // (As such messages are: 1 KB of JSON, a third of it once it's compressed.)
    let message = "[" + (0..<16).map { "{\"symbol\":\"S\($0 * 7_919 % 1_000)\",\"price\":\($0 * 104_729 % 100_000),\"size\":\($0 * 31 % 97),\"time\":\(1_700_000_000 + $0)}" }.joined(separator: ",") + "]"
    var rounds: [UInt64] = []
    for _ in 0..<101 {
        received.count = 0
        let before = usage().ri_instructions
        server.sockets.sendToAll(message)
        server.turn(until: Deadline(time: 1), &received)
        rounds.append((usage().ri_instructions - before) / UInt64(peerCount))
        while received.count < peerCount { clients.turn(&received) }
    }
    print("work\tbroadcast\t\(rounds.sorted()[rounds.count / 2])")
}

/// A client made by one thread for another, which looks once it's told.
final class Handover: Sendable {
    private let client = Mutex<WebSocketClient?>(nil)

    func make(_ url: String, _ options: WebSocketClientOptions = WebSocketClientOptions()) { client.withLock { $0 = try? WebSocketClient(url, options) } }
    func take() -> WebSocketClient? { client.withLock { $0.take() } }
}

final class Blocking {
    var client: WebSocketClient
    init() throws { client = try WebSocketClient(url, webSocketOptions) }

    func trip(_ message: [UInt8], _ count: Int = 1) throws {
        for _ in 0..<count { try client.send(message.span.bytes, as: .binary) }
        for _ in 0..<count { try check(client.receive { _ in }, "the server closed a connection") }
    }

    func ask(_ words: String) throws -> String {
        var answer = ""
        try client.send(words.utf8Span.span.bytes, as: .text)
        _ = try client.receive { answer = String(decoding: [UInt8](copying: $0.bytes), as: UTF8.self) }
        return answer
    }
}

final class Session {
    var client: WebTransportClient
    init() throws { client = try WebTransportClient.connect(to: "https://127.0.0.1:\(port)/", webTransportOptions) }

    /// A stream each way.
    func trip(_ message: [UInt8]) throws {
        var stream = try client.openStream()
        while stream == nil {
            _ = try client.next()
            stream = try client.openStream()
        }
        var sent = client.write(message.span.bytes, to: stream!, isLast: true), received = 0
        while !client.isOver(stream!) {
            switch try client.next() {
            case .readable: while case let taken = client.read(from: stream!, { $0.byteCount }), taken > 0 { received += taken }
            case .writable: sent += client.write(message.span.bytes.extracting(droppingFirst: sent), to: stream!, isLast: true)
            default: break
            }
        }
        check(received == message.count, "\(received) bytes of \(message.count) came back")
    }
}

switch kind {
case "serve":
    var options = WebSocketLoopOptions()
    options.compression = .withoutHistory
    var loop = try WebSocketLoop(options), echo = Echo()
    try print(loop.listen(on: .loopback(v6: false, port: 0)))
    loop.run(&echo)

case "work":
    var loop = try WebSocketLoop(), trips = Trips()
    let address = try "ws://127.0.0.1:\(loop.listen(on: .loopback(v6: false, port: 0)))/", mailbox = loop.mailbox, handover = Handover()
    Task.detached {
        handover.make(address)
        mailbox.stop()
    }
    loop.run(&trips)
    guard let client = handover.take() else { fatalError("no connection") }
    trips.client = loop.adopt(client)
    for (name, size, tripCount) in [("16 B", 16, 400_000), ("1 KB", 1 << 10, 200_000)] {
        let message = [UInt8](repeating: 0x61, count: size)
        // The one in the middle of several: a few percent more or less are the kernel's, by how many messages it takes at once.
        var rounds: [UInt64] = []
        for _ in 0..<15 {
            (trips.unsent, trips.unreturned) = (tripCount - 64, tripCount)
            let before = usage().ri_instructions
            for _ in 0..<64 { loop.sockets.send(message.span.bytes, as: .binary, to: trips.client!) }
            while trips.unreturned > 0 { loop.turn(&trips) }
            rounds.append((usage().ri_instructions - before) / UInt64(tripCount))
            check(loop.sockets.count == 2, "a connection ended")
        }
        print("work\t\(name)\t\(rounds.sorted()[rounds.count / 2])")
    }
    try broadcast(to: 200)

case "serve-http3":
    typealias Step = ScriptedQUICServer.Step
    var options = ScriptedQUICServer.Options()
    (options.takesDatagrams, options.unidirectionalStreamCount, options.streamCount) = (true, 100, 100)
    // SETTINGS (extended CONNECT, datagrams, WebTransport), and 200 for the session; a stream's header isn't echoed.
    let settings: [UInt8] = [0, 4, 9, 8, 1, 0x33, 1, 0xA0, 0xB8, 0x93, 0x3B, 1]
    let script: [Step] = [.send(settings, on: 3, isFinal: false), .waitForRequest, .send([1, 3, 0, 0, 0xD9], on: 0, isFinal: false), .echo(skipping: 3)]
    // (One for each connection.)
    let server = try ScriptedQUICServer([[Step]](repeating: script, count: 2_000), options: options)
    print(server.port)
    while true { pause() }

case "loop-server", "loop-server-deflate":
    // (Its server's footprint, not its own.)
    let control = try Blocking()
    _ = try control.ask("start 1")
    var all: [Blocking] = []
    for _ in 0..<count { try all.append(Blocking()) }
    for client in all { try client.trip(small) }
    try print("\(kind)\tidle\t\(control.ask("footprint \(count)"))")
    for client in all { try client.trip(large) }
    for client in all { try client.trip(small) }
    try print("\(kind)\tafter 1 MB\t\(control.ask("footprint \(count)"))")

case "loop", "loop-tls":
    let first = try Blocking()
    try first.trip(small)
    baseline = footprint()
    var loop = try WebSocketLoop(), handler = Counter(), ids: [WebSocketID] = []
    for _ in 0..<count { try ids.append(loop.adopt(WebSocketClient(url, webSocketOptions))) }
    func round(_ message: [UInt8], _ times: Int = 1) {
        for id in ids {
            handler.count = 0
            for _ in 0..<times { loop.sockets.send(message.span.bytes, as: .binary, to: id) }
            while handler.count < times { _ = loop.turn(&handler) }
        }
    }
    round(small)
    show("idle")
    round(burst.message, burst.count)
    round(small)
    show("after 1 MB")

case "blocking", "blocking-tls":
    let first = try Blocking()
    try first.trip(small)
    baseline = footprint()
    var all: [Blocking] = []
    for _ in 0..<count { try all.append(Blocking()) }
    for client in all { try client.trip(small) }
    show("idle")
    for client in all { try client.trip(burst.message, burst.count) }
    for client in all { try client.trip(small) }
    show("after 1 MB")

case "tasks", "tasks-tls":
    let first = try await AsyncWebSocket.connect(to: url, webSocketOptions)
    try await first.trip(small)
    baseline = footprint()
    let held = heldByteCount()
    var all: [AsyncWebSocket] = []
    for _ in 0..<count { try await all.append(AsyncWebSocket.connect(to: url, webSocketOptions)) }
    for socket in all { try await socket.trip(small) }
    show("idle")
    func showHeld(_ state: String) async throws {
        // (Five seconds of silence, and one for the thread that looks.)
        try await Task.sleep(for: .seconds(6))
        print("\(kind)\t\(state)\t\((Double(heldByteCount() - held) / Double(count) / 1024 * 10).rounded() / 10)")
    }
    try await showHeld("held at rest")
    // (Not the footprint: it depends on how many have rested while the others were still at it.)
    for socket in all { try await socket.trip(burst.message, burst.count) }
    for socket in all { try await socket.trip(small) }
    try await showHeld("held after 1 MB")

case "webtransport":
    let first = try Session()
    try first.trip(small)
    baseline = footprint()
    var all: [Session] = []
    for _ in 0..<count { try all.append(Session()) }
    for session in all { try session.trip(small) }
    show("idle")
    for session in all.prefix(count / 10) { try session.trip(Array(large[..<(256 << 10)])) }
    for session in all { try session.trip(small) }
    show("a tenth after 256 KB")

default: check(false, "no such kind")
}
exit(0)
