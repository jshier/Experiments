import BytesQUICTestSupport
import BytesTesting
import BytesTestSupport
import Testing

/// `--tls-earlydata` over HTTP/3 against servers that take it, or don't, or say other things than before: two requests, the second with the first's ticket.
@Suite struct EarlyHTTP3ScriptTests {
    fileprivate typealias Step = ScriptedQUICServer.Step

    private static let head: [UInt8] = [1, 6, 0, 0, 0xD9, 0x54, 1, 0x32], answer = head + [0, 2, 0x6F, 0x6B]
    /// The control stream, with a limit for a request's fields.
    private static func settings(_ limit: UInt8) -> Step { .send([0, 4, 3, 6, 0x40 | limit, 0], on: 3, isFinal: false) }
    /// An answer that ends the connection with it.
    private static let last = Step.frames([0x0B, 0, UInt8(answer.count)] + answer + [0x1D, 0x41, 0, 0])

    fileprivate func run(
        _ options: ScriptedQUICServer.Options, limits: [UInt8] = [8, 8], answersLast: Bool = true, arguments: String = ""
    ) throws -> (exitCode: Int32, output: [String], seen: [ScriptedQUICServer.Connection]) {
        var scripts = limits.map { [Self.settings($0), .giveTicket, .waitForRequestEnd, .waitForDelivery, Self.last] }
        if !answersLast { scripts[1].removeLast() }
        let server = try ScriptedQUICServer(scripts, options: options), url = "https://127.0.0.1:\(server.port)/"
        let line = "-q -sSk --http3-only --tls-earlydata \(arguments) -w ,%{tls_earlydata}, \(url) \(url)"
        let result = try Program.run(#require(ParityPrograms.swurl), line.split(separator: " ").map(String.init), isWholeEnvironment: true, directory: "/tmp", timeout: .seconds(10))
        return (result.exitCode, result.output.split(separator: ",").map(String.init), server.stop())
    }

    @Test(arguments: ["", "-Z --parallel-max 1"]) func taken(_ arguments: String) throws {
        let (exitCode, output, seen) = try run(ScriptedQUICServer.Options(), arguments: arguments)
        #expect(exitCode == 0 && output.count == 4 && output[0] == "ok" && output[1] == "0" && output[2] == "ok")
        #expect(try #require(output.last.flatMap { Int($0) }) > seen[1].request.count)
        #expect(seen.map { $0.earlyPacketCount > 0 } == [false, true] && seen[0].request == seen[1].request)
    }

    /// Refused, by a server that goes on with the session or has never heard of it: the same request once more, by the limits of now.
    @Test(arguments: [ScriptedQUICServer.Options.EarlyData.refused, .forgotten], ["", "-Z --parallel-max 1"])
    func refused(_ earlyData: ScriptedQUICServer.Options.EarlyData, _ arguments: String) throws {
        var options = ScriptedQUICServer.Options()
        (options.earlyData, options.streamWindow, options.laterStreamWindow) = (earlyData, 1000, 500)
        let (exitCode, output, seen) = try run(options, limits: [8, 4], arguments: arguments)
        #expect(exitCode == 0 && output.count == 4 && output[2] == "ok" && output[3].hasPrefix("-"))
        #expect(seen.count == 2 && seen[1].earlyPacketCount > 0 && seen[0].request == seen[1].request && seen[1].isRequestComplete)
    }

    /// Taken, by a server that then allows less than what it was sent by.
    @Test func reducedSettings() throws {
        let (exitCode, _, seen) = try run(ScriptedQUICServer.Options(), limits: [8, 4], answersLast: false)
        #expect(exitCode == 95)
        #expect(seen.count == 2 && seen[1].closeCode == 0x109)
    }

    @Test func reducedLimits() throws {
        var options = ScriptedQUICServer.Options()
        (options.streamWindow, options.laterStreamWindow) = (1000, 999)
        let (exitCode, _, seen) = try run(options)
        // (The client says at each level that it closes, and the server may have forgotten the connection when it hears the last of that: another to it, without a request.)
        let asked = seen.filter(\.isRequestComplete)
        #expect(exitCode != 0 && asked.count == 2)
        #expect(asked.last?.closeCode == 0x0A)
    }

    /// A body waits for the handshake.
    @Test func body() throws {
        let (exitCode, output, seen) = try run(ScriptedQUICServer.Options(), arguments: "-d a=b")
        #expect(exitCode == 0 && output == ["ok", "0", "ok", "0"] && seen.allSatisfy { $0.earlyPacketCount == 0 })
    }
}

/// In real time: a second.
@Suite(.bulk) struct EndlessHandshakeBulkTests {
    /// The handshake with the early data never ends, though the server acknowledges all of it: the request is made again on another connection, without.
    @Test(arguments: ["", "-Z --parallel-max 1"]) func isLeft(_ arguments: String) throws {
        var options = ScriptedQUICServer.Options()
        options.endlessHandshake = 1
        let (exitCode, output, seen) = try EarlyHTTP3ScriptTests().run(options, limits: [8, 8, 8], arguments: arguments)
        #expect(exitCode == 0 && output.count == 4 && output[2] == "ok")
        #expect(seen.map { $0.earlyPacketCount > 0 } == [false, true, false])
        #expect(seen.last?.request == seen.first?.request)
    }
}
