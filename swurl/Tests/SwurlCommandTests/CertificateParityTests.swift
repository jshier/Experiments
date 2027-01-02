import BytesTestSupport
import Darwin
import Foundation
import SwurlCommand
import Testing

/// What's said of servers' certificates, and the key log, beside curl: `-v`, `%{certs}`, `%{num_certs}`, `%{ssl_verify_result}`, `SSLKEYLOGFILE`; and which key usages do. The servers are
/// ``RevocationParity``'s.
@Suite(.enabled(if: RevocationParity.isRunning, "no server with odd certificates is running (mise run test starts brew's nginx), or brew's curl isn't there"))
struct CertificateParityTests {
    private typealias Result = (output: String, errors: String, exitCode: Int32)

    private static let root = "--cacert root.pem "
    private static let results = "-o /dev/null -w %{num_certs}:%{ssl_verify_result}:%{proxy_ssl_verify_result}| "

    private func both(_ line: String, environment: [String: String] = [:]) throws -> (curl: Result, swurl: Result) {
        try (RevocationParity.run(#require(ParityPrograms.curl), line, environment: environment), RevocationParity.run(#require(ParityPrograms.swurl), line, environment: environment))
    }

    // MARK: 1. Numbers and text

    /// Good, bad, and unasked; the same after the connection is used again, or the session; by every protocol; and a proxy's.
    private static let lines: [String] = {
        let servers = ["good", "a.odd", "self", "old", "nobody", "issuing", "enciphering"]
        // (Over TLS 1.2 a server doesn't use a certificate that's for no signatures.)
        return servers.flatMap { ["-k {\($0)}", "-k --http3-only {\($0)}"] + ($0 == "issuing" ? [] : ["-k --tls-max 1.2 {\($0)}"]) } + ["good", "a.odd", "nobody", "enciphering"].map { root + "{\($0)}" } + [
            "{good}", "--cacert self.pem {self}", "--cacert middle.pem {good}", "-k --cacert root.pem {good}", "\(root)--crlfile all.crl {good}", "\(root)--pinnedpubkey sha256//x {good}",
            "-k --pinnedpubkey sha256//x {good}", "\(root)--cert-status {good}", "\(root){good} {good}", "\(root)--http1.1 -H Connection:close {good} {good}",
            "\(root)--http1.1 --no-sessionid -H Connection:close {good} {good}", "-k --http1.1 -H Connection:close {good} {good}",
            "-k --tls-earlydata --tlsv1.3 --http1.1 -H Connection:close {good} {good}", "-k -Z {good}", "-x {P} --proxy-cacert root.pem \(root){address}", "-x {P} --proxy-insecure -k {address}",
            "-x {P} {address}", "-x {P} --proxy-cacert root.pem \(root){old}", "http://127.0.0.1:1/",
        ]
    }()

    @Test(arguments: lines) func numbers(_ line: String) throws {
        let (curl, swurl) = try both(Self.results + line)
        #expect(swurl.output == curl.output)
        #expect(swurl.exitCode == curl.exitCode)
    }

    /// Where swurl says more: curl has what the server sent only after a handshake that OpenSSL didn't end, and over QUIC less of why.
    @Test(arguments: [
        ("{old}", "0:10:0|", "2:10:0|"), ("--crlfile all.crl {revoked}", "0:23:0|", "2:23:0|"), ("--http3-only {old}", "0:1:0|", "2:10:0|"), ("{issuing}", "0:26:0|", "2:26:0|"),
    ]) func numbersOfThoseRefused(_ line: String, curl: String, swurl: String) throws {
        let results = try both(Self.results + Self.root + line)
        #expect(results.curl.output == curl && results.swurl.output == swurl)
        #expect(results.curl.exitCode == 60 && results.swurl.exitCode == 60)
    }

    /// `%{certs}`, less what swurl leaves out on purpose: the extensions, the key's numbers, and the signature.
    @Test(arguments: ["-k {a.odd}", "-k {enciphering}", "-k --http3-only {good}", "--cacert self.pem {self}", "-x {P} {address}", "-k {good} {good}"]) func text(_ line: String) throws {
        let (curl, swurl) = try both("-o /dev/null -w %{certs}=\\n " + line)
        let left = curl.output.split(separator: "\n").filter { line in
            !["X509v3 ", " ", "RSA Public Key:", "rsa(", "Signature:"].contains { line.hasPrefix($0) }
        }
        #expect(swurl.output.split(separator: "\n") == left)
        #expect(left.contains("-----END CERTIFICATE-----"))
        // The same in JSON.
        let json = try both("-o /dev/null -w %{json}\n " + line).swurl.output.split(separator: "\n")
        let object = try #require(JSONSerialization.jsonObject(with: Data(json[0].utf8)) as? [String: Any]), text = try #require(object["certs"] as? String)
        #expect(!text.isEmpty && swurl.output.hasPrefix(text))
        #expect(object["num_certs"] as? Int == text.components(separatedBy: "-----BEGIN").count - 1)
    }

    // MARK: 2. -v

    /// The remarks on certificates but the last, which has other words.
    private func remarks(_ result: Result) -> [Substring] {
        let starts = ["Server certificate:", "Proxy certificate:", "  subject:", "  start date:", "  expire date:", "  issuer:", "  Certificate level", "  subjectAltName:", " subjectAltName does not"]
        return result.errors.split(whereSeparator: \.isNewline).filter { line in starts.contains { line.hasPrefix("* \($0)") } }
    }

    @Test(arguments: lines.filter { !$0.contains("{nobody}") || $0.hasPrefix("-k") }) func remarks(_ line: String) throws {
        let (curl, swurl) = try both("-v " + line)
        #expect(remarks(swurl) == remarks(curl))
    }

    /// Of one that's refused, too; what was wrong comes last. (curl has those of another host's with the root, which was found before the name was looked at.)
    @Test(arguments: [
        ("{old}", "certificate has expired (10)"), ("--http3-only {old}", "certificate has expired (10)"), ("-Z {old}", "certificate has expired (10)"), ("{issuing}", "unsuitable certificate purpose (26)"),
        ("{nobody}", "hostname mismatch (1)"), ("--crlfile all.crl {revoked}", "certificate revoked (23)"),
    ]) func remarksOnThoseRefused(_ line: String, problem: String) throws {
        let swurl = try RevocationParity.run(#require(ParityPrograms.swurl), "-v " + Self.root + line), lines = remarks(swurl)
        #expect(lines.first == "* Server certificate:" && lines.count == 8)
        #expect(lines.last == (line.contains("nobody") ? "*  subjectAltName does not match hostname nobody.test" : lines.last { $0.contains("matches cert's \"") }))
        #expect(swurl.errors.contains("\n* SSL certificate verify result: \(problem)\n"))
    }

    // MARK: 3. Key usage

    private static let keyUsages: [String] = ["", "--tls-max 1.2 ", "--http3-only "].flatMap { version in [root + "{enciphering}", "-k {enciphering}"].map { version + $0 } } + ["-k {issuing}", "-k --http3-only {issuing}", root + "{issuing}"]

    /// A certificate for `keyEncipherment` alone will do, as with OpenSSL; one for signing other certificates won't, unless nobody asks.
    @Test(arguments: keyUsages)
    func keyUsage(_ line: String) throws {
        let (curl, swurl) = try both(line)
        #expect(swurl.output == curl.output)
        #expect(swurl.errors == curl.errors)
        #expect(swurl.exitCode == curl.exitCode)
        #expect(swurl.exitCode == (line.contains("-k") || line.hasSuffix("{enciphering}") ? 0 : 60))
    }

    // MARK: 4. SSLKEYLOGFILE

    /// A file's lines: each one's label and its connection's number, in no order, as the sides' come in another with OpenSSL. Checks their form.
    private func log(_ file: URL) throws -> [String] {
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.hasSuffix("\n"))
        var connections: [Substring] = []
        return text.split(separator: "\n").map { line in
            let fields = line.split(separator: " ", omittingEmptySubsequences: false)
            guard fields.count == 3, fields[1].count == 64, [64, 96].contains(fields[2].count), fields[1...].allSatisfy({ $0.allSatisfy(\.isHexDigit) }) else {
                Issue.record("not a line of a key log: \(line)")
                return ""
            }
            if !connections.contains(fields[1]) { connections.append(fields[1]) }
            return "\(fields[0]) \(connections.firstIndex(of: fields[1])!)"
        }.sorted()
    }

    @Test(arguments: [
        ("-k {good}", 5), ("-k --tls-max 1.2 {good}", 1), ("-k --http3-only {good}", 5), ("-k {good} {good}", 5), ("-k --http1.1 -H Connection:close {good} {good}", 10), ("-k {good} --next -sS -k {self}", 10),
        ("-x {P} --proxy-insecure -k {address}", 10), (root + "{nobody}", 5), ("-k -Z --http1.1 {good} {self}", 10),
    ]) func keyLog(_ line: String, count: Int) throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var logs: [[String]] = []
        for (name, program) in [("curl", ParityPrograms.curl), ("swurl", ParityPrograms.swurl)] {
            let file = directory.url.appending(path: name)
            _ = try RevocationParity.run(#require(program), line, environment: ["SSLKEYLOGFILE": file.path(percentEncoded: false)])
            try logs.append(log(file))
        }
        // (Of a handshake that swurl gives up when it sees the certificate there are no more secrets; OpenSSL has finished it by then.)
        #expect(logs[0].count == count && (line.contains("nobody") ? logs[1] == logs[0].filter { $0.contains("HANDSHAKE") } : logs[1] == logs[0]))
        var status = stat()
        // Unsafe: `stat` fills the structure. Safe: it's this frame's.
        #expect(unsafe stat(directory.url.appending(path: "swurl").path(percentEncoded: false), &status) == 0 && status.st_mode & 0o777 == 0o600)
    }

    /// What's there stays, its mode too; without TLS there's no file; one that can't be opened is no reason to fail.
    @Test func keyLogFile() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let program = try #require(ParityPrograms.swurl), file = directory.url.appending(path: "log"), path = file.path(percentEncoded: false)
        try Data("# mine\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        for _ in 0..<2 { #expect(try RevocationParity.run(program, "-k {good}", environment: ["SSLKEYLOGFILE": path]).exitCode == 0) }
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 11 && lines.first == "# mine")
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o644)
        _ = try RevocationParity.run(program, "http://127.0.0.1:1/", environment: ["SSLKEYLOGFILE": path + "2"])
        #expect(!FileManager.default.fileExists(atPath: path + "2"))
        for path in [directory.url.path(percentEncoded: false), path + "/nowhere", ""] {
            let result = try RevocationParity.run(program, "-k {good}", environment: ["SSLKEYLOGFILE": path])
            #expect(result.exitCode == 0 && result.errors.isEmpty)
        }
    }

    // MARK: 5. What went wrong

    /// A sentence for what this side finds wrong, and for what the server does. (curl has OpenSSL's codes.)
    @Test func reasons() throws {
        let program = try #require(ParityPrograms.swurl)
        let refused = try RevocationParity.run(program, "-k --tls-max 1.2 --ciphers ECDHE-RSA-AES128-GCM-SHA256 {good}")
        #expect(refused.exitCode == 35)
        #expect(refused.errors == "curl: (35) TLS connect error: the server has nothing in common with what was offered (ciphers, curves, signatures), or wants a client certificate (handshakeFailure)\n")
        let server = try ScriptedServer()
        server.start([[.send(bytes("220 mail.test ESMTP ready, and what may follow\r\n")), .waitForClose]])
        defer { _ = server.stop() }
        let other = try RevocationParity.run(program, "-k https://127.0.0.1:\(server.port)/")
        #expect(other.exitCode == 35)
        #expect(other.errors == "curl: (35) TLS connect error: the server doesn't answer with TLS (is it a port without it?)\n")
    }
}
