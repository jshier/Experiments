import BytesTesting
import BytesTestSupport
import Darwin
import Foundation
import Testing

/// swurl beside curl over TLS and HTTP/2, against a running Firewalk's TLS port (`mise run test` starts one): the same output, messages,
/// and exit code. (``ParityTests`` covers HTTP/1.1 without one.)
enum SecureParity {
    static let port = ProcessInfo.processInfo.environment["SWURL_FIREWALK_TLS_PORT"].flatMap(UInt16.init) ?? 8443
    static var expiredPort: UInt16 { port + 1 }

    /// A Caddy in front of Firewalk, for HTTP/3.
    static let http3Port = ProcessInfo.processInfo.environment["SWURL_HTTP3_PORT"].flatMap(UInt16.init) ?? 8453

    /// An `https` proxy (Tests/Servers/secure-proxy), and the root it's trusted by.
    static let proxyPort = ProcessInfo.processInfo.environment["SWURL_SECURE_PROXY_PORT"].flatMap(UInt16.init) ?? 8456
    static let proxyRoot = ProcessInfo.processInfo.environment["SWURL_SECURE_PROXY_ROOT"] ?? ""
    static let isRunningProxy = !proxyRoot.isEmpty && answers("-sk --proxy-insecure -x https://127.0.0.1:\(proxyPort)", port)

    static let isRunning = answers("-sk", port)
    static let isRunningHTTP3 = answers("-sk --http3-only", http3Port)

    private static func answers(_ options: String, _ port: UInt16) -> Bool {
        let arguments = options.split(separator: " ").map(String.init) + ["-m", "2", "https://127.0.0.1:\(port)/get"]
        guard let curl = ParityPrograms.curl, let result = try? Program.run(curl, arguments, isWholeEnvironment: true, directory: "/tmp", timeout: .seconds(5)) else {
            return false
        }
        return result.exitCode == 0
    }

