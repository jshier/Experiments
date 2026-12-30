import Bytes
import BytesSockets
import BytesTesting
import BytesTestSupport
import Foundation
import SwurlCore
import Testing
import WebSocket

/// Node's.
struct TLSServer {
    static let programs: (node: String, openssl: String)? = {
        guard let node = ExternalTool.locate("node"), let openssl = ExternalTool.locate("openssl") else { return nil }
        return (node, openssl)
    }()

    /// `h2`: echoes nothing, and takes no more than the first window until it's sent `SIGUSR2`; then all, and says so once it has `total` bytes.
    /// `http`: answers each piece that comes with `a`.
    /// `corrupt`: two messages, and then bytes that aren't TLS's, together, once it has heard a message.
    private static let script = """
    const [directory, mode, total] = process.argv.slice(1)
    const fs = require('fs'), net = require('net'), tls = require('tls'), http2 = require('http2'), crypto = require('crypto')
    const pair = { key: fs.readFileSync(directory + '/key.pem'), cert: fs.readFileSync(directory + '/cert.pem') }
    const ready = server => server.listen(0, '127.0.0.1', () => { fs.writeFileSync(directory + '/port', String(server.address().port)); console.log('ready') })
    process.on('uncaughtException', () => {})
    // (A test that's stopped at its limit can't stop this.)
    setInterval(() => { if (process.ppid == 1) process.exit() }, 1000)
    if (mode == 'h2') {
      const server = http2.createSecureServer({ ...pair, settings: { enableConnectProtocol: true, initialWindowSize: 65535 } })
      server.on('stream', stream => {
        let count = 0
        stream.on('error', () => {})
        stream.respond({ ':status': 200 })
        process.once('SIGUSR2', () => stream.on('data', piece => {
          if (count >= Number(total) || (count += piece.length) < Number(total)) return
          stream.write(Buffer.from([0x81, 3, 0x61, 0x6c, 0x6c]))
          console.log('all')
        }))
      })
      ready(server)
    } else if (mode == 'http') {
      ready(tls.createServer(pair, socket => {
        socket.on('error', () => {})
        socket.on('data', () => socket.write('HTTP/1.1 200 OK\\r\\nContent-Length: 1\\r\\n\\r\\na'))
      }))
    } else {
      let isLast = false
      const inner = tls.createServer({ ...pair, maxVersion: 'TLSv1.3' }, socket => {
        let head = '', isOpen = false
        socket.on('error', () => {})
        socket.on('data', piece => {
          if (isOpen) { isLast = true; return socket.write(Buffer.from([0x81, 1, 0x61, 0x81, 1, 0x62])) }
          head += piece.toString('latin1')
          if (!head.endsWith('\\r\\n\\r\\n')) return
          isOpen = true
          const key = /sec-websocket-key: (.*)\\r/i.exec(head)[1]
          const accept = crypto.createHash('sha1').update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64')
          socket.write('HTTP/1.1 101 Switching Protocols\\r\\nUpgrade: websocket\\r\\nConnection: Upgrade\\r\\nSec-WebSocket-Accept: ' + accept + '\\r\\n\\r\\n')
        })
      })
      inner.listen(0, '127.0.0.1', () => ready(net.createServer(client => {
        const server = net.connect(inner.address().port, '127.0.0.1')
        client.on('error', () => {}); server.on('error', () => {})
        client.on('data', piece => server.write(piece))
        server.on('data', piece => client.write(isLast ? Buffer.concat([piece, Buffer.from([23, 3, 3, 0, 32]), Buffer.alloc(32, 7)]) : piece))
      })))
    }
    """

    let url: String, program: Program
    var port: UInt16 { UInt16(url.dropLast().split(separator: ":").last!)! }

