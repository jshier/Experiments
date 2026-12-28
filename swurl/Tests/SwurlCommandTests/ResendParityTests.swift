import BytesTesting
import BytesTestSupport
import Testing

/// A request on a kept connection that breaks before any byte of an answer is made again on another, whatever its method, if its body can be sent again: curl's
/// rule, over HTTP/2 as over HTTP/1.1, one at a time and with `-Z`. Both programs are run, and what they did is compared.
@Suite(.enabled(if: ParityPrograms.curl != nil, "needs brew's curl"), .enabled(if: ParityPrograms.swurl != nil, "needs swurl, built beside the tests"))
struct ResendParityTests {
    /// How a connection ends under the second request.
    enum Loss: String, CaseIterable { case end, reset, endAfterHead, resetAfterHead, resetAfterInterim }

    struct Case: Sendable, CustomTestStringConvertible {
        var arguments: String, isHTTP2: Bool, isParallel: Bool, loss: Loss
        var isIdempotent: Bool { !["-d", "POST", "PATCH"].contains { arguments.contains($0) } }
        var testDescription: String { "\(isHTTP2 ? "HTTP/2" : "HTTP/1.1")\(isParallel ? " -Z" : ""), \(loss): \(arguments)" }
    }

    static let cases: [Case] = [
        "{0}/a {0}/b", "-d a=1 {0}/a {0}/b", "-X POST {0}/a {0}/b", "-X PATCH -d a=1 {0}/a {0}/b", "-T f {0}/a -T f {0}/b",
        // What's been read of standard input is gone.
        "-T f {0}/a -T - {0}/b",
    ].flatMap { arguments in
        [false, true].flatMap { isHTTP2 in [false, true].flatMap { isParallel in Loss.allCases.map { Case(arguments: arguments, isHTTP2: isHTTP2, isParallel: isParallel, loss: $0) } } }
    }

    private static func script(_ test: Case) -> Parity.Script {
        let lost: [ScriptedServer.Step], again: [ScriptedServer.Step]
        if test.isHTTP2 {
            lost = [.readHead, .send(HTTP2Script.settings), .readStream(1), .send(HTTP2Script.head(1) + HTTP2Script.data(1, "ok\n")), .readStream(3), .send(HTTP2Script.window)]
            again = [.readHead, .send(HTTP2Script.settings), .readStream(1), .send(HTTP2Script.head(1) + HTTP2Script.data(1, "again\n"))]
        } else {
            lost = [.readRequest, .send(http()), .readRequest]
            again = [.readRequest, .send(http(body: "again\n"))]
        }
        let head = test.isHTTP2 ? HTTP2Script.head(3) : bytes("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n")
        return switch test.loss {
        case .end: [lost + [.close], again]
        case .reset: [lost + [.reset], again]
        case .endAfterHead: [lost + [.send(head), .close], again]
        case .resetAfterHead: [lost + [.send(head), .reset], again]
        case .resetAfterInterim: [lost + [.send(test.isHTTP2 ? HTTP2Script.head(3, 103) : bytes("HTTP/1.1 103 Early Hints\r\n\r\n")), .reset], again]
        }
    }

    @Test(arguments: cases) func lost(_ test: Case) throws {
        let options = "-s -w '%{urlnum}:%{exitcode}:%{http_code}\\n'" + (test.isHTTP2 ? " --http2-prior-knowledge" : "") + (test.isParallel ? " -Z --parallel-max 1" : "")
        let parity = Parity(test.testDescription, "\(options) \(test.arguments)", Self.script(test), input: test.arguments.contains("-T -") ? bytes("some text") : nil, files: ["f": bytes("text")])
        // (On a busy machine curl is still sending now and then when the reset comes, and says 55: that's no answer to what it does with one.)
        var curl = try parity.run(#require(ParityPrograms.curl), timeout: 10000), count = 1
        while curl.exitCode == 55, count < 5 { (curl, count) = try (parity.run(#require(ParityPrograms.curl), timeout: 10000), count + 1) }
        let swurl = try parity.run(#require(ParityPrograms.swurl), timeout: 10000)
        #expect(curl.exitCode != Program.hung)
        if test.isHTTP2, test.loss == .end || test.loss == .endAfterHead {
            // curl never makes a request again after a clean end of HTTP/2 (16), whatever its method, though it does over HTTP/1.1. Here one that can be done
            // twice is; and an answer that stops in the middle is 18, as over HTTP/1.1.
            #expect(curl.exitCode == 16 && curl.connections == [1])
            let isRepeated = test.loss == .end && test.isIdempotent, isWhole = isRepeated && !test.arguments.contains("-T -")
            #expect(swurl.exitCode == (isWhole ? 0 : isRepeated ? 65 : test.loss == .end ? 16 : 18))
            #expect(swurl.connections == [isWhole ? 2 : 1])
            return
        }
        #expect(swurl.exitCode == curl.exitCode)
        #expect(swurl.connections == curl.connections)
        #expect(swurl.text(of: .output) == curl.text(of: .output))
    }
}