    /// `{}` is the server, `{x}` the one with an expired certificate.
    static let cases: [String] = [
        // What's offered.
        "-sSk --ciphers nonsense {}/get", "-sSk --ciphers : {}/get", "-sSk --ciphers ALL:!ALL {}/get", "-sSk --ciphers nonsense --tlsv1.3 {}/get",
        "-sSk --ciphers foo:AES128 {}/get", "-sSk --tls13-ciphers nonsense {}/get", "-sSk --tls13-ciphers : {}/get", "-sSk --tls13-ciphers nonsense --tls-max 1.2 {}/get",
        "-sSk --tls13-ciphers foo:tls_aes_128_gcm_sha256 {}/get", "-sSk --tls13-ciphers TLS_CHACHA20_POLY1305_SHA256 {}/get", "-sSk --curves nonsense {}/get",
        "-sSk --curves P-256:foo {}/get", "-sSk --curves : {}/get", "-sSk --curves ?foo:X25519 {}/get", "-sSk --curves p-256 {}/get", "-sSk --curves PRIME256V1:P-384 {}/get",
        "-sSk --curves X25519MLKEM768 {}/get", "-sSk --curves DEFAULT:-X25519MLKEM768 {}/get", "-sSk --sigalgs ecdsa+sha256 {}/get", "-sSk --sigalgs ECDSA_SECP256R1_SHA256:RSA+SHA256 {}/get", "-sk -w %{exitcode} --sigalgs ed25519 {}/get", "-sSk --sigalgs foo {}/get",
        "-sSk --sigalgs ?foo {}/get", "-sSk --sigalgs ?foo:DSA+SHA256:ECDSA+SHA256 {}/get", "-sSk --sigalgs ECDSA+SHA256: {}/get", "-sk -w %{exitcode} --sigalgs ECDSA+SHA1 {}/get",
        "-sSk --tls-max 1.2 --sigalgs ECDSA+SHA384 {}/get", "-sk -w %{exitcode} --tls-max 1.2 --sigalgs RSA+SHA256 {}/get", "-sSk --sigalgs",
        "-sSk --ciphers", "-sSk --curves", "-sSk --tls13-ciphers",
        "-sS {}/get", "-sSk {}/get", "-sSik {}/get", "-sSk -I {}/get", "-sSk {x}/get", "-sS {x}/get", "-sSk --http1.1 {}/get", "-sSik --http1.1 {}/get",
        "-sSk --no-alpn -w %{http_version} {}/get", "-sSik -d a=1 {}/post", "-sSk --json {\"a\":1} {}/post", "-sSk -F a=b {}/post",
        "-sSk -T file {}/put", "-sSk -F a=b -F f=@file -F c=d {}/post", "-sSk -T - {}/put", "-sSk --data-binary @file {}/post", "-sSk --http1.1 -T - {}/put",
        "-sSkL -w %{num_redirects}:%{num_connects}:%{http_version} {}/redirect/3", "-sSkL --max-redirs 1 {}/redirect/3",
        "-sSk -f {}/status/404", "-sSk --fail-with-body {}/status/500", "-sSk --compressed {}/gzip", "-sSk --compressed {}/brotli",
        "-sSk --compressed {}/deflate", "-sSk -H X-A:b -A me -e ref -b c=d {}/headers", "-sSk -H Accept: -H User-Agent: {}/get",
        "-sSk -H Host:other.test {}/get", "-sSk -u user:password {}/basic-auth/user/password", "-sSk {}/basic-auth/user/password",
        "-sSk -X DELETE {}/delete", "-sSk -X PATCH -d x {}/patch", "-sSk -r 0-3 {}/get", "-sSk -G -d a=b {}/get",
        "-sSk -o out -w %{size_download}:%{http_version} {}/bytes/300000", "-sSk --max-filesize 10 {}/bytes/1000",
        "-sSk -I {}/get {}/ip {}/get -w %{num_connects}", "-sSk -m 1 {}/delay/3", "-sSk -H Transfer-Encoding:chunked -d abc {}/post",
        "-sSk -H Connection:close {}/get", "-sSk --request-target /headers {}/get", "-sSk {}/a%20b",
        "-sSk --tlsv1.2 {}/get", "-sSk -1 {}/get", "-sSk --tlsv1.0 --tls-max 1.2 {}/get", "-sSk --tlsv1.3 --tlsv1.1 -w %{http_version} {}/get", "-sSk --tlsv1.1 --tls-max 1.0 {}/get", "-sSk --tlsv1.3 {}/get", "-sSk --tls-max 1.2 -w %{http_version} {}/get", "-sSk --tls-max default {}/get",
        "-sSk --tls-max 1.4 {}/get", "-sSk --tlsv1.3 --tls-max 1.2 {}/get", "-sSk --tlsv1.2 --tls-max 1.1 {}/get", "-sSk {}/get --tls-max",
        "-sSk -Z -o /dev/null -w %{http_code}/ {}/get?x=[1-200]", "-sSk -Z --parallel-immediate --parallel-max 5 -o /dev/null -w %{http_code}/ {}/get?x=[1-40]",
        "-sSk -Z --http1.1 --parallel-max 5 -o /dev/null -w %{http_code}/ {}/get?x=[1-40]", "-sSkL -Z -o /dev/null -w %{num_redirects} {}/redirect/3?[1-20]",
        "-sSk -Z -d @file -o /dev/null -w %{size_upload}/ {}/post?[1-20]", "-sSk -Z -T file -o /dev/null -w %{size_upload}/ {}/put?[1-20]",
        "-sSk -Z --compressed -o /dev/null -w %{http_code}/ {}/gzip?[1-20]",
        // (A WebSocket that says back what it's told, and never closes.)
        "-sSk -m 1 -T small {w}/websocket/echo", "-sSk -Z -m 1 -T small {w}/websocket/echo", "-sSk {w}/get", "-sS {w}/websocket",
    ]

