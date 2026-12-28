import Bytes
import BytesQUICTestSupport
import BytesTesting
import HTTPBytes
import SwurlCore
import Testing

/// Several streams on one QUIC connection to servers that misbehave: what ``ParallelHTTP2Tests`` asks of HTTP/2, and what's QUIC's own.
struct ParallelHTTP3Script: Sendable, CustomTestStringConvertible {
    typealias Step = ScriptedQUICServer.Step

    var testDescription: String
    var arguments: String
    var connections: [[Step]]
    var streamCount: UInt64?
    var exitCode: Int32
    var output: String
    /// How many connections the client must have made.
    var connectionCount: Int
    var closeCode: UInt64?

    init(
        _ name: String, _ arguments: String, _ connections: [[Step]], streamCount: UInt64? = nil, exits exitCode: Int32, _ output: String, makes connectionCount: Int? = nil,
        closesWith closeCode: UInt64? = nil
    ) {
        testDescription = name
        (self.arguments, self.connections, self.streamCount, self.exitCode, self.output, self.closeCode) = (arguments, connections, streamCount, exitCode, output, closeCode)
        self.connectionCount = connectionCount ?? connections.count
    }

    private static func frame(_ type: UInt8, _ payload: [UInt8]) -> [UInt8] { [type, UInt8(payload.count)] + payload }

    /// HEADERS, from QPACK's static table: a status (25 is 200, 27 404), and a length.
    private static func head(_ status: UInt8 = 25, length: Int? = nil) -> [UInt8] {
        let digits = length.map { Array("\($0)".utf8) }
        return frame(1, [0, 0, 0xC0 | status] + (digits.map { [0x54, UInt8($0.count)] + $0 } ?? []))
    }

    private static func data(_ text: String) -> [UInt8] { frame(0, Array(text.utf8)) }
    private static func ok(_ stream: UInt64, _ text: String) -> Step { .send(head() + data(text), on: stream, isFinal: true) }
    private static func part(_ stream: UInt64, _ bytes: [UInt8]) -> Step { .send(bytes, on: stream, isFinal: false) }
    /// RESET_STREAM and STOP_SENDING with a code of HTTP/3's (0x100 and this), after so many bytes.
    private static func reset(_ stream: UInt8, _ code: UInt8, after byteCount: UInt8 = 0) -> Step { .frames([0x04, 0x40, stream, 0x41, code, byteCount, 0x05, 0x40, stream, 0x41, code]) }

    /// The control stream, with empty SETTINGS.
    private static let settings = part(3, [0, 4, 0])
    /// GOAWAY after them: the first stream that's left out.
    private static func goaway(_ first: UInt8) -> Step { part(3, [7, 1, first]) }
    /// Once the three requests are there.
    private static let begin: [Step] = [settings, .waitForStreamEnd(0), .waitForStreamEnd(4), .waitForStreamEnd(8)]
    private static let rejected: UInt8 = 0x0B, cancelled: UInt8 = 0x0C, internalError: UInt8 = 0x02

    /// One answer, and the connection closed under the second request.
    private static func kept(_ arguments: String, _ next: [[Step]], exits exitCode: Int32, _ output: String) -> Self {
        Self("closed under the second request, \(arguments)", arguments, [[settings, .waitForStreamEnd(0), ok(0, "a"), .waitForStreamEnd(4), .close(code: 0)]] + next, exits: exitCode, output)
    }

