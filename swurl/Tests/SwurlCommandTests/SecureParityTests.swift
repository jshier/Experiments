import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// swurl beside curl over TLS and HTTP/2, against a running Firewalk's TLS port (`mise run test` starts one): the same output, messages,
/// and exit code. (``ParityTests`` covers HTTP/1.1 without one.)
enum SecureParity {
    static let port = ProcessInfo.processInfo.environment["SWURL_FIREWALK_TLS_PORT"].flatMap(UInt16.init) ?? 8443
    static var expiredPort: UInt16 { port + 1 }

    /// A Caddy in front of Firewalk, for HTTP/3.
    static let http3Port = ProcessInfo.processInfo.environment["SWURL_HTTP3_PORT"].flatMap(UInt16.init) ?? 8453

    static let isRunning = answers("-sk", port)
    static let isRunningHTTP3 = answers("-sk --http3-only", http3Port)

    private static func answers(_ options: String, _ port: UInt16) -> Bool {
        let arguments = options.split(separator: " ").map(String.init) + ["-m", "2", "https://127.0.0.1:\(port)/get"]
        guard let curl = ParityPrograms.curl, let result = try? ParityProcess.run(curl, arguments, in: "/tmp", input: nil, environment: [:], timeout: 5000) else {
            return false
        }
        return result.exitCode == 0
    }

    /// `{}` is the server, `{x}` the one with an expired certificate.
    static let cases: [String] = [
        "-sS {}/get", "-sSk {}/get", "-sSik {}/get", "-sSk -I {}/get", "-sSk {x}/get", "-sS {x}/get", "-sSk --http1.1 {}/get", "-sSik --http1.1 {}/get",
        "-sSk --no-alpn -w %{http_version} {}/get", "-sSik -d a=1 {}/post", "-sSk --json {\"a\":1} {}/post", "-sSk -F a=b {}/post",
        "-sSk -T file {}/put", "-sSk -T - {}/put", "-sSk --data-binary @file {}/post", "-sSk --http1.1 -T - {}/put",
        "-sSkL -w %{num_redirects}:%{num_connects}:%{http_version} {}/redirect/3", "-sSkL --max-redirs 1 {}/redirect/3",
        "-sSk -f {}/status/404", "-sSk --fail-with-body {}/status/500", "-sSk --compressed {}/gzip", "-sSk --compressed {}/brotli",
        "-sSk --compressed {}/deflate", "-sSk -H X-A:b -A me -e ref -b c=d {}/headers", "-sSk -H Accept: -H User-Agent: {}/get",
        "-sSk -H Host:other.test {}/get", "-sSk -u user:password {}/basic-auth/user/password", "-sSk {}/basic-auth/user/password",
        "-sSk -X DELETE {}/delete", "-sSk -X PATCH -d x {}/patch", "-sSk -r 0-3 {}/get", "-sSk -G -d a=b {}/get",
        "-sSk -o out -w %{size_download}:%{http_version} {}/bytes/300000", "-sSk --max-filesize 10 {}/bytes/1000",
        "-sSk -I {}/get {}/ip {}/get -w %{num_connects}", "-sSk -m 1 {}/delay/3", "-sSk -H Transfer-Encoding:chunked -d abc {}/post",
        "-sSk -H Connection:close {}/get", "-sSk --request-target /headers {}/get", "-sSk {}/a%20b",
        "-sSk --tlsv1.2 {}/get", "-sSk --tlsv1.3 {}/get", "-sSk --tls-max 1.2 -w %{http_version} {}/get", "-sSk --tls-max default {}/get",
        "-sSk --tls-max 1.4 {}/get", "-sSk --tlsv1.3 --tls-max 1.2 {}/get", "-sSk --tlsv1.2 --tls-max 1.1 {}/get", "-sSk {}/get --tls-max",
    ]

    /// Those about HTTP/3 as well, which nobody chooses by ALPN and which has one version of TLS.
    static let http3Cases = cases.filter { line in !["{x}", "--http1.1", "--no-alpn", "--tls-max"].contains { line.contains($0) } }.map { "--http3-only " + $0 }
}

@Suite(.enabled(if: SecureParity.isRunning, "Firewalk isn't running with TLS (mise run test starts it), or brew's curl isn't there"))
struct SecureParityTests {
    @Test(arguments: SecureParity.cases) func sameOverTLS(_ line: String) throws {
        let curl = try outcome(#require(ParityPrograms.curl), line, SecureParity.port), swurl = try outcome(#require(ParityPrograms.swurl), line, SecureParity.port)
        #expect(swurl == curl)
    }

    @Test(.enabled(if: SecureParity.isRunningHTTP3, "no HTTP/3 server is running (mise run test starts Caddy)"), arguments: SecureParity.http3Cases)
    func sameOverHTTP3(_ line: String) throws {
        // (Caddy sends a head's fields in another order each time.)
        func lines(_ program: String?) throws -> [[String]] {
            try outcome(#require(program), line, SecureParity.http3Port).map { $0.split(separator: "\r\n").map(String.init).sorted() }
        }
        #expect(try lines(ParityPrograms.swurl) == lines(ParityPrograms.curl))
    }

    private func outcome(_ program: String, _ line: String, _ port: UInt16) throws -> [String] {
        let directory = try TemporaryDirectory(prefix: "swurl")
        defer { directory.remove() }
        try Data(repeating: 0x61, count: 200_000).write(to: directory.url.appending(path: "file"))
        let arguments: [String] = line.split(separator: " ").map {
            String($0).replacing("{}", with: "https://127.0.0.1:\(port)").replacing("{x}", with: "https://127.0.0.1:\(SecureParity.expiredPort)")
        }
        let input: [UInt8]? = line.contains("-T -") ? Array(repeating: 0x62, count: 100_000) : nil
        let result = try ParityProcess.run(program, ["-q"] + arguments, in: directory.url.path(percentEncoded: false), input: input,
                                           environment: ["HOME": directory.url.path(percentEncoded: false)], timeout: 20000)
        let out = (try? Data(contentsOf: directory.url.appending(path: "out"))).map { "\($0.count) bytes in out" } ?? "no file"
        return [normalized(String(decoding: result.output, as: UTF8.self)), normalized(String(decoding: result.errors, as: UTF8.self)), out, "\(result.exitCode)"]
    }

    /// Without what differs between two runs of one program, or names it. (Firewalk's JSON has its keys in any order.)
    private func normalized(_ text: String) -> String {
        var text = text.replacing("swurl", with: "curl").replacing(#/curl(\\?)/[0-9.]+/#, with: "UA").replacing(#/date: [^\r\n]*/#, with: "date:")
            .replacing(#/127\.0\.0\.1:[0-9]+"/#, with: "ADDRESS\"").replacing(#/-{20,}[A-Za-z0-9]{22}/#, with: "BOUNDARY")
            .replacing(#/after [0-9]+ /#, with: "after N ").replacing(" or 'curl --manual'", with: "")
            // (Each has its own words for why; the code, and the advice after them, are the same.)
            .replacing(#/\(60\) [^\n]*/#, with: "(60) not trusted")
        if let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"),
           let value = try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any] {
            var value = value
            // Fields as `name: value`, in the order sent.
            if let headers = value["headers"] as? [[String: String]] { value["headers"] = headers.map { "\($0["name"] ?? ""): \($0["value"] ?? "")" } }
            if let sorted = try? JSONSerialization.data(withJSONObject: value, options: .sortedKeys) {
                text.replaceSubrange(start...end, with: String(decoding: sorted, as: UTF8.self))
            }
        }
        return text
    }
}