    /// About an `https` proxy itself: `{P}`.
    static let proxyCases: [String] = [
        "-sSk -x {P} {}/get", "-sSk -x {P} --proxy-insecure {}/get", "-sS -x {P} --proxy-insecure {}/get", "-sSk -x {P} -k --proxy-cacert nowhere {}/get",
        "-sSk -x {P} --proxy-insecure --proxy-pinnedpubkey sha256//x {}/get", "-sSk -x {P} --proxy-capath . {}/get", "-sSk -x {P} --proxy-insecure --proxy-ciphers nonsense {}/get",
        "-sSk -x {P} --proxy-insecure --proxy-ciphers ECDHE-ECDSA-AES128-GCM-SHA256 --proxy-tls13-ciphers TLS_CHACHA20_POLY1305_SHA256 {}/get",
        "-sSk -x {P} --proxy-insecure -w %{http_connect}:%{num_connects} {}/ip {}/ip", "-sSk --preproxy {P} {}/get",
        "-sSk -Z --parallel-max-host 1 -x {P} --proxy-insecure {}/ip {l}/ip", "-sSk -Z --parallel-max-host 1 {}/ip --next -k {l}/ip", "-sSk -Z --parallel-max-host 1 {}/ip --next -k --http1.1 {}/ip", "-sSk -x https://127.0.0.1:1 {}/get",
        "-sSk -x {P} --proxy-insecure -Z -o /dev/null -w %{size_download}/ {}/bytes/300000?[1-20]", "-sSk -x {P} --proxy-insecure --http1.1 -Z -T file {}/put",
        "-sSk -x {P} --proxy-insecure -m 1 {}/delay/3", "-sSk -x {P} --proxy-insecure --noproxy 127.0.0.1 -w %{http_connect} {}/get", "-sSk -x {P} --proxy-cacert", "-sSk --proxy-cert",
        "-sSik -x {P} --proxy-insecure --suppress-connect-headers -r 0-3 {}/get", "-sSk -x {P} --proxy-insecure https://127.0.0.1:1/",
        // The same server answers for names: every one is 127.0.0.1.
        "-sSk --doh-url {P}/dns --doh-insecure {n}/get", "-sSk --doh-url {P}/dns {n}/get", "-sSk --doh-url {P}/dns --doh-insecure -Z {n}/ip {n}/ip",
        "-sSk --doh-url {P}/dns --doh-insecure -6 {n}/get", "-sSk --doh-url {P}/dns --doh-insecure -4 {n}/get", "-sSk --doh-url {P}/nowhere --doh-insecure {n}/get",
        "-sSk --doh-url {P}/dns --doh-insecure {l}/get", "-sSk --doh-url https://127.0.0.1:1/ {n}/get", "-sSk --doh-url http://127.0.0.1:1/ {n}/get",
        "-sSk --doh-url", "-sSk --doh-url {P}/dns --doh-insecure --connect-timeout 5 {n}/get",
    ]

    /// Whom to trust. `cert` is a file with the server's own certificate, `certs` a folder of it as OpenSSL looks for it, `key` its key as
    /// a file, `{pin}` the key's hash.
    static let trustCases: [String] = [
        "-sS --cacert cert {}/get", "-sS --capath certs {}/get", "-sS --capath . {}/get", "-sS --capath nowhere {}/get", "-sS --cacert key {}/get",
        "-sS --cacert nowhere {}/get", "-sS --capath certs --cacert nowhere {}/get", "-sS --cacert cert --capath nowhere {}/get",
        "-sSk --pinnedpubkey {pin} {}/get", "-sSk --pinnedpubkey sha256//x;{pin} {}/get", "-sSk --pinnedpubkey {pin};x {}/get",
        "-sSk --pinnedpubkey x;{pin} {}/get", "-sSk --pinnedpubkey sha256//x {}/get", "-sSk --pinnedpubkey key {}/get", "-sSk --pinnedpubkey key.der {}/get",
        "-sSk --pinnedpubkey nowhere {}/get", "-sSk --pinnedpubkey cert {}/get", "-sS --cacert cert --pinnedpubkey {pin} {}/get",
        "-sS --cacert cert --pinnedpubkey sha256//x {}/get", "-sS --pinnedpubkey {pin} {}/get", "-sS --capath --pinnedpubkey {}/get",
    ]