    static let cases: [Self] = [
        Self("three streams", "", [begin + [ok(0, "a"), .waitForDelivery, ok(4, "b"), .waitForDelivery, ok(8, "c")]], exits: 0, "a 0:0:200\nb 1:0:200\nc 2:0:200\n", closesWith: 0x100),
        Self("in another order", "", [begin + [ok(8, "c"), .waitForDelivery, ok(4, "b"), .waitForDelivery, ok(0, "a")]], exits: 0, "c 2:0:200\nb 1:0:200\na 0:0:200\n"),
        Self("interleaved", "", [begin + [part(0, head() + data("a")), .waitForDelivery, ok(8, "c"), .waitForDelivery, .send(data("d"), on: 0, isFinal: true), .waitForDelivery, ok(4, "b")]],
             exits: 0, "ac 2:0:200\nd 0:0:200\nb 1:0:200\n"),
        Self("one refused, asked again", "", [begin + [reset(4, rejected), .waitForStreamEnd(12), ok(12, "b"), .waitForDelivery, ok(0, "a"), .waitForDelivery, ok(8, "c")]],
             exits: 0, "b 1:0:200\na 0:0:200\nc 2:0:200\n"),
        Self("one refused, not to be done twice: asked again", "-X POST", [begin + [reset(4, rejected), .waitForStreamEnd(12), ok(12, "b"), .waitForDelivery, ok(0, "a"), .waitForDelivery, ok(8, "c")]],
             exits: 0, "b 1:0:200\na 0:0:200\nc 2:0:200\n"),
        Self("a farewell that leaves two out", "", [begin + [goaway(4), .waitForDelivery, ok(0, "a")], [settings, .waitForStreamEnd(4), ok(0, "b"), .waitForDelivery, ok(4, "c")]],
             exits: 0, "a 0:0:200\nb 1:0:200\nc 2:0:200\n"),
        Self("one reset in the middle", "", [begin + [part(4, head() + data("x")), .waitForDelivery, reset(4, internalError, after: 8), .waitForDelivery, ok(0, "a"), .waitForDelivery, ok(8, "c")]],
             exits: 95, "x 1:95:200\na 0:0:200\nc 2:0:200\n"),
        Self("one shorter than announced", "", [begin + [.send(head(length: 3) + data("a"), on: 0, isFinal: true), .waitForDelivery, ok(4, "b"), .waitForDelivery, ok(8, "c")]],
             exits: 95, "a 0:95:200\nb 1:0:200\nc 2:0:200\n"),
        Self("one too large", "--max-filesize 1", [begin + [ok(0, "ab"), .waitForDelivery, ok(4, "b"), .waitForDelivery, ok(8, "c")]], exits: 63, "a 0:63:200\nb 1:0:200\nc 2:0:200\n"),
        Self("one an error", "-f", [begin + [.send(head(27) + data("no"), on: 0, isFinal: true), .waitForDelivery, ok(4, "b"), .waitForDelivery, ok(8, "c")]],
             exits: 22, " 0:22:404\nb 1:0:200\nc 2:0:200\n"),
        Self("--fail-early", "-f --fail-early", [begin + [.send(head(27) + data("no"), on: 4, isFinal: true)]], exits: 22, " 1:22:404\n 0:42:000\n 2:42:000\n"),
        Self("closed with all three begun", "", [begin + [part(0, head()), part(4, head()), part(8, head()), .waitForDelivery, .close(code: 0)]],
             exits: 95, " 0:95:200\n 1:95:200\n 2:95:200\n"),
        // The first on a new connection isn't asked again (as by itself); the others are.
        Self("closed with nothing begun", "", [begin + [.close(code: 0)], [settings, .waitForStreamEnd(4), ok(0, "b"), .waitForDelivery, ok(4, "c")]],
             exits: 95, " 0:95:000\nb 1:0:200\nc 2:0:200\n"),
        Self("closed with nothing begun, not to be done twice", "-X POST", [begin + [.close(code: 0)]], exits: 95, " 0:95:000\n 1:95:000\n 2:95:000\n"),
        // On a kept connection, one at a time and with `-Z`: closed in good order, so only what can be done twice is asked again.
        kept("--parallel-max 1", [[settings, .waitForStreamEnd(0), ok(0, "b"), .waitForStreamEnd(4), ok(4, "c")]], exits: 0, "a 0:0:200\nb 1:0:200\nc 2:0:200\n"),
        kept("--no-parallel", [[settings, .waitForStreamEnd(0), ok(0, "b"), .waitForStreamEnd(4), ok(4, "c")]], exits: 0, "a 0:0:200\nb 1:0:200\nc 2:0:200\n"),
        kept("--parallel-max 1 -X POST", [[settings, .waitForStreamEnd(0), ok(0, "c")]], exits: 95, "a 0:0:200\n 1:95:000\nc 2:0:200\n"),
        kept("--no-parallel -X POST", [[settings, .waitForStreamEnd(0), ok(0, "c")]], exits: 0, "a 0:0:200\n 1:95:000\nc 2:0:200\n"),
        Self("frames out of order: the server is told", "", [begin + [ok(0, "a"), .waitForDelivery, part(4, [0, 0])]],
             exits: 95, "a 0:0:200\n 1:95:000\n 2:95:000\n", closesWith: 0x105),
        Self("bodies the server must have", "-T large", [begin + [ok(0, "a"), .waitForDelivery, ok(4, "b"), .waitForDelivery, ok(8, "c")]], exits: 0, "a 0:0:200\nb 1:0:200\nc 2:0:200\n"),
        Self("bodies answered early, and not wanted", "-T large", [[settings, .waitForRequest, .waitForStream(8)] + [0, 4, 8].flatMap { [ok($0, "a"), .stopSending($0, code: 0), .waitForDelivery] }],
             exits: 0, "a 0:0:200\na 1:0:200\na 2:0:200\n"),
        Self("a body refused, then a success", "-T large", [[settings, .waitForStream(8), .stopSending(4, code: 2), .waitForDelivery, ok(4, "b"), .waitForStreamEnd(0), ok(0, "a"), .waitForDelivery, .waitForStreamEnd(8), ok(8, "c")]],
             exits: 95, "b 1:95:200\na 0:0:200\nc 2:0:200\n"),
        Self("always refused: not for ever", "", [begin + (0..<18).flatMap { [.waitForStreamEnd(UInt64($0) * 4), reset(UInt8($0) * 4, rejected)] }],
             exits: 95, " 0:95:000\n 1:95:000\n 2:95:000\n"),
        Self("a stream each, and never another", "", ["a", "b", "c"].map { [settings, .waitForStreamEnd(0), ok(0, $0)] }, streamCount: 1, exits: 0, "a 0:0:200\nb 1:0:200\nc 2:0:200\n"),
        Self("no stream, ever", "", Array(repeating: [settings], count: 40), streamCount: 0, exits: 95, "", makes: 18),
        Self("closed once it has all of the bodies", "-T large -w %{exitcode}", [[settings, .waitForStream(8), ok(0, "a"), ok(4, "b"), ok(8, "c"), .waitForStreamEnd(0), .waitForStreamEnd(4), .waitForStreamEnd(8), .close(code: 0)]],
             exits: 0, "abc000"),
        Self("closed once all is sent, while held to a speed", "--limit-rate 100K -o /dev/null -o /dev/null -o /dev/null -w '%{exitcode}:%{size_download}\\n'",
             [begin + [0, 4, 8].map { .send(head(length: 40000) + [0, 0x80, 0, 0x9C, 0x40] + Array(repeating: 0x61, count: 40000), on: $0, isFinal: true) } + [.waitForDelivery, .close(code: 0)]],
             exits: 0, "0:40000\n0:40000\n0:40000\n"),
        Self("no waiting for a connection to share", "--parallel-immediate", Array(repeating: [settings, .waitForStreamEnd(0), ok(0, "a")], count: 3), exits: 0, "", makes: 3),
    ]

