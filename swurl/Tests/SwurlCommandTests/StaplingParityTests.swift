import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// `--cert-status` beside curl, against servers that staple what an issuer says of their certificate, or something else
/// (Tests/Servers/stapling; `mise run test` starts it).
enum StaplingParity {
    static let port = ProcessInfo.processInfo.environment["SWURL_STAPLING_PORT"].flatMap(UInt16.init)
    static let folder = ProcessInfo.processInfo.environment["SWURL_STAPLING_DIRECTORY"]
    static let isRunning = port != nil && folder != nil && ParityPrograms.curl != nil

    /// `{NAME}` is the server with that statement.
    static let cases: [String] = {
        let asked = "--cacert root.pem --cert-status "
        let names = [
            "none", "good", "key", "several", "revoked", "plain", "unknown", "other", "sha256", "expired", "old", "recent", "future", "forged", "delegated", "missing",
            "undelegated", "stranger", "uncle", "own", "root", "nothing", "trylater", "odd", "hollow",
        ]
        // (It finds 127.0.0.1, where nobody listens, or nothing.)
        let named = ["good", "none", "revoked"].flatMap { name in
            ["", "--doh-cert-status ", "--cert-status ", "--doh-insecure --doh-cert-status ", "--doh-cert-status --no-doh-cert-status ", "-Z --doh-cert-status "].map {
                "-4 --cacert root.pem \($0)--doh-url {D:\(name)} http://nobody.example:1/"
            }
        }
        return named + names.flatMap { ["\(asked){\($0)}", "--tls-max 1.2 \(asked){\($0)}"] } + ["good", "delegated", "key"].map { "--http3-only \(asked){\($0)}" }
            // Without it nothing is asked for, or said.
            + ["none", "revoked", "forged"].flatMap { ["--cacert root.pem {\($0)}", "--cacert root.pem --cert-status --no-cert-status {\($0)}"] }
            // Nobody is trusted with `-k`, so nobody vouches for anything either.
            + ["none", "good", "revoked", "trylater"].flatMap { ["-k --cert-status {\($0)}", "-k \(asked){\($0)}", "--cacert middle.pem --cert-status {\($0)}"] }
            + [
                "\(asked)--pinnedpubkey sha256//x {none}", "\(asked)--pinnedpubkey sha256//x {good}", "--cacert stranger.pem --cert-status {none}",
                "\(asked)--ca-native {revoked}", "\(asked)--ca-native {good}", "\(asked)-Z {good} {revoked}", "\(asked)http://127.0.0.1:1/",
                "\(asked)-w %{num_connects} {good} {good}", "\(asked)--http1.1 -H Connection:close -w %{num_connects} {good} {good}",
                "--cacert root.pem {none} --next -sS \(asked){none}", "--cacert root.pem --http1.1 -H Connection:close {none} --next -sS \(asked){none}",
            ]
    }()

    fileprivate static func run(_ program: String, _ line: String) throws -> (output: String, errors: String, exitCode: Int32) {
        let port = try #require(port), folder = try #require(folder)
        var arguments = ["-q", "-sS", "--resolve", "*:\(port):127.0.0.1"]
        for word in line.split(separator: " ").map(String.init) {
            switch word {
            case _ where word.hasPrefix("{D:"): arguments.append("https://\(word.dropFirst(3).dropLast()).stapled.localhost:\(port)/dns")
            case _ where word.hasPrefix("{"): arguments.append("https://\(word.dropFirst().dropLast()).stapled.test:\(port)/")
            case "--next": arguments += [word, "--resolve", "*:\(port):127.0.0.1"]
            default: arguments.append(word)
            }
        }
        let result = try ParityProcess.run(program, arguments, in: folder, input: nil, environment: ["HOME": folder], timeout: 20_000)
        let errors = String(decoding: result.errors, as: UTF8.self).replacing("swurl", with: "curl").replacing(#/after [0-9]+ /#, with: "after N ")
        return (String(decoding: result.output, as: UTF8.self), errors, result.exitCode)
    }
}

@Suite(.enabled(if: StaplingParity.isRunning, "no server that staples is running (mise run test starts brew's nginx), or brew's curl isn't there"))
struct StaplingParityTests {
    @Test(arguments: StaplingParity.cases) func same(_ line: String) throws {
        let curl = try StaplingParity.run(#require(ParityPrograms.curl), line), swurl = try StaplingParity.run(#require(ParityPrograms.swurl), line)
        #expect(swurl.output == curl.output)
        #expect(swurl.errors == curl.errors)
        #expect(swurl.exitCode == curl.exitCode)
    }

    /// Over QUIC curl says less of why.
    @Test(arguments: ["none", "revoked", "expired"]) func overQUIC(_ name: String) throws {
        let line = "--http3-only --cacert root.pem --cert-status {\(name)}"
        let curl = try StaplingParity.run(#require(ParityPrograms.curl), line), swurl = try StaplingParity.run(#require(ParityPrograms.swurl), line)
        #expect(curl.exitCode == 91)
        #expect(swurl.exitCode == 91)
        #expect(try swurl.errors == StaplingParity.run(#require(ParityPrograms.swurl), line.replacing("--http3-only ", with: "")).errors)
    }
}