    /// `--hsts`: `{l}` and `{L}` are the server by name, over TLS and without. The file is `out`.
    static let strictCases: [String] = {
        let sts = "{l}/response-headers?Strict-Transport-Security=max-age%3D"
        return [
            "-sSk -o body --hsts out \(sts)100000", "-sSk -o body --hsts out \(sts)100000%3BincludeSubDomains", "-sSk -o body --hsts out \(sts)99999999999",
            "-sSk -o body --hsts out \(sts)0", "-sSk -o body --hsts out \(sts)x", "-sSk -o body --hsts out {l}/get", "-sSk -o body --hsts out {}/response-headers?Strict-Transport-Security=max-age%3D9",
            "-sSk -o body --hsts out \(sts)100000 {L}/get -w %{url_effective}%{scheme}%{num_connects}", "-sSk --hsts hosts {L}/get -w %{url_effective}",
            "-sSk --hsts hosts --hsts out {L}/get", "-sSk --hsts hosts --proto =http {L}/get", "-sSkL --hsts hosts {l}/redirect-to?url={L}/get -w %{url_effective}",
            "-sSk --hsts nowhere/out {l}/get -o body", "-sSk --hsts hosts -u u:p {L}/headers", "-sSk --hsts hosts http://localhost:80/ --resolve localhost:80:127.0.0.1",
            "-sSk --hsts old {L}/get -m 3", "-sSk -o body --hsts hosts {L}/get --next -k {L}/get", "-sSk --hsts hosts http://a.sub.test/ --resolve a.sub.test:443:127.0.0.1", "-sSk --hsts",
        ]
    }()

    /// `--alt-svc`: `{l}` is Firewalk by name, `{3}` a server that has HTTP/3 and says so. `alternatives` leads from the first to the second,
    /// `same` from the second to itself.
    static let alternativeCases: [String] = {
        let field = "{l}/response-headers?Alt-Svc="
        return [
            "-sSk -o body --alt-svc out \(field)h3%3D%22:1%22", "-sSk -o body --http1.1 --alt-svc out \(field)h3%3D%22:1%22", "-sSk -o body --alt-svc out \(field)clear",
            "-sSk -o body --alt-svc out \(field)h2%3D%22x.test:1%22%3Bpersist%3D1,h1%3D%22:3%22", "-sSk -o body --alt-svc out {L}/get", "-sSk -o body --alt-svc alternatives --alt-svc out {l}/get",
            "-sSk --alt-svc alternatives -w %{http_version}:%{num_connects} {l}/ip {l}/ip",
            // Not for the command after it.
            "-sSk --alt-svc alternatives -w %{http_version} {l}/ip --next -k -w %{http_version} {l}/ip", "-sSk -o body --alt-svc out \(field)H2%3D%22x.test:1%22", "-sSk --http2 --alt-svc alternatives -w %{http_version} {l}/get",
            "-sSk --http1.1 --alt-svc alternatives -w %{http_version} {l}/get", "-sSk --http3 --alt-svc alternatives -w %{http_version} {l}/get",
            "-sSk --happy-eyeballs-timeout-ms 20000 --alt-svc same -w %{http_version} {3}/get", "-sSk --http2 --happy-eyeballs-timeout-ms 20000 --alt-svc same -w %{http_version} {3}/get", "-sSk --happy-eyeballs-timeout-ms 20000 --alt-svc same -H Alt-Used:x {3}/get",
            "-sSk --alt-svc alternatives -H Alt-Used:x {l}/get", "-sSk --alt-svc alternatives --connect-to ::127.0.0.1: -w %{http_version} {l}/get", "-sSk --alt-svc dead {l}/get",
            "-sSk --alt-svc deadsame -w %{http_version} {l}/get", "-sSk --alt-svc", "-sSk --alt-svc nowhere/out {l}/get -o body",
            // Connections kept while others are used: they're as they were.
            "-sSk -w %{http_code}:%{num_connects}/ {l}/ip {}/ip {3}/ip {l}/ip {}/ip {3}/ip {l}/ip",
            "-sSk --http3 -w %{http_version}:%{num_connects}/ {3}/ip --next -k --http2 -w %{num_connects}/ {l}/ip {}/ip --next -k --http3 -w %{num_connects}/ {3}/ip",
        ]
    }()

