import BytesTesting
import SwurlCommand
import SwurlCore
import Testing

/// Several streams on one connection to servers that misbehave. The requests leave together, with the preface, so a script can answer them all at once.
@Suite struct ParallelHTTP2Tests {
    private typealias Script = HTTP2Script
    // What one read brought is written before what `-w` says of it. (Three URLs, not a glob: `%{urlnum}` tells them apart.)
    private static let shown = "-w ' %{urlnum}:%{exitcode}:%{http_code}\\n'"

    private static func ok(_ stream: UInt32, _ text: String) -> [UInt8] { Script.head(stream) + Script.data(stream, text) }

    static let cases: [HTTP2Script] = [
        Script("three streams", "", [Script.answer(ok(1, "a"), ok(3, "b"), ok(5, "c"))], exits: 0, "abc 0:0:200\n 1:0:200\n 2:0:200\n"),
        Script("in another order", "", [Script.answer(ok(5, "c"), ok(3, "b"), ok(1, "a"))], exits: 0, "cba 2:0:200\n 1:0:200\n 0:0:200\n"),
        Script("interleaved", "", [Script.answer(Script.head(1), Script.head(3), Script.data(1, "a", ends: false), ok(5, "c"), Script.data(3, "b"), Script.data(1, "d"))],
               exits: 0, "adbc 2:0:200\n 1:0:200\n 0:0:200\n"),
        Script("one refused, asked again on another connection", "", [Script.answer(Script.reset(3, 7), ok(1, "a"), ok(5, "c"), Script.goaway(last: 5)), Script.answer(ok(1, "b"))],
               exits: 0, "ac 0:0:200\n 2:0:200\nb 1:0:200\n"),
        Script("a farewell that leaves two out", "", [Script.answer(Script.goaway(last: 1), ok(1, "a")), Script.answer(ok(1, "b"), ok(3, "c"))],
               exits: 0, "a 0:0:200\nbc 1:0:200\n 2:0:200\n"),
        Script("one reset in the middle", "", [Script.answer(Script.head(3), Script.data(3, "x", ends: false), Script.reset(3, 2), ok(1, "a"), ok(5, "c"))],
               exits: 92, "xac 1:92:200\n 0:0:200\n 2:0:200\n"),
        Script("one shorter than announced", "", [Script.answer(Script.head(1, 200, [("content-length", "3")]), Script.data(1, "a"), ok(3, "b"), ok(5, "c"))],
               exits: 92, "abc 0:92:200\n 1:0:200\n 2:0:200\n"),
        Script("one too large", "--max-filesize 1", [Script.answer(ok(1, "ab"), ok(3, "b"), ok(5, "c"))], exits: 63, "abc 0:63:200\n 1:0:200\n 2:0:200\n"),
        Script("one an error", "-f", [Script.answer(Script.head(1, 404) + Script.data(1, "no"), ok(3, "b"), ok(5, "c"))], exits: 22, "bc 0:22:404\n 1:0:200\n 2:0:200\n"),
        Script("closed with all three begun", "", [Script.answer(Script.head(1), Script.head(3), Script.head(5), then: [.close])],
               exits: 18, " 0:18:200\n 1:18:200\n 2:18:200\n"),
        // The first on a new connection isn't asked again (as by itself); the others are.
        Script("closed with nothing begun", "", [Script.answer(then: [.close]), Script.answer(ok(1, "b"), ok(3, "c"))], exits: 16, " 0:16:000\nbc 1:0:200\n 2:0:200\n"),
        Script("closed with nothing begun, not to be done twice", "-X POST", [Script.answer(then: [.close])], exits: 16, " 0:16:000\n 1:16:000\n 2:16:000\n"),
        // (curl makes one of the two again, whichever saw the reset, and the other 16.)
        Script("reset with nothing begun", "", [[.readHead, .readStream(5), .reset], Script.answer(ok(1, "b"), ok(3, "c"))], exits: 56, " 0:56:000\nbc 1:0:200\n 2:0:200\n"),
        Script("reset with nothing begun, not to be done twice", "-X POST", [[.readHead, .readStream(5), .reset]], exits: 56, " 0:56:000\n 1:56:000\n 2:56:000\n"),
        Script("a broken frame", "", [Script.answer(ok(1, "a"), Script.frame(7, 0, 0, [0]))], exits: 16, "a 0:0:200\n 1:16:000\n 2:16:000\n"),
        Script("a frame for a stream nobody opened", "", [Script.answer(ok(9, "x"))], exits: 16, " 0:16:000\n 1:16:000\n 2:16:000\n"),
        Script("bodies answered early, and not wanted", "-T large", [
            Script.answer(Script.head(1, 200, ends: true), Script.reset(1, 0), Script.head(3, 200, ends: true), Script.reset(3, 0), Script.head(5, 200, ends: true), Script.reset(5, 0)),
        ], exits: 0, " 0:0:200\n 1:0:200\n 2:0:200\n"),
        Script("--fail-early", "-f --fail-early", [Script.answer(Script.head(3, 404) + Script.data(3, "no"))], exits: 22, " 1:22:404\n 0:42:000\n 2:42:000\n"),
        Script("always refused: not for ever", "", Array(repeating: Script.answer(Script.reset(1, 7), Script.reset(3, 7), Script.reset(5, 7), Script.goaway(last: 5)), count: 18),
               exits: 92, " 0:92:000\n 1:92:000\n 2:92:000\n"),
        // (curl gives up on those refused too often.)
        Script("one request a connection", "{0}/a {0}/b {0}/c {0}/d {0}/e", (0..<8).map { _ in Script.answer(Script.goaway(last: 1), ok(1, "a")) },
               exits: 0, (0..<8).map { "a \($0):0:200\n" }.joined()),
    ]

