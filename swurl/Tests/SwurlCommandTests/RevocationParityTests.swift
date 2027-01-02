import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// `--crlfile` and `--proxy-crlfile` beside curl, against servers whose certificates are revoked or can't be known not to be
/// (Tests/Servers/revocation; `mise run test` starts it, and it makes the lists).
enum RevocationParity {
    static let port = ProcessInfo.processInfo.environment["SWURL_REVOCATION_PORT"].flatMap(UInt16.init)
    static let folder = ProcessInfo.processInfo.environment["SWURL_REVOCATION_DIRECTORY"]
    static let isRunning = port != nil && folder != nil && ParityPrograms.curl != nil

    /// `{NAME}` is the server of that name, `{P}` an `https` proxy with a good certificate, `{R}` one whose is revoked.
    static let cases: [String] = {
        let root = "--cacert root.pem "
        let judged = ["", "--tls-max 1.2 ", "--http1.1 ", "--http3 "].flatMap { version in ["good", "revoked", "below", "silent", "old"].map { "\(version)\(root)--crlfile all.crl {\($0)}" } }
        let files = ["root", "middle", "expired", "future", "with-expired", "with-future", "mixed", "der", "damaged", "cut", "empty", "nowhere"].flatMap { file in
            ["\(root)--crlfile \(file).crl {good}", "\(root)--crlfile \(file).crl {revoked}"]
        }
        let proxied = ["{P}", "{R}"].flatMap { proxy in
            ["", "--crlfile all.crl", "--proxy-crlfile all.crl", "--proxy-crlfile root.crl --crlfile all.crl", "--crlfile empty.crl --proxy-crlfile all.crl", "--proxy-crlfile empty.crl",
             "--proxy-insecure --crlfile all.crl", "--proxy-crlfile nowhere", "--proxy-ca-native --proxy-crlfile all.crl"].map { "-x \(proxy) --proxy-cacert root.pem \(root)\($0) {address}" }
        }
        return judged + files + proxied + [
            "\(root){good}", "\(root){old}", "\(root)--crlfile . {good}", "-k --crlfile all.crl {revoked}", "-k --crlfile empty.crl {revoked}", "-k --crlfile nowhere {good}",
            "\(root)--crlfile", "\(root)--crlfile  {good}", "\(root)--no-crlfile {good}", "\(root)--crlfile=all.crl {good}", "--crlfile --cacert {good}", "--proxy-crlfile", "--proxy-crlfile  {good}",
            // A self-signed certificate that's trusted needs no list; one that's trusted without being so is no root any more.
            "--cacert self.pem --crlfile all.crl {self}", "--cacert middle.pem {good}", "--cacert middle.pem --crlfile all.crl {good}", "--cacert good.pem --crlfile all.crl {good}",
            "--ca-native \(root)--crlfile all.crl {good}", "--ca-native -k --crlfile all.crl {good}", "--ca-native --crlfile empty.crl {good}",
            "\(root)--crlfile all.crl --pinnedpubkey sha256//x {good}", "\(root)--crlfile all.crl --pinnedpubkey sha256//x {revoked}", "-k --crlfile all.crl --pinnedpubkey sha256//x {revoked}",
            "\(root)--crlfile all.crl {nobody}", "\(root)--crlfile root.crl {nobody}", "--cacert empty.crl --crlfile empty.crl {good}",
            // Lists beside the roots count too.
            "--capath folder --crlfile all.crl {good}", "--capath folder --crlfile all.crl {revoked}", "--capath folder --crlfile root.crl {good}", "--capath folder {revoked}",
            "--capath listed --crlfile root.crl {good}", "--capath listed --crlfile root.crl {revoked}", "--capath listed --crlfile revoked-middle.crl {good}", "--capath listed {revoked}",
            "--capath part --crlfile before.crl {revoked}", "--capath part --crlfile before.crl {good}", "--cacert partly.pem --crlfile before.crl {revoked}", "--cacert partly.pem --crlfile before.crl {good}",
            "\(root)--crlfile before.crl {revoked}", "\(root)--crlfile all.crl {good} --next -sS --ca-native \(root)--crlfile all.crl {good}",
            "--capath listed --crlfile empty.crl {good}",
            // The server that looks names up is checked, too: 127.0.0.1, where nobody listens, or nothing.
            "\(root)-4 --crlfile all.crl --doh-url {D:good} http://nobody.example:1/", "\(root)-4 --crlfile all.crl --doh-url {D:revoked} http://nobody.example:1/",
            "\(root)-4 --doh-url {D:revoked} http://nobody.example:1/", "--capath folder --cacert root.pem --crlfile all.crl {revoked}",
            "--cacert mixed.crl --crlfile root.crl {good}", "--cacert mixed.crl --crlfile root.crl {revoked}", "--cacert mixed.crl --crlfile empty.crl {good}", "--cacert mixed.crl {revoked}",
            "-Z \(root)--crlfile all.crl {good} {revoked}", "-Z --crlfile empty.crl \(root){good} {good}", "--proxy-crlfile all.crl \(root){revoked}", "--proxy-crlfile empty.crl \(root){good}",
            // Connections and sessions are only for commands that ask the same.
            "\(root)--crlfile all.crl {good} {good} -w %{num_connects}", "\(root)--http1.1 -H Connection:close --crlfile all.crl {good} {good} -w %{num_connects}",
            "\(root){good} --next \(root)--crlfile all.crl -w %{num_connects} {good}", "\(root)-w %{num_connects} {revoked} --next -sS \(root)--crlfile all.crl {revoked}",
            "\(root)--crlfile all.crl {good} --next -sS \(root)--crlfile root.crl {good}", "\(root)--http1.1 -H Connection:close {revoked} --next -sS \(root)--crlfile all.crl {revoked}",
            // Only what's connected to needs them.
            "--crlfile empty.crl http://127.0.0.1:1/", "\(root)--crlfile empty.crl https://127.0.0.1:1/",
        ]
    }()

