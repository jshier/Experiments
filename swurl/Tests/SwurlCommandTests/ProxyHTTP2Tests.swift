import BytesTesting
import BytesTestSupport
import Darwin
import Foundation
import Testing

/// `--proxy-http2`: an `https` proxy that speaks HTTP/2 (Tests/Servers/http2-proxy, on nghttp2 as curl is), in front of a running Firewalk, and
/// proxies that misbehave, written frame by frame: their bytes come from a ``ScriptedServer``, to which that proxy leads with nothing but TLS.
enum ProxyHTTP2 {
    static let port = ProcessInfo.processInfo.environment["SWURL_HTTP2_PROXY_PORT"].flatMap(UInt16.init) ?? 0
    static let plainPort = ProcessInfo.processInfo.environment["SWURL_FIREWALK_PORT"].flatMap(UInt16.init) ?? 8080

    static let isRunning = port != 0 && SecureParity.isRunning && ParityPrograms.curl.map { curl in
        let arguments = ["-sk", "--proxy-insecure", "--proxy-http2", "-x", "https://127.0.0.1:\(port)", "-m", "5", "https://127.0.0.1:\(SecureParity.port)/get"]
        return (try? Program.run(curl, arguments, isWholeEnvironment: true, directory: "/tmp", timeout: .seconds(10)))?.exitCode == 0
    } ?? false

    /// The options for the proxy, reached by a name that says how it's to behave.
    static func options(_ name: String = "a") -> String {
        "--proxy-insecure --proxy-http2 --resolve \(name).localhost:\(port):127.0.0.1 -x https://\(name).localhost:\(port)"
    }

    private static let details = "-w <%{http_code}|%{http_connect}|%{http_version}|%{num_connects}|%{proxy_used}|%{size_header}|%{exitcode}>"

    /// The same as curl. `{X}` is the proxy, `{X:name}` by another name, `{s}` Firewalk, `{h}` without TLS.
    static let cases = [
        // Tunnels: what's shown of them, and what isn't.
        "-sSik {X} {W} {s}/ip", "-sSk -D - -o /dev/null {X} {W} {s}/ip", "-sSik --suppress-connect-headers {X} {W} {s}/ip", "-sSik {X} {W} {s}/ip {s}/ip",
        "-sSi {X} -p {W} {h}/ip {h}/ip", "-sSik {X} --http1.1 {W} {s}/ip {s}/ip", "-sSk {X} --http1.0 {W} {s}/ip", "-sSk {X} --no-alpn {W} {s}/ip",
        // What it's told, and what it says.
        "-sSik {X} --proxy-header a:b --proxy-header User-Agent: {W} {s}/ip", "-sSik {X:refuse} {W} {s}/ip", "-sSk {X:refuse} {s}/ip", "-sSi {X:refuse} {W} {h}/ip",
        "-sSik {X:basic} {W} {s}/ip", "-sSik {X:basic} -U u:p {W} {s}/ip", "-sSik {X:basic} -U u:x {W} {s}/ip", "-sSi {X:basic} -U u:p {W} {h}/ip", "-sSi {X:basic} {W} {h}/ip",
        "-sSk {X} {W} https://127.0.0.1:1/", "-sSk {X} {W} http://127.0.0.1:1/",
        // Requests to the proxy itself are HTTP/2's, whatever version is asked for.
        "-sSi {X} {W} {h}/get", "-sS {X} --http1.1 {W} {h}/get", "-sS {X} --http1.0 {W} {h}/get", "-sS {X} --proxy-header a:b -H Connection:x {W} {h}/get",
        "-sS {X} -d a=1 {W} {h}/post", "-sS {X} -T file {W} {h}/put", "-sSL {X} {W} {h}/redirect-to?url={s}/ip -k", "-sSkL {X} {W} {s}/redirect-to?url={h}/ip",
        // Which server that is goes by the URL, or `--request-target`, whatever `Host` says.
        "-sS {X} -H Host:other.test {W} {h}/get", "-sS {X} -H Host: {W} {h}/get", "-sS {X} -H Host; {W} {h}/get", "-sS {X} --request-target {h}/ip {W} http://a.test/",
        // Bodies through windows of 64 KB, and of 1,000 bytes.
        "-sSk {X} -T file {W} {s}/put", "-sSk {X} -T file --http1.1 {W} {s}/put", "-sSk {X} -T - --http1.1 {W} {s}/put", "-sSk {X:small} -T file --http1.1 {W} {s}/put",
        "-sSk {X:small} -T file {W} {s}/put", "-sS {X:small} -p -T file {W} {h}/put", "-sSk {X:small} --http1.1 --data-binary @file {W} {s}/post", "-sSk {X:small} --http1.1 -F f=@file {W} {s}/post",
        "-sSk {X} -m 1 -o /dev/null {s}/delay/3",
        // Many at once.
        "-sSk {X} -Z -o /dev/null -w %{size_download}/ {s}/bytes/30000?[1-20]", "-sSk {X} -Z --http1.1 -o /dev/null -w %{size_download}/ {s}/bytes/30000?[1-20]",
        "-sS {X} -Z -o /dev/null -w %{size_download}/ {h}/bytes/30000?[1-20]", "-sS {X} -Z -p -o /dev/null -w %{size_download}/ {h}/bytes/30000?[1-20]",
        "-sSk {X:small} -Z --http1.1 -T file -o /dev/null -w %{size_upload}/ {s}/put?[1-5]", "-sSk {X:small} -Z -T file -o /dev/null -w %{size_upload}/ {s}/put?[1-5]",
        "-sSk {X:small} -Z --http1.1 -d @file -o /dev/null -w %{size_upload}/ {s}/post?[1-5]",
        "-sS {X:small} -Z -p -T file -o /dev/null -w %{size_upload}/ {h}/put?[1-5]", "-sS {X:small} -Z -T file -o /dev/null -w %{size_upload}/ {h}/put?[1-5]",
        // The option.
        "-sSik {X} --no-proxy-http2 {W} {s}/ip", "-sSik -p {X} --no-proxy-http2 {W} {h}/ip", "-sSk --proxy-http2 {W} {s}/ip",
    ].map { $0.replacing("{W}", with: details) }

