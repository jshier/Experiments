import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// Secrets on the command line aren't there for others to list (`ps`) while the program runs.
@Suite(.enabled(if: ParityPrograms.swurl != nil, "swurl isn't built")) struct HiddenArgumentsTests {
    /// Each option alone, in every spelling: whether there's another secret says nothing.
    static let secrets: [[String]] = [
        ["-u", "user:SECRET"], ["-uuser:SECRET"], ["-vuuser:SECRET"], ["--user", "user:SECRET"], ["--user=user:SECRET"], ["--expand-user", "user:SECRET"],
        ["-U", "user:SECRET"], ["-Uuser:SECRET"], ["--proxy-user", "user:SECRET"], ["--proxy-user=user:SECRET"],
        ["--oauth2-bearer", "SECRET"], ["--oauth2-bearer=SECRET"],
        ["-E", "file:SECRET"], ["-Efile:SECRET"], ["--cert", "file:SECRET"], ["--cert=file:SECRET"], ["--proxy-cert", "file:SECRET"], ["--proxy-cert=file:SECRET"],
        ["--pass", "SECRET"], ["--pass=SECRET"], ["--proxy-pass", "SECRET"], ["--proxy-pass=SECRET"],
        // After others, one of whose values looks like an option; and in another operation.
        ["-o", "-u", "--pass", "SECRET"], ["{url}", "--next", "-u", "user:SECRET"],
    ]

    @Test(arguments: secrets) func hidden(_ arguments: [String]) throws {
        let line = try listed(#require(ParityPrograms.swurl), arguments)
        #expect(!line.contains("SECRET") && line.contains("******"), "\(line)")
        guard let curl = ParityPrograms.curl else { return }
        #expect(try line == listed(curl, arguments))
    }

    /// What isn't a secret stays, as curl has it.
    @Test(arguments: [["--key", "FILE"], ["-H", "X: -uuser:SECRET"], ["-A", "--pass"], ["-s"]]) func shown(_ arguments: [String]) throws {
        let line = try listed(#require(ParityPrograms.swurl), arguments)
        #expect(line.contains(arguments.joined(separator: " ")) && !line.contains("***"), "\(line)")
    }

    /// The arguments `ps` has for `program` once it has made its request, and before there's an answer.
    private func listed(_ program: String, _ arguments: [String]) throws -> String {
        let gates = ScriptedServer.Gates(), server = try ScriptedServer(gates: gates)
        server.start([[.readHead, .open(1), .waitForClose]])
        defer { _ = server.stop() }
        let url = "http://127.0.0.1:\(server.port)/", process = Process()
        process.executableURL = URL(filePath: program)
        process.arguments = ["-q", "-s"] + arguments.map { $0.replacing("{url}", with: url) } + [url]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // (One that ends without a request would never open the gate.)
        process.terminationHandler = { _ in gates.open(1) }
        try process.run()
        defer {
            process.terminate()
            process.waitUntilExit()
        }
        gates.wait(1)
        let listing = try ExternalTool.output("/bin/ps", ["-o", "args=", "-ww", "-p", "\(process.processIdentifier)"])
        return String(decoding: listing, as: UTF8.self).split(separator: " ", maxSplits: 1).last.map(String.init)?.replacing(url, with: "URL") ?? ""
    }
}