    /// Where swurl ends another way on purpose: curl's exit code, swurl's, and why.
    static let exceptions: [(line: String, curl: Int32, swurl: Int32, reason: String)] = [
        ("--cacert root.pem --crlfile with-impostor.crl {good}", 35, 60, "OpenSSL leaves the signature's failure among its errors, where curl finds it before the verdict"),
        ("-x {P} --proxy-cacert root.pem --cacert root.pem --crlfile root.crl --proxy-crlfile all.crl {address}", 35, 60, "curl loses the verdict on a server behind an https proxy"),
        ("--crlfile all.crl {self}", 4, 60, "brew's curl asks macOS when no roots are named, which takes no lists; swurl then goes by /etc/ssl/cert.pem alone"),
        ("--cacert all.crl --crlfile all.crl {good}", 60, 77, "to OpenSSL a file of lists without a root is a file of roots"),
        ("--cacert root.pem --http3-only --crlfile all.crl {revoked}", 60, 60, "curl says less of why over QUIC"),
        ("--cacert root.pem --http3-only --crlfile empty.crl {good}", 82, 82, "curl says less of why over QUIC"),
    ]

    static func run(_ program: String, _ line: String, environment: [String: String] = [:]) throws -> (output: String, errors: String, exitCode: Int32) {
        let port = try #require(port), folder = try #require(folder)
        var arguments: [String] = []
        for word in line.split(separator: " ", omittingEmptySubsequences: false).map(String.init) {
            switch word {
            case "{address}": arguments.append("https://127.0.0.1:\(port)/")
            case "{P}": arguments.append("https://good.test:\(port + 1)")
            case "{R}": arguments.append("https://revoked.test:\(port + 1)")
            case _ where word.hasPrefix("{D:"): arguments.append("https://\(word.dropFirst(3).dropLast()).localhost:\(port)/dns")
            case _ where word.hasPrefix("{"): arguments.append("https://\(word.dropFirst().dropLast()).test:\(port)/")
            case "--next": arguments += [word, "--resolve", "*:\(port):127.0.0.1"]
            default: arguments.append(word)
            }
        }
        let common = ["-q", "-sS", "--resolve", "*:\(port):127.0.0.1", "--resolve", "*:\(port + 1):127.0.0.1"]
        let result = try Program.run(program, common + arguments, environment: ["HOME": folder].merging(environment) { $1 }, isWholeEnvironment: true, directory: folder, timeout: .seconds(20))
        let errors = result.errors.replacing("swurl", with: "curl").replacing(" or 'curl --manual'", with: "")
            .replacing("openssl: ", with: "").replacing(#/after [0-9]+ /#, with: "after N ")
        return (result.output, errors, result.exitCode)
    }
}

@Suite(.enabled(if: RevocationParity.isRunning, "no server with revoked certificates is running (mise run test starts brew's nginx), or brew's curl isn't there"))
struct RevocationParityTests {
    @Test(arguments: RevocationParity.cases) func same(_ line: String) throws {
        let curl = try RevocationParity.run(#require(ParityPrograms.curl), line), swurl = try RevocationParity.run(#require(ParityPrograms.swurl), line)
        #expect(swurl.output == curl.output)
        #expect(swurl.errors == curl.errors)
        #expect(swurl.exitCode == curl.exitCode)
    }

    @Test(arguments: RevocationParity.exceptions.indices) func different(_ index: Int) throws {
        let item = RevocationParity.exceptions[index]
        let curl = try RevocationParity.run(#require(ParityPrograms.curl), item.line), swurl = try RevocationParity.run(#require(ParityPrograms.swurl), item.line)
        #expect(curl.exitCode == item.curl, "\(item.reason)")
        #expect(swurl.exitCode == item.swurl, "\(item.reason)")
        #expect(curl.errors != swurl.errors, "no longer an exception: \(item.reason)")
    }

    /// Both go on with a session on the second connection.
    @Test func sessions() throws {
        let line = "--cacert root.pem --http1.1 -H Connection:close --crlfile all.crl {good} {good}"
        for program in [ParityPrograms.curl, ParityPrograms.swurl] {
            let result = try RevocationParity.run(#require(program), line)
            #expect(result.output == "good HTTP/1.1 . 1\ngood HTTP/1.1 r 1\n" && result.exitCode == 0)
        }
    }
}
