import BytesQUICTestSupport
import BytesTesting
import Testing

/// HTTP/3 servers that misbehave, written frame by frame, on a small QUIC server of BytesQUIC's tests. (Its certificate is one brew's curl
/// refuses even with `-k`, so what's expected is what `HTTP2ScriptTests` expects over HTTP/2.)
struct HTTP3Script: Sendable, CustomTestStringConvertible {
    typealias Step = ScriptedQUICServer.Step

    var testDescription: String
    var arguments: String
    var connections: [[Step]]
    var options = ScriptedQUICServer.Options()
    var exitCode: Int32
    var output: String
    /// The bytes of the request's body that must have arrived, `nil` when that's a matter of timing.
    var uploaded: Int?
    /// The code the client must have ended the connection with.
    var closeCode: UInt64?

    init(
        _ name: String, _ arguments: String, _ connections: [[Step]], streamCount: UInt64? = nil, streamWindow: UInt64? = nil, applicationProtocol: String? = "h3",
        exits exitCode: Int32, _ output: String = "", uploads uploaded: Int? = nil, closesWith closeCode: UInt64? = nil
    ) {
        testDescription = name
        self.arguments = arguments
        self.connections = connections
        self.exitCode = exitCode
        self.output = output
        self.uploaded = uploaded
        self.closeCode = closeCode
        options.streamCount = streamCount
        options.streamWindow = streamWindow
        options.applicationProtocol = applicationProtocol
    }

    // MARK: Frames

    private static func frame(_ type: UInt8, _ payload: [UInt8]) -> [UInt8] {
        precondition(payload.count < 64)
        return [type, UInt8(payload.count)] + payload
    }

    /// HEADERS: 200 from QPACK's static table, and a length.
    private static func head(length: Int? = nil) -> [UInt8] {
        let digits = length.map { Array("\($0)".utf8) }
        return frame(1, [0, 0, 0xD9] + (digits.map { [0x54, UInt8($0.count)] + $0 } ?? []))
    }

    private static func data(_ text: String) -> [UInt8] { frame(0, Array(text.utf8)) }

    /// The control stream, with empty SETTINGS.
    private static let settings = Step.send([0, 4, 0], on: 3, isFinal: false)
    private static let ok = Step.send(head(length: 2) + data("ok"), on: 0, isFinal: true)
    /// The same, and CONNECTION_CLOSE, in one packet.
    private static let together: [UInt8] = {
        let response = head(length: 2) + data("ok")
        return [0x0B, 0, UInt8(response.count)] + response + [0x1D, 0x41, 0, 0]
    }()

    // MARK: Cases