    /// The server's certificate and what's made of it.
    struct Identity {
        var certificate: [UInt8], hash: String, pin: String, key: [UInt8], keyDER: [UInt8]
    }

    static let identity = Result { try makeIdentity() }

    private static func makeIdentity() throws -> Identity {
        func run(_ program: String, _ arguments: [String], _ input: [UInt8]? = nil) throws -> (output: [UInt8], errors: String) {
            let result = try Program.run(program, arguments, isWholeEnvironment: true, input: input, directory: "/tmp", timeout: .seconds(5))
            return (result.outputBytes, result.errors)
        }
        let answer = try run(#require(ParityPrograms.curl), ["-skv", "-o", "/dev/null", "-w", "%{certs}", "--pinnedpubkey", "sha256//x", "https://127.0.0.1:\(port)/get"])
        let pin = try #require(answer.errors.firstMatch(of: #/sha256\/\/\S+/#)).output
        let openssl = "/usr/bin/openssl"
        let certificate = try run(#require(ParityPrograms.curl), ["-sk", "-o", "/dev/null", "-w", "%{certs}", "https://127.0.0.1:\(port)/get"]).output
        let hash = try run(openssl, ["x509", "-noout", "-hash"], certificate).output
        let key = try run(openssl, ["x509", "-noout", "-pubkey"], certificate).output
        let keyDER = try run(openssl, ["pkey", "-pubin", "-outform", "DER"], key).output
        return Identity(certificate: certificate, hash: String(decoding: hash, as: UTF8.self).filter { !$0.isWhitespace }, pin: String(pin), key: key, keyDER: keyDER)
    }

    /// Those about HTTP/3 as well, which nobody chooses by ALPN and which has one version of TLS. (curl says less there about a list it refuses.)
    static let http3Cases = cases.filter { line in !["{x}", "--http1.1", "--no-alpn", "--tls-max", " -Z", " nonsense ", " : ", ":foo ", "--sigalgs", "{w}"].contains { line.contains($0) } }.map { "--http3-only " + $0 } + parallelHTTP3Cases

    /// `-Z` over HTTP/3, where all share a connection: what's written is the same for all, whatever their order. (Not a gzip body's size: Firewalk's
    /// has the request's fields, which Caddy passes on in another order each time.)
    private static let parallelHTTP3Cases = [
        "-Z --compressed -o /dev/null -w %{http_code}:%{http_version}/ {}/gzip?[1-20]", "-Z -o /dev/null -w %{size_download}/ {}/bytes/300000?[1-20]",
        "-Z --limit-rate 1M -o /dev/null -w %{size_download}/ {}/bytes/100000?[1-4]", "-Z -T file --limit-rate 1M -o /dev/null -w %{size_upload}/ {}/put?[1-4]",
        "-Zf -o /dev/null -w %{http_code}:%{exitcode}/ {}/status/404?[1-20]", "-Z --max-filesize 10 -o /dev/null -w %{exitcode}/ {}/bytes/1000?[1-5]",
        "-Z -I -o /dev/null -w %{http_code}/ {}/get?[1-20]", "-Z -X DELETE -o /dev/null -w %{http_code}/ {}/delete?[1-20]",
        "-Z --parallel-max-host 1 -o /dev/null -w %{http_code}/ {}/get?[1-20]", "-Z -m 0.3 -o /dev/null -w %{exitcode}/ {}/delay/5?[1-3]",
    ].map { "--http3-only -sk " + $0 }
}

@Suite(.enabled(if: SecureParity.isRunning, "Firewalk isn't running with TLS (mise run test starts it), or brew's curl isn't there"))
struct SecureParityTests {
    @Test(arguments: SecureParity.cases) func sameOverTLS(_ line: String) throws {
        let curl = try outcome(#require(ParityPrograms.curl), line, SecureParity.port), swurl = try outcome(#require(ParityPrograms.swurl), line, SecureParity.port)
        #expect(swurl == curl)
    }

    @Test(arguments: SecureParity.trustCases) func sameTrust(_ line: String) throws {
        let identity = try SecureParity.identity.get(), line = line.replacing("{pin}", with: identity.pin)
        let curl = try outcome(#require(ParityPrograms.curl), line, SecureParity.port, identity)
        #expect(try outcome(#require(ParityPrograms.swurl), line, SecureParity.port, identity) == curl)
    }

    @Test(.enabled(if: SecureParity.isRunningHTTP3, "no HTTP/3 server is running (mise run test starts Caddy)"), arguments: SecureParity.http3Cases)
    func sameOverHTTP3(_ line: String) throws {
        // (Caddy sends a head's fields in another order each time.)
        func lines(_ program: String?) throws -> [[String]] {
            try outcome(#require(program), line, SecureParity.http3Port).map { $0.split(separator: "\r\n").map(String.init).sorted() }
        }
        #expect(try lines(ParityPrograms.swurl) == lines(ParityPrograms.curl))
    }

    @Test(.enabled(if: SecureParity.isRunningHTTP3, "no HTTP/3 server is running (mise run test starts Caddy)"), arguments: SecureParity.alternativeCases)
    func sameAlternatives(_ line: String) throws {
        let curl = try outcome(#require(ParityPrograms.curl), line, SecureParity.port)
        let swurl = try outcome(#require(ParityPrograms.swurl), line, SecureParity.port)
        #expect(swurl == curl)
    }

    /// An alternative service is for the host that named it: where it redirects to is asked as if there weren't any. (curl asks there by HTTP/3 alone, too, and fails.)
    @Test(.enabled(if: SecureParity.isRunningHTTP3, "no HTTP/3 server is running (mise run test starts Caddy)"), arguments: ["", "-Z "])
    func alternativeIsForOneHop(_ options: String) throws {
        func lastLine(_ line: String) throws -> Substring? { try outcome(#require(ParityPrograms.swurl), options + line, SecureParity.port)[0].split(separator: "\n").last }
        #expect(try lastLine("-sSk --alt-svc alternatives -w \n%{http_version}:%{num_connects} {l}/get") == "3:1")
        #expect(try lastLine("-sSkL --alt-svc alternatives -w \n%{http_version}:%{num_connects} {l}/redirect-to?url={}/get") == "2:2")
    }

    @Test(.enabled(if: SecureParity.isRunningProxy, "no https proxy is running (mise run test starts nginx)"), arguments: SecureParity.proxyCases)
    func sameWithSecureProxy(_ line: String) throws {
        let line = line.replacing("{P}", with: "https://127.0.0.1:\(SecureParity.proxyPort)")
        let curl = try outcome(#require(ParityPrograms.curl), line, SecureParity.port)
        let swurl = try outcome(#require(ParityPrograms.swurl), line, SecureParity.port)
        #expect(swurl == curl)
    }

    /// Everything over TLS, once more inside the proxy's.
    @Test(.enabled(if: SecureParity.isRunningProxy, "no https proxy is running (mise run test starts nginx)"), arguments: SecureParity.cases)
    func sameThroughSecureProxy(_ line: String) throws {
        let line = "-x https://127.0.0.1:\(SecureParity.proxyPort) --proxy-cacert \(SecureParity.proxyRoot) --suppress-connect-headers " + line
        let curl = try outcome(#require(ParityPrograms.curl), line, SecureParity.port)
        let swurl = try outcome(#require(ParityPrograms.swurl), line, SecureParity.port)
        #expect(swurl == curl)
    }

    /// And in a stream of the proxy's HTTP/2.
    @Test(.enabled(if: ProxyHTTP2.isRunning, "no HTTP/2 proxy is running (mise run test starts one with brew's node)"), arguments: SecureParity.cases)
    func sameThroughHTTP2Proxy(_ line: String) throws {
        let line = ProxyHTTP2.options() + " " + line
        let curl = try outcome(#require(ParityPrograms.curl), line, SecureParity.port)
        #expect(try outcome(#require(ParityPrograms.swurl), line, SecureParity.port) == curl)
    }

    @Test(arguments: SecureParity.strictCases) func sameStrictHosts(_ line: String) throws {
        let curl = try outcome(#require(ParityPrograms.curl), line, SecureParity.port)
        let swurl = try outcome(#require(ParityPrograms.swurl), line, SecureParity.port)
        #expect(swurl == curl)
    }

    private func outcome(_ program: String, _ line: String, _ port: UInt16, _ identity: SecureParity.Identity? = nil) throws -> [String] {
        let directory = try TemporaryDirectory(prefix: "swurl")
        defer { directory.remove() }
        if let identity {
            let folder = directory.url.appending(path: "certs")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for (path, bytes) in [("cert", identity.certificate), ("certs/\(identity.hash).0", identity.certificate), ("key", identity.key), ("key.der", identity.keyDER)] {
                try Data(bytes).write(to: directory.url.appending(path: path))
            }
        }
        try Data((0..<25000).flatMap { String(10_000_000 + $0).utf8 }).write(to: directory.url.appending(path: "file"))
        if line.contains("{w}") { try Data("hello".utf8).write(to: directory.url.appending(path: "small")) }
        if line.contains("--hsts") {
            try Data("localhost \"20991231 10:00:00\"\n.sub.test \"unlimited\"\n# x\nbad\n".utf8).write(to: directory.url.appending(path: "hosts"))
            try Data("localhost \"20191231 10:00:00\"\n".utf8).write(to: directory.url.appending(path: "old"))
        }
        if line.contains("--alt-svc") {
            let end = "\"20991231 10:00:00\" 0 0\n", here = "localhost \(port)"
            let files: [String: [String]] = [
                "alternatives": ["h1", "h2"].map { "\($0) \(here) h3 localhost \(SecureParity.http3Port) " }, "dead": ["h2 \(here) h3 localhost 1 "],
                "same": ["h2 localhost \(SecureParity.http3Port) h3 localhost \(SecureParity.http3Port) "], "deadsame": ["h2 \(here) h3 \(here) "],
            ]
            for (path, lines) in files { try Data(lines.map { $0 + end }.joined().utf8).write(to: directory.url.appending(path: path)) }
        }
        let arguments: [String] = line.split(separator: " ").map {
            String($0).replacing("{n}", with: "https://a.name.test:\(port)").replacing("{3}", with: "https://localhost:\(SecureParity.http3Port)").replacing("{l}", with: "https://localhost:\(port)").replacing("{L}", with: "http://localhost:\(port)").replacing("{w}", with: "wss://127.0.0.1:\(port)").replacing("{}", with: "https://127.0.0.1:\(port)").replacing("{x}", with: "https://127.0.0.1:\(SecureParity.expiredPort)")
        }
        let input: [UInt8]? = line.contains("-T -") ? Array(repeating: 0x62, count: 100_000) : nil
        let result = try Program.run(
            program, ["-q"] + arguments, environment: ["HOME": directory.url.path(percentEncoded: false)], isWholeEnvironment: true, input: input, directory: directory.url.path(percentEncoded: false), timeout: .seconds(20)
        )
        let out = (try? Data(contentsOf: directory.url.appending(path: "out"))).map {
            // (The minute can change between two programs.)
            line.contains("--hsts") || line.contains("--alt-svc") ? String(decoding: $0, as: UTF8.self).replacing(#/:\d\d:\d\d"/#, with: "") : "\($0.count) bytes in out"
        } ?? "no file"
        return [normalized(result.output), normalized(result.errors), out, "\(result.exitCode)"]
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

/// `--http3` with real sockets: who wins is decided by what the ports do. (When is ``ProtocolRace``'s, tested with a clock of its own.)
@Suite(.enabled(if: SecureParity.isRunning, "Firewalk isn't running with TLS (mise run test starts it), or brew's curl isn't there"))
struct HTTP3FallbackTests {
    /// A UDP port nobody reads: what's sent there meets silence, not a refusal.
    private final class SilentPort {
        private let descriptor = socket(AF_INET, SOCK_DGRAM, 0)

        init(_ port: UInt16) throws {
            var name = sockaddr_in()
            name.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            name.sin_family = sa_family_t(AF_INET)
            name.sin_port = port.bigEndian
            name.sin_addr.s_addr = inet_addr("127.0.0.1")
            let code = withUnsafePointer(to: &name) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            try #require(code == 0)
        }

        deinit { close(descriptor) }
    }

    private func version(_ options: String, _ port: UInt16, _ query: String = "") throws -> (output: String, exitCode: Int32) {
        let arguments = ["-q", "-sk", "-o", "/dev/null", "-w", "%{http_version}"] + options.split(separator: " ").map(String.init) + ["https://127.0.0.1:\(port)/get\(query)"]
        let result = try Program.run(#require(ParityPrograms.swurl), arguments, isWholeEnvironment: true, directory: "/tmp", timeout: .seconds(20))
        return (result.output, result.exitCode)
    }

    @Test func refusedByUDP() throws {
        #expect(try version("--http3", SecureParity.port) == ("2", 0))
        #expect(try version("--http3-only", SecureParity.port).exitCode == 7)
    }

    /// `-Z`: those that wait for the connection share what's made, HTTP/2 here.
    @Test func refusedByUDPSideBySide() throws {
        #expect(try version("-Z --http3 -w %{num_connects}", SecureParity.port, "?[1-3]").output.sorted() == Array("001"))
        #expect(try version("-Z --http3", SecureParity.port, "?[1-3]") == ("222", 0))
        #expect(try version("-Z --http3-only", SecureParity.port, "?[1-3]").exitCode == 7)
    }

    @Test func silentOverUDP() throws {
        let silent = try SilentPort(SecureParity.expiredPort)
        defer { withExtendedLifetime(silent) {} }
        #expect(try version("-Z --http3", SecureParity.expiredPort, "?[1-3]") == ("222", 0))
        for options in ["--http3", "--http3 --happy-eyeballs-timeout-ms 0", "--http3 --connect-timeout 5"] {
            let outcome = try version(options, SecureParity.expiredPort)
            #expect(outcome == ("2", 0), "\(options)")
        }
    }

    @Test(.enabled(if: SecureParity.isRunningHTTP3, "no HTTP/3 server is running (mise run test starts Caddy)")) func answeredOverUDP() throws {
        #expect(try version("--http3", SecureParity.http3Port) == ("3", 0))
        #expect(try version("-Z --http3", SecureParity.http3Port, "?[1-3]") == ("333", 0))
    }
}