    /// Where it differs on purpose: a line, and what swurl makes of it.
    static let differences: [(line: String, output: String, exitCode: Int32)] = [
        // curl never asks again after a 407 to an HTTP/2 CONNECT (7).
        ("-sk -o /dev/null -w %{http_code}:%{num_connects} {X:digest} --proxy-digest -U u:p {s}/ip", "200:1", 0),
        ("-sk -o /dev/null -w %{http_code}:%{num_connects} {X:digest} --proxy-anyauth -U u:p {s}/ip", "200:1", 0),
        ("-sk -o /dev/null -w %{http_code}:%{num_connects} {X:basic} --proxy-anyauth -U u:p {s}/ip", "200:1", 0),
        ("-sk -o /dev/null -w %{http_code}:%{num_connects} {X:digest} --proxy-digest -U u:x {s}/ip", "000:1", 7),
        // curl has a connection for each request to an http server.
        ("-s -o /dev/null -w %{http_code}:%{num_connects}/ {X} {h}/ip -o /dev/null {h}/ip", "200:1/200:0/", 0),
        ("-s -o /dev/null -w %{http_code}:%{num_connects} {X:digest} --proxy-digest -U u:p {h}/ip", "200:1", 0),
    ]

    // MARK: Scripts

    /// (It has two ends of a head in it.)
    private static let preface: [ScriptedServer.Step] = [.readHead, .readHead]

    private static func connect(_ frames: [UInt8]..., then steps: [ScriptedServer.Step] = [.waitForClose]) -> [ScriptedServer.Step] {
        preface + [.send(HTTP2Script.settings + frames.flatMap(\.self))] + steps
    }

    /// The tunnel's stream opened, the request read, and then this.
    private static func tunnel(_ frames: [UInt8]..., then steps: [ScriptedServer.Step] = [.waitForClose]) -> [ScriptedServer.Step] {
        connect(HTTP2Script.head(1), then: [.readHead, .send(frames.flatMap(\.self))] + steps)
    }

