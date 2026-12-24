import Bytes
import HTTPBytes
import SwurlCore
import Testing

/// HTTP/2 servers that misbehave, written frame by frame. (The client's preface ends as a head does, so ``ScriptedServer`` can wait for it.) What's
/// expected is what curl 8.24.0 does, unless a case says otherwise.
struct HTTP2Script: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var arguments: String
    var connections: [[ScriptedServer.Step]]
    var exitCode: Int32
    var output: String

    init(_ name: String, _ arguments: String, _ connections: [[ScriptedServer.Step]], exits exitCode: Int32, _ output: String = "") {
        testDescription = name
        self.arguments = arguments
        self.connections = connections
        self.exitCode = exitCode
        self.output = output
    }

    // MARK: Frames

    static func frame(_ type: UInt8, _ flags: UInt8, _ stream: UInt32, _ payload: [UInt8] = []) -> [UInt8] {
        [UInt8(payload.count >> 16), UInt8(payload.count >> 8 & 0xFF), UInt8(payload.count & 0xFF), type, flags]
            + [UInt8(stream >> 24), UInt8(stream >> 16 & 0xFF), UInt8(stream >> 8 & 0xFF), UInt8(stream & 0xFF)] + payload
    }

    static let settings = frame(4, 0, 0)
    /// WINDOW_UPDATE of the connection, which wants no answer.
    static let window = frame(8, 0, 0, [0, 0, 0, 1])

    /// HEADERS: a status, and fields as literals.
    static func head(_ stream: UInt32, _ status: Int = 200, _ fields: [(String, String)] = [], ends: Bool = false) -> [UInt8] {
        func literal(_ text: String) -> [UInt8] { [UInt8(text.utf8.count)] + Array(text.utf8) }
        var block: [UInt8] = [0x08] + literal("\(status)") // `:status`, the static table's 8th, with another value.
        for (name, value) in fields { block += [0] + literal(name) + literal(value) }
        return frame(1, ends ? 5 : 4, stream, block)
    }

    static func data(_ stream: UInt32, _ text: String, ends: Bool = true) -> [UInt8] { frame(0, ends ? 1 : 0, stream, Array(text.utf8)) }
    static func reset(_ stream: UInt32, _ code: UInt8) -> [UInt8] { frame(3, 0, stream, [0, 0, 0, code]) }
    static func goaway(last stream: UInt8, _ code: UInt8 = 0) -> [UInt8] { frame(7, 0, 0, [0, 0, 0, stream, 0, 0, 0, code]) }

    /// Answers the preface, and whatever came with it.
    static func answer(_ frames: [UInt8]..., then steps: [ScriptedServer.Step] = [.waitForClose]) -> [ScriptedServer.Step] {
        [.readHead, .send(settings + frames.flatMap(\.self))] + steps
    }

    // MARK: Cases

    static let large = "-T large"
    /// The same in memory: `-d` reads the file, whose line ends it leaves out. (`-T` and `--data-binary` send from it.)
    static let inMemory = "-d @large"
    static let cases: [HTTP2Script] = [
        HTTP2Script("a response", "", [answer(head(1), data(1, "ok"))], exits: 0, "ok"),
        HTTP2Script("shown with its head", "-i", [answer(head(1, 200, [("a", "b")]), data(1, "ok"))], exits: 0, "HTTP/2 200 \r\na: b\r\n\r\nok"),
        HTTP2Script("an interim head", "-i", [answer(head(1, 103), head(1), data(1, "ok"))], exits: 0, "HTTP/2 103 \r\n\r\nHTTP/2 200 \r\n\r\nok"),
        HTTP2Script("a length announced, and nothing sent", "", [answer(head(1, 200, [("content-length", "100")], ends: true))], exits: 92),
        HTTP2Script("less than announced", "", [answer(head(1, 200, [("content-length", "100")]), data(1, "ok"))], exits: 92, "ok"),
        HTTP2Script("no body, as announced", "", [answer(head(1, 200, [("content-length", "0")], ends: true))], exits: 0),
        HTTP2Script("closed in the middle", "", [answer(head(1), data(1, "ok", ends: false), then: [.close])], exits: 18, "ok"),
        HTTP2Script("reset in the middle", "", [answer(head(1), data(1, "ok", ends: false), reset(1, 2))], exits: 92, "ok"),
        // curl writes it out as it is, a line of its own.
        HTTP2Script("a line end in a field", "-i", [answer(head(1, 200, [("a", "b\r\nc: d")]), data(1, "ok"))], exits: 92),
        HTTP2Script("trouble after the response", "", [answer(head(1), data(1, "ok"), frame(7, 0, 0, [0]))], exits: 0, "ok"),
        HTTP2Script("trouble before the response", "", [answer(frame(7, 0, 0, [0]))], exits: 16),
        // (curl: 16.)
        HTTP2Script("an upload answered early, and dropped", large, [answer(head(1, 200, ends: true), then: [.close])], exits: 18),
        HTTP2Script("an upload answered early, and not wanted", large, [answer(head(1, 200, ends: true), reset(1, 0))], exits: 0),
        HTTP2Script("an upload refused", large, [answer(head(1, 413), data(1, "no"))], exits: 0, "no"),
        HTTP2Script("an upload from memory answered early, and dropped", inMemory, [answer(head(1, 200, ends: true), then: [.close])], exits: 18),
        HTTP2Script("an upload from memory answered early, and not wanted", inMemory, [answer(head(1, 200, ends: true), reset(1, 0))], exits: 0),
        HTTP2Script("an upload from memory refused", inMemory, [answer(head(1, 413), data(1, "no"))], exits: 0, "no"),
        HTTP2Script("a refused stream, asked again with a body from memory", inMemory, [answer(reset(1, 7), then: [.waitForClose]), answer(head(1), data(1, "ok"), reset(1, 0))],
                    exits: 0, "ok"),
        HTTP2Script("a refused stream, asked again", "-d a", [answer(reset(1, 7), then: [.waitForClose]), answer(head(1), data(1, "ok"))], exits: 0, "ok"),
        HTTP2Script("a stream the server never saw, asked again", "-d a", [answer(goaway(last: 0)), answer(head(1), data(1, "ok"))], exits: 0, "ok"),
        HTTP2Script("Expect refused: the answer is shown", "-H Expect:100-continue -d a", [answer(head(1, 417), data(1, "no"))], exits: 0, "no"),
        HTTP2Script("trailers", "-i", [answer(head(1), data(1, "ok", ends: false), frame(1, 5, 1, [0, 1, 0x74, 1, 0x31]))], exits: 0, "HTTP/2 200 \r\n\r\nokt: 1\r\n"),
        HTTP2Script("--max-filesize", "--max-filesize 1", [answer(head(1), data(1, "ok"))], exits: 63, "o"),
        HTTP2Script("not HTTP/2", "", [[.readHead, .send(Array("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n".utf8)), .close]], exits: 16),
    ]
}