    @Test(arguments: cases) func outcome(_ script: HTTP2Script) throws {
        let uploads = script.arguments.contains("-T") ? 3 : 1
        let urls = uploads == 1 ? "{0}/1 {0}/2 {0}/3" : "{0}/1 -T large {0}/2 -T large {0}/3"
        let parity = Parity(script.testDescription, "-sZ --http2-prior-knowledge \(Self.shown) \(script.arguments) \(urls)", script.connections,
                            files: ["large": [UInt8](repeating: 0x61, count: 3_000_000)])
        let outcome = try parity.run(#require(ParityPrograms.swurl), timeout: 10000)
        #expect(outcome.exitCode == script.exitCode)
        #expect(String(decoding: outcome.output, as: UTF8.self) == script.output)
    }
}

@Suite struct ParallelMeterTests {
    private func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

    /// The lines are curl 8.24.0's.
    @Test func lines() {
        var meter = ParallelMeter(started: 0)
        meter.update(ParallelProgress(transfers: [], runningCount: 1, startedCount: 2), now: 0)
        #expect(text(meter.output) == "DL% UL%  Dled  Uled  Xfers  Live Total     Current  Left    Speed\n"
            + "\r--  --      0     0     2     1                                 0      ")
        var info = TransferInfo()
        info.downloaded = 26
        info.expectedDownload = 26
        meter.add(info)
        meter.update(ParallelProgress(transfers: [], runningCount: 0, startedCount: 2), now: 1_000_000, isFinal: true)
        #expect(text(meter.output) == "\r100 --     26     0     2     0                             26000     \n")
    }

    @Test(arguments: [(99_999, "99999"), (100_000, "97.6k"), (102_400, " 100k"), (10_239_999, "9999k"), (10_240_000, " 9.7M"), (104_857_600, " 100M")])
    func sizes(count: Int, expected: String) {
        var meter = ParallelMeter(started: 0), info = TransferInfo()
        info.downloaded = count
        meter.add(info)
        meter.update(ParallelProgress(transfers: [], runningCount: 0, startedCount: 1), now: 1)
        #expect(text(meter.output).split(separator: "\r").last!.dropFirst(8).prefix(5) == expected[...])
    }

    @Test(arguments: [(5, "00:00:05"), (3_725, "01:02:05"), (400_000, "  4d 15h"), (100_000_000, " 38m 17d"), (3_200_000_000, "    101y")])
    func times(seconds: Int, expected: String) {
        var meter = ParallelMeter(started: 0)
        meter.update(ParallelProgress(transfers: [], runningCount: 0, startedCount: 1), now: UInt64(seconds) * 1_000_000_000)
        #expect(text(meter.output).dropLast(6 + 5 + 10).suffix(8) == expected[...])
    }
}