    private static let answer = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", unmeasured = "HTTP/1.1 200 OK\r\n\r\nok"
    private static func window(_ stream: UInt32, _ count: UInt8) -> [UInt8] { HTTP2Script.frame(8, 0, stream, [0, 0, 0, count]) }
    /// SETTINGS with an initial window of 0, and of 65,535.
    private static let closed = HTTP2Script.frame(4, 0, 0, [0, 4, 0, 0, 0, 0]), opened = HTTP2Script.frame(4, 0, 0, [0, 4, 0, 0, 255, 255])
    /// Windows of 4 MB more for the stream and the connection.
    private static let wide = HTTP2Script.frame(8, 0, 1, [0, 64, 0, 0]) + HTTP2Script.frame(8, 0, 0, [0, 64, 0, 0])
    private static let challenge = [("proxy-authenticate", "Digest realm=\"r\", nonce=\"n\"")]

    /// The request is for `http://a.test/`, through a tunnel. Exit codes are curl's, unless a case says otherwise.
    static let scripts: [HTTP2Script] = {
        typealias S = HTTP2Script
        return [
            S("a tunnel", "", [tunnel(S.data(1, answer, ends: false))], exits: 0, "ok"),
            S("in pieces", "", [preface + [.sendInPieces(S.settings + S.head(1, 200, [("a", "b")]), 1), .readHead, .sendInPieces(S.data(1, answer, ends: false), 1), .waitForClose]], exits: 0, "ok"),
            S("padding, pings, empty frames", "", [tunnel(S.frame(6, 0, 0, Array("12345678".utf8)), S.frame(0, 8, 1, [3] + Array(answer.utf8.prefix(20)) + [0, 0, 0]), S.data(1, "", ends: false),
                                                          S.data(1, String(answer.dropFirst(19)), ends: false))], exits: 0, "ok"),
            S("interim heads first", "", [connect(S.head(1, 103, [("a", "b")]), S.head(1), then: [.readHead, .send(S.data(1, answer, ends: false)), .waitForClose])], exits: 0, "ok"),
            S("an answer that comes with the tunnel", "", [connect(S.head(1), S.data(1, answer, ends: false))], exits: 0, "ok"),
            S("204", "", [connect(S.head(1, 204), then: [.readHead, .send(S.data(1, answer, ends: false)), .waitForClose])], exits: 0, "ok"),
            S("a length that means nothing", "", [connect(S.head(1, 200, [("content-length", "3")]), then: [.readHead, .send(S.data(1, answer, ends: false)), .waitForClose])], exits: 0, "ok"),
            S("GOAWAY that leaves the stream", "", [connect(S.goaway(last: 1), S.head(1), then: [.readHead, .send(S.data(1, answer, ends: false)), .waitForClose])], exits: 0, "ok"),
            // No answer.
            S("reset before the head", "", [connect(S.reset(1, 2))], exits: 56),
            S("a refused stream", "", [connect(S.reset(1, 7))], exits: 56),
            S("GOAWAY before the head", "", [connect(S.goaway(last: 0))], exits: 56),
            S("closed before the head", "", [connect(then: [.close])], exits: 7),
            S("101", "", [connect(S.head(1, 101))], exits: 56),
            S("an interim head that ends the stream", "", [connect(S.head(1, 103, ends: true))], exits: 56),
            S("refused", "-i", [connect(S.head(1, 403), S.data(1, "no"))], exits: 7),
            S("silence", "-m 1", [connect()], exits: 28),
            S("silence, --connect-timeout", "--connect-timeout 1", [connect()], exits: 28),
            // (curl: 7, when that's the end of it.)
            S("not HTTP/2", "", [preface + [.send(Array("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n".utf8)), .close]], exits: 56),
            S("a head without end", "", [connect(S.frame(1, 0, 1, [0x08, 3] + Array("200".utf8)), (0..<400).flatMap { _ in S.frame(9, 0, 1, [0, 1, 0x61, 0x7F, 0xE9, 0x06] + [UInt8](repeating: 0x62, count: 1000)) })], exits: 56),
            // (curl waits for ever.)
            S("DATA before the head", "", [connect(S.data(1, "x", ends: false), S.head(1))], exits: 56),
            // What becomes of the stream.
            S("reset right after the head", "", [connect(S.head(1), S.reset(1, 8))], exits: 56),
            S("reset instead of an answer", "", [tunnel(S.reset(1, 8))], exits: 56),
            S("reset in the answer", "", [tunnel(S.data(1, unmeasured, ends: false), S.reset(1, 8))], exits: 56, "ok"),
            S("reset without an error in the answer", "", [tunnel(S.data(1, unmeasured, ends: false), S.reset(1, 0))], exits: 0, "ok"),
            S("reset without an error instead of an answer", "", [tunnel(S.reset(1, 0))], exits: 56),
            S("the connection closed in the answer", "", [tunnel(S.data(1, unmeasured, ends: false), then: [.close])], exits: 56, "ok"),
            // (curl waits for ever.)
            S("the stream's end is the answer's", "", [tunnel(S.data(1, unmeasured))], exits: 0, "ok"),
            S("the stream's end instead of an answer", "", [tunnel(S.data(1, ""))], exits: 52),
            S("the stream's end in the answer", "", [tunnel(S.data(1, String(answer.dropLast())))], exits: 18, "o"),
            S("a head that ends the stream", "", [connect(S.head(1, ends: true))], exits: 52),
            S("trailers", "", [tunnel(S.data(1, unmeasured, ends: false), S.frame(1, 5, 1, [0, 1, 0x74, 1, 0x31]))], exits: 56, "ok"),
            S("frames that are none", "", [tunnel(S.frame(6, 0, 0, [1, 2, 3]))], exits: 16),
            // Windows.
            S("a window opened by SETTINGS", "", [connect(closed, S.head(1), then: [.send(opened), .readHead, .send(S.data(1, answer, ends: false)), .waitForClose])], exits: 0, "ok"),
            S("a window opened a byte at a time", "", [connect(closed, S.head(1), then: (0..<200).map { _ in .send(window(1, 1)) } + [.send(S.data(1, answer, ends: false)), .waitForClose])], exits: 0, "ok"),
            S("a window never opened", "-m 1", [connect(closed, S.head(1))], exits: 28),
            S("a window never opened, for a body", "-m 1 -T large", [tunnel()], exits: 28),
            S("a body refused while its window is shut", "-T large", [tunnel(S.data(1, "HTTP/1.1 413 No\r\nContent-Length: 2\r\n\r\nno", ends: false))], exits: 0, "no"),
            S("a body whose window stays shut, and the stream reset", "-T large", [tunnel(S.reset(1, 8))], exits: 56),
            // An answer before the body is out: the rest is still sent, whether or not the server's half is over.
            S("a success while a body's window is shut", "-T large", [tunnel(S.data(1, answer, ends: false), then: [.send(wide), .read(3_000_000), .waitForClose])], exits: 0, "ok"),
            S("the server's end while a body's window is shut", "-T large", [tunnel(S.data(1, answer), then: [.send(wide), .read(3_000_000), .waitForClose])], exits: 0, "ok"),
            S("the server's end, and the proxy's", "-T large", [tunnel(S.data(1, answer), then: [.close])], exits: 56, "ok"),
            // Something for the client alone isn't what it waits for.
            S("Expect ignored, and a ping", "-T large -H Expect:100-continue --expect100-timeout 0.1",
              [tunnel(S.frame(6, 0, 0, Array("12345678".utf8)), then: [.read(60000), .send(S.data(1, "HTTP/1.1 413 No\r\nContent-Length: 2\r\n\r\nno", ends: false)), .waitForClose])], exits: 0, "no"),
            // Asked again on the same connection (curl: 7).
            S("who's asking", "--proxy-digest -U u:p", [connect(S.head(1, 407, challenge), then: [.send(S.data(1, "no") + S.head(3)), .readHead, .send(S.data(3, answer, ends: false)), .waitForClose])], exits: 0, "ok"),
            // Between two requests.
            S("two requests", "-w %{num_connects} http://a.test/", [tunnel(S.data(1, answer, ends: false), then: [.readHead, .send(S.data(1, answer, ends: false)), .waitForClose])], exits: 0, "ok1ok0"),
            S("the stream ends between them", "-w %{num_connects} http://a.test/", [tunnel(S.data(1, answer)), tunnel(S.data(1, answer, ends: false))], exits: 0, "ok1ok1"),
            S("something said between them", "-w %{num_connects} http://a.test/", [tunnel(S.data(1, answer, ends: false), S.data(1, "HTTP/1.1 200", ends: false)), tunnel(S.data(1, answer, ends: false))],
              exits: 0, "ok1ok1"),
        ]
    }()
}

