import Testing

/// TLS sessions that a command's next connection asks to go on with: when curl does, swurl does.
@Suite(.enabled(if: SecureParity.isRunning, "Firewalk isn't running with TLS (mise run test starts it), or brew's curl isn't there"))
struct SessionParityTests {
    /// `{}` is the server, whose connections are all closed after an answer; the number is how many of them asked to go on with a session (Firewalk says no each time).
    @Test(arguments: [
        ("{} {} {}", 2), ("--no-sessionid {} {} {}", 0), ("--sessionid {} {}", 1), ("--no-alpn {} {}", 1), ("--tls-max 1.3 --tlsv1.3 {} {}", 1),
        // Other rules for the server, or none: another session. The first one's is still there for the third.
        ("{} --next -sv -o /dev/null -H Connection:close {}", 0), ("{} --next -skv --http1.1 -o /dev/null -H Connection:close {}", 1),
        ("{} --next -skv --http1.1 -o /dev/null -H Connection:close --no-sessionid {}", 0),
        ("{} --next -skv --http1.1 -o /dev/null -H Connection:close --no-alpn {} --next -skv --http1.1 -o /dev/null -H Connection:close {}", 1),
        ("-Z --parallel-max 1 {} {} {}", 2), ("-Z --parallel-max 1 --no-sessionid {} {} {}", 0),
    ]) func resumes(_ line: String, _ count: Int) throws {
        let line = "-q -skv --http1.1 -o /dev/null -o /dev/null -o /dev/null -H Connection:close " + line.replacing("{}", with: "https://127.0.0.1:\(SecureParity.port)/get")
        let swurl = try notes(ParityPrograms.swurl, line)
        #expect(swurl.count == count)
        // (curl keeps sessions by fewer of its options than swurl, whose key is all of them.)
        if !line.contains("--no-alpn {}") { #expect(try notes(ParityPrograms.curl, line).allSatisfy { swurl.isEmpty || swurl.contains($0) }) }
        #expect(swurl.allSatisfy { $0 == "* SSL reusing session with ALPN '\(line.contains("--no-alpn https") ? "-" : "http/1.1")'" } || line.contains("--next"))
    }

    private func notes(_ program: String?, _ line: String) throws -> [Substring] {
        let result = try ParityProcess.run(#require(program), line.split(separator: " ").map(String.init), in: "/tmp", input: nil, environment: [:], timeout: 20000)
        return String(decoding: result.errors, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("* SSL reusing") }
    }
}
