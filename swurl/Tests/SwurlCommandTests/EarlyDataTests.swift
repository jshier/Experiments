import BytesTestSupport
import Foundation
import Testing

private let earlyDataPort = ProcessInfo.processInfo.environment["SWURL_EARLY_DATA_PORT"].flatMap(UInt16.init)

/// `--tls-earlydata` against an nginx that takes it (`Tests/Servers/early-data`), beside brew's curl.
@Suite(.enabled(if: earlyDataPort != nil && ParityPrograms.curl != nil, "nginx isn't running (mise run test starts it), or brew's curl isn't there"))
struct EarlyDataTests {
    private func run(_ program: String?, _ line: String) throws -> String {
        // (-4: macOS keeps a record for good of every connected IPv6 UDP socket that was refused, as at ::1, where nginx isn't.)
        let port = try #require(earlyDataPort), line = "-q -sSk -4 " + line.replacing("{}", with: "https://localhost:\(port)").replacing("{-}", with: "https://localhost:\(port + 1)")
        let result = try Program.run(#require(program), line.split(separator: " ").map(String.init), isWholeEnvironment: true, directory: "/tmp", timeout: .seconds(20))
        #expect(result.errors.isEmpty)
        return result.output
    }

    /// Whether it says so in one of three runs: nginx calls a request early only if it reads it before the handshake's end, and when it's busy it has both at once (1 in 100 with twelve clients).
    private func says(_ line: String, _ isExpected: (String) -> Bool) throws -> Bool {
        var outputs: [String] = []
        for _ in 0..<3 {
            try outputs.append(run(ParityPrograms.swurl, line))
            if isExpected(outputs[outputs.count - 1]) { return true }
        }
        Issue.record("\(outputs)")
        return false
    }

    /// What the server saw of it. Where swurl sends none, curl doesn't either. (Where both do, curl now and then makes another connection for it.)
    @Test(arguments: ["--http1.1", "--http2", "--http1.1 -m 10", "--http1.1 -I", "--http2 -I", "--http2 -X OPTIONS", "--http1.1 --no-sessionid", "--http1.1 --no-alpn", "--http2 --tlsv1.3",
                      "--http3-only", "--http3", "--http3-only -I", "--http3-only -m 10", "--http3-only --no-sessionid"])
    func taken(_ options: String) throws {
        let line = "--tls-earlydata \(options) -w %{http_code},%{tls_earlydata},%header{early}, {}/last {}/last {}/last"
        let isSent = !options.contains("--no-")
        #expect(try says(line) { $0.split(separator: ",").count(where: { $0 == "1" }) == (isSent ? 2 : 0) })
        // (Over HTTP/3 curl fails now and then when a server is done with a connection.)
        if !isSent, !options.contains("--http3") { #expect(try !run(ParityPrograms.curl, line).split(separator: ",").contains("1")) }
    }

    /// TLS 1.2's sessions: each connection after the first goes on with one, unless it's judged by other rules, or isn't to.
    @Test(arguments: ["", "--http2", "--tls-earlydata", "-Z --parallel-max 1"]) func olderSessions(_ options: String) throws {
        let line = "\(options) --tls-max 1.2 -w %{http_code}:%{num_connects}:%header{resumed},"
        #expect(try run(ParityPrograms.swurl, "\(line) {}/last {}/last {}/last") == "GET\n200:1:.,GET\n200:1:r,GET\n200:1:r,")
        #expect(try run(ParityPrograms.swurl, "\(line) --no-sessionid {}/last {}/last") == "GET\n200:1:.,GET\n200:1:.,")
        if options.isEmpty {
            #expect(try run(ParityPrograms.swurl, "\(line) {}/last --next -sSk --tls-max 1.2 --tlsv1.2 -w %header{resumed} --ciphers ECDHE-ECDSA-AES256-GCM-SHA384 {}/last") == "GET\n200:1:.,GET\n.")
        }
    }

    /// The same with `-Z`: one after the other, each on a connection of its own; and side by side, where a few find a ticket.
    @Test(arguments: ["--http1.1", "--http2", "--http3-only"]) func parallel(_ version: String) throws {
        let line = "-Z --parallel-max 1 --tls-earlydata \(version) -w %{http_code}:%{num_connects}:%header{early},"
        #expect(try says("\(line) {}/last {}/last {}/last") { $0 == "GET\n200:1:,GET\n200:1:1,GET\n200:1:1," })
        // 425: again after the handshake; a server that wants another key exchange; and what isn't safe.
        #expect(try says("\(line) {}/last {}/early") { $0 == "GET\n200:1:,GET\n200:2:," })
        #expect(try run(ParityPrograms.swurl, "\(line) {-}/last {-}/last") == "GET\n200:1:,GET\n200:1:,")
        #expect(try run(ParityPrograms.swurl, "\(line) -d a=b {}/last {}/last") == "POST\n200:1:,POST\n200:1:,")
    }

    /// A server that stops answering over HTTP/3 before a request that went early gets there: it's made again over HTTP/2, on the connection another request made meanwhile.
    @Test func fallsBack() throws {
        let port = try #require(earlyDataPort), gates = ScriptedServer.Gates(), filler = try ScriptedServer(gates: gates)
        let relay = try DatagramRelay(from: port + 8, to: port, clients: 1) { gates.open(0) }
        defer { relay.stop() }
        filler.start([[.readRequest, .wait(0), .send(Array("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8)), .waitForClose]])
        let url = "https://localhost:\(port + 8)/last", report = "-o /dev/null -w %{http_version}:%{http_code},"
        // (The second lets the third wait for the first, and ends once the third has gone early.)
        let line = "-q -4 -Z --parallel-max 2 -sSk -m 10 --tls-earlydata --http3 \(report) \(url) --next -sS -m 10 \(report) http://127.0.0.1:\(filler.port)/"
            + " --next -sSk -4 -m 10 --tls-earlydata --http3 \(report) \(url) --next -sSk -4 -m 10 --http2 \(report) -o /dev/null \(url) \(url)"
        let result = try Program.run(#require(ParityPrograms.swurl), line.split(separator: " ").map(String.init), isWholeEnvironment: true, directory: "/tmp", timeout: .seconds(20))
        _ = filler.stop()
        #expect(result.exitCode == 0 && result.errors.isEmpty, "\(result.errors)")
        #expect(result.output.split(separator: ",").sorted() == ["1.1:200", "2:200", "2:200", "2:200", "3:200"])
    }

    @Test func manyParallel() throws {
        let urls = String(repeating: "{}/last ", count: 40)
        let output = try run(ParityPrograms.swurl, "-Z --parallel-max 5 --tls-earlydata --http1.1 -w %{http_code}:%header{early}, \(urls)").split(separator: ",")
        // (Bodies come as they come.)
        #expect(output.count == 40 && output.allSatisfy { $0.contains("200:") } && output.contains { $0.hasSuffix("200:1") })
    }

    /// What does something, or has a body, waits for the handshake, unlike curl's; and nothing goes early that wasn't asked to.
    @Test(arguments: ["--tls-earlydata -d a=b", "--tls-earlydata -X DELETE", "--tls-earlydata -X FETCH", "--tls-earlydata -d a -G -X POST", "--tls-earlydata --no-tls-earlydata", "",
                      // (Chunks that the user announced, the last of them alone.)
                      "--tls-earlydata -H Transfer-Encoding:chunked", "-Z --parallel-max 1 --tls-earlydata -H Transfer-Encoding:chunked"])
    func notSent(_ options: String) throws {
        #expect(try !run(ParityPrograms.swurl, "\(options) --http1.1 -o /dev/null -o /dev/null -w %{tls_earlydata}:%header{early}, {}/last {}/last").contains("1"))
    }

    /// A HelloRetryRequest refuses it: the same bytes again on the same connection, as curl does.
    @Test(arguments: ["--http1.1", "--http2", "--http3-only"]) func leftAside(_ version: String) throws {
        let line = "--tls-earlydata \(version) -w %{http_code}:%{num_connects}:%{tls_earlydata}:%header{early}, {-}/last {-}/last {-}/last"
        let sizes = try run(ParityPrograms.swurl, line).split(separator: ",").map { $0.split(separator: ":", omittingEmptySubsequences: false).dropFirst(2).first ?? "" }
        #expect(sizes.count == 3 && sizes[0] == "0" && sizes[1].hasPrefix("-") && sizes[2] == sizes[1])
        #expect(try run(ParityPrograms.swurl, line).split(separator: ",").allSatisfy { $0.hasPrefix("GET\n200:1:") && $0.hasSuffix(":") })
    }

    /// Asked for a sign that it's really there, by a server that takes early data all the same.
    @Test func retry() throws {
        let url = try "https://127.0.0.1:\(#require(earlyDataPort) + 2)/last"
        #expect(try says("--tls-earlydata --http3-only -w %{http_code}:%{num_connects}:%header{early}, \(url) \(url)") { $0 == "GET\n200:1:,GET\n200:1:1," })
    }

    /// The first answer is nothing to `-f` and `-C` either.
    @Test func tooEarlyForOptions() throws {
        #expect(try says("--tls-earlydata --http1.1 -f -w %{http_code}:%{num_connects}, {}/last {}/early") { $0 == "GET\n200:1,GET\n200:2," })
    }

    /// 425: the same again, after the handshake, and nothing of the first answer's body.
    @Test(arguments: ["--http1.1", "--http2", "--http3-only"]) func tooEarly(_ version: String) throws {
        #expect(try says("--tls-earlydata \(version) -w %{http_code}:%{num_connects}, {}/last {}/early") { $0 == "GET\n200:1,GET\n200:2," })
        // One that didn't go early gets its 425, if a server says so, as any other answer: here it doesn't.
        #expect(try run(ParityPrograms.swurl, "\(version) -w %{http_code}:%{num_connects}, {}/last {}/early") == "GET\n200:1,GET\n200:1,")
    }
}
