import BytesTestSupport
import Foundation
import Testing

/// What `--negotiate` costs those who don't ask for it, and says to those who have no ticket. (What it sends: ``Parity/negotiated``.)
@Suite(.enabled(if: ParityPrograms.swurl != nil, "needs swurl, built beside the tests")) struct NegotiationTests {
    /// What the program says with these arguments, the names of the libraries it has loaded among it.
    private static func messages(_ arguments: String, _ responses: [UInt8]...) throws -> String {
        let server = try ScriptedServer(), directory = try TemporaryDirectory(prefix: "swurl")
        defer { directory.remove() }
        server.start([responses.flatMap { answer($0) }])
        let result = try Program.run(
            #require(ParityPrograms.swurl), ["-q"] + arguments.split(separator: " ").map { String($0).replacing("{}", with: "http://localhost:\(server.port)/") },
            environment: ["DYLD_PRINT_LIBRARIES": "1", "KRB5_CONFIG": "/dev/null", "KRB5CCNAME": "FILE:\(directory.url.path(percentEncoded: false))none"],
            isWholeEnvironment: true, directory: "/tmp", timeout: .seconds(20)
        )
        _ = server.stop()
        #expect(result.exitCode == 0)
        return String(decoding: result.errorBytes, as: UTF8.self)
    }

    /// The system's framework is loaded at the first need, and every launch without one goes without it.
    @Test(.enabled(if: ParityPrograms.showsLibraries, "a program with the Hardened Runtime doesn't say what it loads"), arguments: ["--version", "-sS {}", "-sS -u a:b {}", "-sS --anyauth -u a:b {}", "-sS --negotiate -H Authorization:x {}"]) func isntLoaded(_ arguments: String) throws {
        let messages = try Self.messages(arguments, http("401 No", "WWW-Authenticate: Basic realm=\"r\""), http())
        #expect(messages.contains("libSystem") && !messages.contains("GSS"))
    }

    @Test(.enabled(if: ParityPrograms.showsLibraries, "a program with the Hardened Runtime doesn't say what it loads")) func isLoadedAndSaysWhy() throws {
        let messages = try Self.messages("-sSv --negotiate {}", http("401 No", "WWW-Authenticate: Negotiate"))
        #expect(messages.contains("GSS.framework") && messages.contains("* gss_init_sec_context() failed for HTTP@localhost: "))
    }
}