@Suite(.enabled(if: ProxyHTTP2.isRunning, "no HTTP/2 proxy or Firewalk is running (mise run test starts them, the first with brew's node)"))
struct ProxyHTTP2Tests {
    @Test(arguments: ProxyHTTP2.cases) func same(_ line: String) throws {
        let curl = try outcome(#require(ParityPrograms.curl), line), swurl = try outcome(#require(ParityPrograms.swurl), line)
        #expect(swurl == curl)
    }

    @Test(arguments: ProxyHTTP2.differences.indices) func different(_ index: Int) throws {
        let (line, output, exitCode) = ProxyHTTP2.differences[index]
        #expect(try outcome(#require(ParityPrograms.swurl), line) == [output, "", "\(exitCode)"])
    }

    /// Alone, and with the loop that has many at once.
    @Test(arguments: ProxyHTTP2.scripts, ["", "-Z "]) func outcome(_ script: HTTP2Script, _ prefix: String) throws {
        // (Two at once are two connections.)
        guard prefix.isEmpty || !script.arguments.contains("http://") else { return }
        let parity = Parity(script.testDescription, "-s \(prefix)-p \(ProxyHTTP2.options("p{p0}")) \(script.arguments) http://a.test/", script.connections,
                            files: ["large": [UInt8](repeating: 0x61, count: 3_000_000)])
        let outcome = try parity.run(#require(ParityPrograms.swurl), timeout: 10000)
        #expect(outcome.exitCode == script.exitCode)
        #expect(String(decoding: outcome.output, as: UTF8.self) == script.output)
    }

    private func outcome(_ program: String, _ line: String) throws -> [String] {
        let directory = try TemporaryDirectory(prefix: "swurl")
        defer { directory.remove() }
        try Data((0..<25000).flatMap { String(10_000_000 + $0).utf8 }).write(to: directory.url.appending(path: "file"))
        var filled = line.replacing("{X}", with: ProxyHTTP2.options()).replacing("{s}", with: "https://127.0.0.1:\(SecureParity.port)").replacing("{h}", with: "http://127.0.0.1:\(ProxyHTTP2.plainPort)")
        filled = filled.replacing(#/\{X:([a-z]+)\}/#) { ProxyHTTP2.options(String($0.1)) }
        let input: [UInt8]? = line.contains("-T -") ? Array(repeating: 0x62, count: 100_000) : nil
        let folder = directory.url.path(percentEncoded: false)
        let result = try Program.run(program, ["-q"] + filled.split(separator: " ").map(String.init), environment: ["HOME": folder], isWholeEnvironment: true, input: input, directory: folder, timeout: .seconds(20))
        return [normalized(result.output), normalized(result.errors), "\(result.exitCode)"]
    }

    /// Without the ports, the time, and the program's name.
    private func normalized(_ text: String) -> String {
        var text = text.replacing("swurl", with: "curl").replacing(#/curl(\\?)/[0-9.]+/#, with: "UA").replacing(#/date: [^\r\n]*/#.ignoresCase(), with: "date:")
            .replacing(#/127\.0\.0\.1:[0-9]+/#, with: "ADDRESS").replacing(#/after [0-9]+ /#, with: "after N ").replacing(#/-{20,}[A-Za-z0-9]{22}/#, with: "BOUNDARY")
        // (Firewalk's JSON has an object's keys in any order.)
        if let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), let value = try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)),
           let sorted = try? JSONSerialization.data(withJSONObject: value, options: .sortedKeys) {
            text.replaceSubrange(start...end, with: String(decoding: sorted, as: UTF8.self))
        }
        return text
    }
}