    /// Servers that allow another stream once the last has ended: in time for a client that would wait long enough, however busy the machine is.
    static let waiting: [Self] = [
        Self("one stream at a time", "", [[
            settings, .waitForStreamEnd(0), ok(0, "a"), .waitForDelivery, .frames([0x12, 2]), .waitForStreamEnd(4), ok(4, "b"), .waitForDelivery, .frames([0x12, 3]), .waitForStreamEnd(8), ok(8, "c"),
        ]], streamCount: 1, exits: 0, "a 0:0:200\nb 1:0:200\nc 2:0:200\n"),
        Self("one stream, then a farewell", "", [[settings, .waitForStreamEnd(0), goaway(4), .waitForDelivery, ok(0, "a")], [settings, .waitForStreamEnd(0), ok(0, "b"), .waitForDelivery, .frames([0x12, 2]), .waitForStreamEnd(4), ok(4, "c")]],
             streamCount: 1, exits: 0, "a 0:0:200\nb 1:0:200\nc 2:0:200\n"),
    ]
}

@Suite struct ParallelHTTP3Tests {
    @Test(arguments: ParallelHTTP3Script.cases) func outcome(_ script: ParallelHTTP3Script) throws {
        var options = ScriptedQUICServer.Options()
        options.streamCount = script.streamCount
        let server = try ScriptedQUICServer(script.connections, options: options)
        let url = "https://127.0.0.1:\(server.port)", uploads = script.arguments.contains("-T large")
        let urls = uploads ? "\(url)/1 -T large \(url)/2 -T large \(url)/3" : "\(url)/1 \(url)/2 \(url)/3"
        // (Three URLs, not a glob: `%{urlnum}` tells them apart.)
        let parity = Parity(script.testDescription, "-sZk --http3-only -w ' %{urlnum}:%{exitcode}:%{http_code}\\n' \(script.arguments) \(urls)", [[]],
                            files: ["large": [UInt8](repeating: 0x61, count: 700_000)])
        let outcome = try parity.run(#require(ParityPrograms.swurl), timeout: 10000)
        let seen = server.stop()
        #expect(outcome.exitCode == script.exitCode)
        // (Connections of their own end in any order.)
        if !script.output.isEmpty { #expect(String(decoding: outcome.output, as: UTF8.self) == script.output) }
        #expect(seen.count == script.connectionCount)
        if let closeCode = script.closeCode { #expect(seen.first?.closeCode == closeCode) }
    }

    private final class Receiver: ParallelHandler {
        var body: [UInt8] = []
        func receiveField(_: HTTPFieldView) {}
        func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .deliver }
        func receiveBody(_ bytes: RawSpan) throws(TransferError) { body += [UInt8](copying: bytes) }
        func receiveTrailer(_: HTTPFieldView) throws(TransferError) {}
        func flush() throws(TransferError) {}
    }

    private final class Supply: ParallelSupply {
        let url: HTTPURL, options: TransferOptions
        var receivers: [Receiver] = [], failures: [TransferError] = []

        init(_ url: HTTPURL, _ options: TransferOptions) { (self.url, self.options) = (url, options) }

        func nextTransfer() -> ParallelNext {
            guard receivers.count < 3 else { return .none }
            receivers.append(Receiver())
            return .transfer(ParallelTransfer(url, options, handler: receivers.last!))
        }

        func didEnd(_: ParallelTransfer, failure: TransferError?) -> ParallelVerdict {
            if let failure { failures.append(failure) }
            return .done
        }

        func didAbandon(_: ParallelTransfer) {}
        func tick(_: ParallelProgress) {}
    }

    @Test(.timeLimit(.minutes(1)), arguments: ParallelHTTP3Script.waiting) func anotherStreamInTime(_ script: ParallelHTTP3Script) throws {
        var serverOptions = ScriptedQUICServer.Options(), options = TransferOptions(), limits = ParallelLimits()
        serverOptions.streamCount = script.streamCount
        options.tls.verifies = false
        options.http3 = .only
        // (A minute more than the 50 ms that a server gets.)
        limits.streamAllowance = 60_000_000_000
        let server = try ScriptedQUICServer(script.connections, options: serverOptions)
        let supply = try Supply(HTTPURL(parsing: Array("https://127.0.0.1:\(server.port)/".utf8).span.bytes), options)
        try #require(ParallelClient(Client(), limits)).run(supply)
        #expect(supply.failures.isEmpty)
        #expect(supply.receivers.map { String(decoding: $0.body, as: UTF8.self) } == ["a", "b", "c"])
        #expect(server.stop().count == script.connectionCount)
    }
}
