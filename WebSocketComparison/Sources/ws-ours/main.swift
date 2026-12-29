import Bytes
import BytesSockets
import Darwin
import SwurlCore
import WebSocket
import WebSocketDeflate

// This repository's WebSockets:
//   ws-ours memory                                       HTTPBytes' connection without I/O
//   ws-ours echo PORT                                    swurl's loop as a server
//   ws-ours client PORT SIZE IN-FLIGHT CONNECTIONS [CA]  its blocking client; with more than one connection, the loop
//   ws-ours loop PORT SIZE IN-FLIGHT CONNECTIONS [CA]    the loop, for one too
//   ws-ours cases URL AGENT [SOCKET [FIRST [LAST]]]      the client in Autobahn's fuzzing server's cases, compression offered
//   ws-ours judged ADDRESS PORT                          the echo server for its fuzzing client, compression accepted

let arguments = CommandLine.arguments
func number(_ index: Int) -> Int { arguments.count > index ? Int(arguments[index])! : 0 }

struct Echo: WebSocketHandler {
    mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet) { sockets.send(message.bytes, as: message.kind, to: id) }
}

/// Sends one for each that comes.
struct Exchange: WebSocketHandler {
    let payload: [UInt8]
    mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet) {
        precondition(message.bytes.byteCount == payload.count)
        sockets.send(payload.span.bytes, as: .binary, to: id)
    }

    mutating func didClose(_: WebSocketID, _ end: WebSocketEnd, _: inout WebSocketSet) { fatalError("closed: \(end)") }
}

func connect(_ port: Int, _ authority: String?) throws -> WebSocketClient {
    var options = WebSocketClientOptions()
    options.context = ConnectionContext()
    options.socket.maximumMessageByteCount = 64 << 20
    if let authority {
        options.transfer.tls.rootFiles = [Array(authority.utf8)]
        return try WebSocketClient("wss://localhost:\(port)/", options)
    }
    return try WebSocketClient("ws://127.0.0.1:\(port)/", options)
}

switch arguments.count > 1 ? arguments[1] : "" {
case "memory": inMemory()
case "echo", "judged":
    let isJudged = arguments[1] == "judged"
    var options = WebSocketLoopOptions()
    options.socket.maximumMessageByteCount = 64 << 20
    if isJudged { options.compression = PerMessageDeflate() }
    var loop = try WebSocketLoop(options), echo = Echo()
    try loop.listen(on: isJudged ? SocketAddress(numeric: Array(arguments[2].utf8), port: UInt16(number(3)))! : .loopback(v6: false, port: UInt16(number(2))))
    print("ready")
    fflush(stdout)
    loop.run(&echo)
case "client" where number(5) == 1:
    let payload = [UInt8](repeating: 0x61, count: number(3)), inFlight = number(4)
    var socket = try connect(number(2), arguments.count > 6 ? arguments[6] : nil)
    for _ in 0..<inFlight { try socket.send(payload.span.bytes, as: .binary, flushes: false) }
    while try socket.receive({ precondition($0.bytes.byteCount == payload.count) }) { try socket.send(payload.span.bytes, as: .binary, flushes: inFlight == 1) }
case "client", "loop":
    let payload = [UInt8](repeating: 0x61, count: number(3))
    var options = WebSocketLoopOptions()
    options.socket.maximumMessageByteCount = 64 << 20
    var loop = try WebSocketLoop(options), exchange = Exchange(payload: payload), ids: [WebSocketID] = []
    for _ in 0..<number(5) { try ids.append(loop.adopt(connect(number(2), arguments.count > 6 ? arguments[6] : nil))) }
    for id in ids {
        for _ in 0..<number(4) { loop.sockets.send(payload.span.bytes, as: .binary, to: id) }
    }
    loop.run(&exchange)
case "cases": try cases(arguments[2], agent: arguments[3], socket: arguments.count > 4 ? arguments[4] : nil, first: max(number(5), 1), last: number(6))
default:
    print("see main.swift for the arguments")
    exit(2)
}

/// Has the fuzzing server put this client through all its cases, and write its report.
func cases(_ url: String, agent: String, socket path: String?, first: Int, last: Int) throws {
    var options = WebSocketClientOptions()
    options.context = ConnectionContext()
    if let path { options.transfer.connection.unixSocketPath = Array(path.utf8) }
    options.socket.maximumMessageByteCount = 64 << 20
    options.compression = PerMessageDeflate()
    var count = 0
    var socket = try WebSocketClient("\(url)/getCaseCount", options)
    _ = try socket.receive { count = Int(String(validUTF8PrefixOf: $0.bytes)) ?? 0 }
    socket.close()
    for index in first...(last > 0 ? last : max(count, 1)) {
        let start = ContinuousClock.now
        defer { if start.duration(to: .now) > .seconds(5) { print("case \(index): \(start.duration(to: .now))") } }
        var socket = try WebSocketClient("\(url)/runCase?case=\(index)&agent=\(agent)", options)
        while true {
            var message: [UInt8] = [], kind = WebSocketMessageKind.binary
            // (What the server does wrong, or how it ends the connection, is its report's to judge.)
            guard (try? socket.receive { message = [UInt8](copying: $0.bytes); kind = $0.kind }) == true, (try? socket.send(message.span.bytes, as: kind)) != nil else { break }
        }
    }
    try WebSocketClient("\(url)/updateReports?agent=\(agent)", options).close()
    print("\(count) cases")
}