    init(_ mode: String, total: Int = 0) throws {
        let programs = try #require(Self.programs)
        // (Read once, before it says that it's ready.)
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let path = directory.url.path(percentEncoded: false)
        _ = try ExternalTool.run(programs.openssl, ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", path + "/key.pem", "-out", path + "/cert.pem", "-days", "2", "-subj", "/CN=localhost"])
        program = try Program(programs.node, ["-e", Self.script, path, mode, String(total)])
        try #require(program.wait(for: "ready"), "\(program.finish().errors)")
        url = try "wss://127.0.0.1:" + String(contentsOf: directory.url.appending(path: "port"), encoding: .utf8) + "/"
    }

    /// Opens the window.
    func go() { program.send(SIGUSR2) }
}

/// Servers with TLS that do what an honest one rarely does: a stream of HTTP/2 whose window stays shut for a while, and records that aren't any.
@Suite(.enabled(if: TLSServer.programs != nil, "no node, or no openssl")) struct SecureWebSocketStreamTests {
    private static var options: WebSocketClientOptions {
        var options = WebSocketClientOptions()
        options.context = ConnectionContext()
        options.transfer.tls.verifies = false
        options.offersHTTP2 = true
        return options
    }

    private static let message = [UInt8](repeating: 1, count: 100_000)

    private struct Notes: WebSocketHandler {
        var lines: [String] = []
        mutating func didReceive(_ message: WebSocketMessage, from _: WebSocketID, _: inout WebSocketSet) { lines.append(String(validUTF8PrefixOf: message.bytes)) }
        mutating func didDrain(_: WebSocketID, _: inout WebSocketSet) { lines.append("drained") }
        mutating func didClose(_: WebSocketID, _ end: WebSocketEnd, _: inout WebSocketSet) { lines.append("\(end)") }
    }

    // MARK: - A window that's shut

    @Test(.timeLimit(.minutes(1))) func `sending into a shut window`() throws {
        let server = try TLSServer("h2", total: 300_000)
        var socket = try WebSocketClient(server.url, Self.options)
        for _ in 0..<3 {
            #expect { try socket.send(Self.message.span.bytes, as: .binary, until: WebSocketScript.past) } throws: { if case .timedOut = $0 as? WebSocketFailure { true } else { false } }
        }
        server.go()
        try socket.flush()
        var text = ""
        _ = try socket.receive { text = String(validUTF8PrefixOf: $0.bytes) }
        #expect(text == "all")
    }

    /// Nobody receives: the window's opening is noticed all the same.
    @Test(.ownThreads(timeLimit: .seconds(30))) func `sending into a shut window, and going on`() async throws {
        let server = try TLSServer("h2", total: 300_000), socket = try await AsyncWebSocket.connect(to: server.url, Self.options)
        for _ in 0..<3 { try await socket.send(Self.message.span.bytes, as: .binary) }
        server.go()
        #expect(server.program.wait(for: "all"))
        #expect(try await socket.receive()?.text == "all")
    }

    /// More is queued than what a loop stops listening for, which here would be for ever.
    @Test(.timeLimit(.minutes(1))) func `a loop's peer with a shut window`() throws {
        let server = try TLSServer("h2", total: 1_500_000)
        var loop = try WebSocketLoop(), notes = Notes()
        let id = try loop.adopt(WebSocketClient(server.url, Self.options))
        for _ in 0..<15 { loop.sockets.send(Self.message.span.bytes, as: .binary, to: id) }
        loop.turn(until: WebSocketScript.past, &notes)
        #expect(loop.sockets.queuedByteCount(for: id) > 1 << 20)
        server.go()
        while notes.lines.count < 2 { loop.turn(&notes) }
        #expect(notes.lines.sorted() == ["all", "drained"])
    }

    /// Peers of HTTP/2 share what their frames pass through, and take it again when there's something.
    @Test(.timeLimit(.minutes(1))) func `memory of a loop's peers`() throws {
        let server = try TLSServer("h2", total: 1_000)
        var loop = try WebSocketLoop(), notes = Notes(), ids: [WebSocketID] = []
        for _ in 0..<4 { try ids.append(loop.adopt(WebSocketClient(server.url, Self.options))) }
        #expect(loop.transitByteCount == 0)
        for id in ids { loop.sockets.send(Self.message.span.bytes.extracting(first: 1_000), as: .binary, to: id) }
        loop.turn(until: WebSocketScript.past, &notes)
        server.go()
        while notes.lines.count < 4 { loop.turn(&notes) }
        #expect(notes.lines == ["all", "all", "all", "all"])
        // One's: records and frames, each way.
        #expect(loop.transitByteCount <= 4 * 68 << 10)
    }

    // MARK: - Records that can't be opened

    @Test(.timeLimit(.minutes(1))) func `a bad record after good ones`() throws {
        let server = try TLSServer("corrupt")
        var loop = try WebSocketLoop(), notes = Notes(), options = Self.options
        options.offersHTTP2 = false
        try loop.sockets.send("x", to: loop.adopt(WebSocketClient(server.url, options)))
        while notes.lines.last != "cut" { loop.turn(&notes) }
        #expect(notes.lines == ["a", "b", "cut"])
        #expect(loop.sockets.count == 0)
    }

    @Test(.ownThreads(timeLimit: .seconds(30))) func `a bad record after good ones, for a task`() async throws {
        let server = try TLSServer("corrupt")
        var options = Self.options
        options.offersHTTP2 = false
        let socket = try await AsyncWebSocket.connect(to: server.url, options)
        try await socket.send("x")
        #expect(try await socket.receive()?.text == "a")
        #expect(try await socket.receive()?.text == "b")
        await #expect(throws: WebSocketFailure.self) { _ = try await socket.receive() }
    }
}