    static let large = "-T large", largeByteCount = 1_500_000
    /// The same in memory: `-d` reads the file.
    static let inMemory = "-d @large"
    static let cases: [HTTP3Script] = [
        HTTP3Script("a response", "", [[settings, .waitForRequestEnd, ok]], exits: 0, "ok", closesWith: 0x100),
        HTTP3Script("a response, and the end of the connection with it", "", [[settings, .waitForRequestEnd, .frames(together)]], exits: 0, "ok"),
        HTTP3Script("less than announced", "", [[settings, .waitForRequestEnd, .send(head(length: 3) + data("ok"), on: 0, isFinal: true)]], exits: 95, "ok"),
        HTTP3Script("a length announced, and nothing sent", "", [[settings, .waitForRequestEnd, .send(head(length: 3), on: 0, isFinal: true)]], exits: 95),
        HTTP3Script("closed in the middle", "", [[settings, .waitForRequestEnd, .send(head() + data("ok"), on: 0, isFinal: false), .waitForDelivery, .close(code: 0)]],
                    exits: 95, "ok"),
        HTTP3Script("closed before an answer", "", [[settings, .waitForRequestEnd, .close(code: 2)]], exits: 95),
        // (A server's words, with what would clear a terminal's screen.)
        HTTP3Script("closed by the transport", "", [[settings, .waitForRequestEnd, .frames([0x1C, 0x01, 0, 4, 0x1B, 0x5B, 0x32, 0x4A])]], exits: 56),
        HTTP3Script("frames out of order: the server is told", "", [[settings, .waitForRequestEnd, .send([0, 0], on: 0, isFinal: false)]],
                    exits: 95, closesWith: 0x105),
        HTTP3Script("another protocol", "", [[]], applicationProtocol: "h2", exits: 35),
        // (Asked for on six connections, and not for ever: there's no `-m`.)
        HTTP3Script("no requests allowed", "", Array(repeating: [settings], count: 6), streamCount: 0, exits: 95, closesWith: 0x100),
        // Uploads answered before they're over.
        HTTP3Script("an early success, and all of the body all the same", large, [[settings, .waitForRequest, ok]], exits: 0, "ok", uploads: largeByteCount),
        HTTP3Script("an early success, and the end", large, [[settings, .waitForRequest, ok, .waitForDelivery, .close(code: 2)]], streamWindow: 100_000,
                    exits: 18, "ok"),
        HTTP3Script("an early success, and trouble", large, [[settings, .waitForRequest, ok, .waitForDelivery, .send([4, 0], on: 3, isFinal: false)]],
                    streamWindow: 100_000, exits: 18, "ok"),
        HTTP3Script("an early success, the rest not wanted", large, [[settings, .waitForRequest, ok, .waitForDelivery, .stopSending(0, code: 0)]],
                    streamWindow: 100_000, exits: 0, "ok"),
        HTTP3Script("an early success, the rest refused", large, [[settings, .waitForRequest, ok, .waitForDelivery, .stopSending(0, code: 2)]],
                    streamWindow: 100_000, exits: 95, "ok"),
        HTTP3Script("refused, then a success", large, [[settings, .waitForRequest, .stopSending(0, code: 2), .waitForDelivery, ok]], exits: 95, "ok"),
        HTTP3Script("an early success, and all of a body from memory", inMemory, [[settings, .waitForRequest, ok]], exits: 0, "ok", uploads: largeByteCount),
        HTTP3Script("an early success, the rest of a body from memory not wanted", inMemory, [[settings, .waitForRequest, ok, .waitForDelivery, .stopSending(0, code: 0)]],
                    streamWindow: 100_000, exits: 0, "ok"),
        HTTP3Script("a body from memory refused, then a success", inMemory, [[settings, .waitForRequest, .stopSending(0, code: 2), .waitForDelivery, ok]], exits: 95, "ok"),
    ]

    /// Those that end when their time does.
    static let timed: [HTTP3Script] = [
        HTTP3Script("an early success, and no room for the rest", "-m 2 " + large, [[settings, .waitForRequest, ok]], streamWindow: 100_000,
                    exits: 28, "ok"),
        HTTP3Script("an early success, and silence", "-m 2 " + large, [[settings, .waitForRequest, ok, .waitForDelivery, .vanish]], streamWindow: 100_000,
                    exits: 28, "ok"),
    ]
}

extension HTTP3Script {
    func check() throws {
        let server = try ScriptedQUICServer(connections, options: options)
        // (No TCP server is asked: the parity harness runs the program in a folder with the file.)
        let parity = Parity(testDescription, "-sSk --http3-only \(arguments) https://127.0.0.1:\(server.port)/", [[]],
                            files: ["large": [UInt8](repeating: 0x61, count: Self.largeByteCount)])
        let outcome = try parity.run(#require(ParityPrograms.swurl), timeout: 10000)
        let seen = server.stop()
        #expect(outcome.exitCode == exitCode)
        #expect(!outcome.messages.contains("\u{1B}"))
        #expect(String(decoding: outcome.output, as: UTF8.self) == output)
        if let uploaded {
            #expect(seen.first?.isRequestComplete == true)
            // (Its head and its frames' come on top.)
            #expect((uploaded..<uploaded + 1000).contains(seen.first?.request.count ?? 0))
        }
        if let closeCode { #expect(seen.first?.closeCode == closeCode) }
    }
}

@Suite struct HTTP3ScriptTests {
    @Test(arguments: HTTP3Script.cases) func outcome(_ script: HTTP3Script) throws { try script.check() }
}

@Suite(.bulk) struct HTTP3ScriptBulkTests {
    @Test(arguments: HTTP3Script.timed) func timed(_ script: HTTP3Script) throws { try script.check() }
}