@Suite struct HTTP2ScriptTests {
    @Test(arguments: HTTP2Script.cases) func outcome(_ script: HTTP2Script) throws {
        let parity = Parity(script.testDescription, "-s --http2-prior-knowledge \(script.arguments) {0}/", script.connections,
                            files: ["large": [UInt8](repeating: 0x61, count: 3_000_000)])
        let outcome = try parity.run(#require(ParityPrograms.swurl), timeout: 10000)
        #expect(outcome.exitCode == script.exitCode)
        #expect(String(decoding: outcome.output, as: UTF8.self) == script.output)
    }

    /// More fields than the server says it takes (SETTINGS_MAX_HEADER_LIST_SIZE is advisory): sent, as curl does.
    @Test func headerListPastTheServersLimit() throws {
        let settings = HTTP2Script.frame(4, 0, 0, [0, 6, 0, 0, 0, 200])
        let steps: [ScriptedServer.Step] = [.readHead, .send(settings + HTTP2Script.head(1) + HTTP2Script.data(1, "a")), .read(4000),
                                            .send(HTTP2Script.head(3) + HTTP2Script.data(3, "b")), .waitForClose]
        let field = "a:" + String(repeating: "x", count: 5000)
        let parity = Parity("past the header list's limit", "-s --http2-prior-knowledge {0}/ --next -s --http2-prior-knowledge -H \(field) {0}/", [steps])
        let outcome = try parity.run(#require(ParityPrograms.swurl), timeout: 10000)
        #expect(outcome.exitCode == 0)
        #expect(String(decoding: outcome.output, as: UTF8.self) == "ab")
    }

    private struct Heads: ~Copyable, ResponseHandler, TransferObserver {
        var text = ""
        mutating func receiveField(_: HTTPFieldView) {}
        mutating func receiveHead(_: ResponseHead, bytes: RawSpan) throws(TransferError) -> BodyDisposition {
            text += String(decoding: [UInt8](copying: bytes), as: UTF8.self) + "|"
            return .deliver
        }

        mutating func receiveBody(_: RawSpan) throws(TransferError) {}
        mutating func receiveTrailer(_: HTTPFieldView) throws(TransferError) {}
        mutating func flush() throws(TransferError) {}
    }

    /// A head's text is written out only for who wants it (or its lines, for `-w`); its size is the same without.
    @Test(arguments: [(true, false), (false, false), (false, true)]) func textOfAHead(_ wantsText: Bool, _ wantsDetails: Bool) throws {
        let server = try ScriptedServer()
        server.start([HTTP2Script.answer(HTTP2Script.head(1, 103, [("link", "</a>")]), HTTP2Script.head(1, 200, [("a", "b"), ("empty", "")]), HTTP2Script.data(1, "ok"))])
        var options = TransferOptions(), client = Client(), heads = Heads(), info = TransferInfo()
        options.assumesHTTP2 = true
        options.wantsHeadText = wantsText
        options.wantsDetails = wantsDetails
        try client.perform(HTTPURL(parsing: Array("http://127.0.0.1:\(server.port)/".utf8).span.bytes), options, handler: &heads, info: &info)
        let early = "HTTP/2 103 \r\nlink: </a>\r\n\r\n", final = "HTTP/2 200 \r\na: b\r\nempty: \r\n\r\n"
        #expect(heads.text == (wantsText || wantsDetails ? "\(early)|\(final)|" : "||"))
        #expect(info.headerByteCount == early.utf8.count + final.utf8.count)
    }
}
