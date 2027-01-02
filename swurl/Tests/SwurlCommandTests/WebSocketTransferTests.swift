import Bytes
import BytesTesting
import Foundation
import HTTPBytes
import SwurlCore
import Testing

/// WebSockets as transfers (``TransferOptions/isWebSocket``), by the engine alone. (What the command makes of them: ``Parity/webSockets``.)
@Suite(.ownThreads(timeLimit: .minutes(1))) struct WebSocketTransferTests {
    /// A message longer than any that's gathered, of which each piece is sent once the one before it has arrived.
    private static let pieces = [1, 10, 70000, 20 << 20, 1]
    private static var steps: [ScriptedServer.Step] {
        let length = pieces.reduce(0, +)
        var steps: [ScriptedServer.Step] = [.readRequest, .openWebSocket([0x82, 127] + (0..<8).reversed().map { UInt8(length >> ($0 * 8) & 255) })]
        for (index, count) in pieces.enumerated() { steps += [.send([UInt8](repeating: UInt8(index), count: count)), .wait(index)] }
        // (A Close, and its answer.)
        return steps + [.send(Parity.frame(8, [3, 232])), .readFrame]
    }

    private static var options: TransferOptions {
        var options = TransferOptions()
        options.isWebSocket = true
        return options
    }

    /// Opens the gate after each piece that's all there.
    private struct Arrival {
        let gates: ScriptedServer.Gates
        var count = 0, next = 0

        mutating func add(_ bytes: Int) {
            count += bytes
            while next < pieces.count, count >= pieces[...next].reduce(0, +) {
                gates.open(next)
                next += 1
            }
        }
    }

    private struct Watcher: ResponseHandler, TransferObserver {
        var arrival: Arrival

        mutating func receiveBody(_ bytes: RawSpan) { arrival.add(bytes.byteCount) }
    }

    @Test func inPieces() throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        server.start([Self.steps])
        var watcher = Watcher(arrival: Arrival(gates: gates)), info = TransferInfo()
        try Client().perform(HTTPURL("http://127.0.0.1:\(server.port)/"), Self.options, handler: &watcher, info: &info)
        #expect(watcher.arrival.count == Self.pieces.reduce(0, +) && info.status == 101)
        #expect(String(decoding: server.stop()[0].suffix(16), as: UTF8.self).hasPrefix("FRAME 1:8 "))
    }

    /// The same for a task, which reads at its leisure.
    @Test func inPiecesForATask() async throws {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        server.start([Self.steps])
        let response = try await AsyncClient().open(HTTPURL("http://127.0.0.1:\(server.port)/"), Self.options)
        #expect(response.status == .switchingProtocols)
        var arrival = Arrival(gates: gates)
        for try await piece in response.body { arrival.add(piece.count) }
        #expect(arrival.count == Self.pieces.reduce(0, +))
        _ = server.stop()
    }

    /// A `ws:` URL is an `http:` one by another name, `wss:` `https:`.
    @Test func urls() {
        func text(_ url: String) -> String? { HTTPURL.text(ofWebSocket: Array(url.utf8)).map { String(decoding: $0, as: UTF8.self) } }
        #expect(text("ws://a/b") == "http://a/b" && text("WSS://a") == "httpS://a")
        #expect(text("http://ws") == nil && text("wss") == nil && text("") == nil && text("w://a") == nil)
    }

    /// Through a proxy that wants to know who's asking: it's told with the first CONNECT (Basic), or once it has asked (Digest), and the server behind it isn't.
    @Test(arguments: [AuthenticationSchemes.basic, .digest]) func throughAProxyWithAPassword(_ scheme: AuthenticationSchemes) throws {
        let server = try ScriptedServer(), granted: [ScriptedServer.Step] = [.readHead, .send(Array("HTTP/1.1 200 OK\r\n\r\n".utf8)), .readHead, .openWebSocket([0x81, 1, 0x61]), .readFrame]
        let question = Array("HTTP/1.1 407 Who\r\nProxy-Authenticate: Digest realm=\"a\", nonce=\"n\", qop=\"auth\"\r\nContent-Length: 0\r\n\r\n".utf8)
        server.start([scheme == .digest ? [.readHead, .send(question)] + granted : granted])
        var proxies = ProxySettings(), request = RequestOptions(), options = WebSocketClientOptions()
        try request.setCredentials(user: "me", password: "secret")
        proxies.plain = try ProxyOptions(url: HTTPURL("http://127.0.0.1:\(server.port)"), credentials: request.credentials, schemes: scheme)
        options.transfer.proxies = proxies
        do {
            var socket = try WebSocketClient("ws://a.test/b", options)
            #expect(try socket.receive()?.text == "a")
            try socket.send("b")
        }
        let heads = String(decoding: server.stop().first ?? [], as: UTF8.self).components(separatedBy: "\r\n\r\n")
        #expect(heads[scheme == .digest ? 1 : 0].contains("Proxy-Authorization: \(scheme == .digest ? "Digest username=\"me\"" : "Basic bWU6c2VjcmV0")"))
        #expect(heads[scheme == .digest ? 2 : 1].hasPrefix("GET /b HTTP/1.1") && !heads[scheme == .digest ? 2 : 1].contains("Authorization"))
    }
}
