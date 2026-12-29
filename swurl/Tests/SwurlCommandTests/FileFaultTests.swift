import BytesTestSupport
import Darwin
import Foundation
import Testing

/// Files opened, kept, and removed as the options say, whatever they are.
@Suite(.enabled(if: ParityPrograms.swurl != nil, "needs swurl, built beside the tests"))
struct FileFaultTests {
    /// `--remove-on-error` leaves what isn't a regular file, as curl does.
    @Test(arguments: [ParityPrograms.curl, ParityPrograms.swurl].compactMap(\.self)) func removeOnErrorKeepsAPipe(_ program: String) throws {
        let folder = try TemporaryDirectory(prefix: "swurl")
        defer { folder.remove() }
        let directory = folder.url.path(percentEncoded: false), pipe = "\(directory)/pipe"
        try #require(mkfifo(pipe, 0o600) == 0)
        // Someone who reads, so that opening it to write doesn't wait.
        let reader = open(pipe, O_RDWR | O_NONBLOCK)
        try #require(reader >= 0)
        defer { close(reader) }
        let server = try ScriptedServer()
        server.start([raw("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc")])
        let result = try Program.run(
            program, ["-q", "--no-progress-meter", "--remove-on-error", "-o", "pipe", "http://127.0.0.1:\(server.port)/"], isWholeEnvironment: true, directory: directory, timeout: .seconds(20)
        )
        _ = server.stop()
        #expect(result.exitCode == 18)
        #expect(!result.errors.contains("Removed"))
        #expect(access(pipe, F_OK) == 0)
    }

    /// `-Z --etag-save`: transfers that never start leave no descriptor behind; there may be 40 here.
    @Test(arguments: [["--skip-existing", "-o", "there", "http://127.0.0.1:1/[1-200]"], ["-o", "new", "nothing://127.0.0.1:1/[1-200]"]])
    func parallelETagFilesAreClosed(_ arguments: [String]) throws {
        let folder = try TemporaryDirectory(prefix: "swurl")
        defer { folder.remove() }
        try Data("old".utf8).write(to: folder.url.appending(path: "there"))
        let result = try Program.run(
            "/bin/sh", ["-c", #"ulimit -n 40; exec "$0" "$@""#, #require(ParityPrograms.swurl), "-q", "-Z", "--no-progress-meter", "--etag-save", "etag", "-w", "x\n"] + arguments,
            isWholeEnvironment: true, directory: folder.url.path(percentEncoded: false), timeout: .seconds(20)
        )
        let errors = result.errors
        #expect(errors.split(separator: "\n").count(where: { $0.contains("Failed creating file") }) == 0)
        // Each is told of.
        #expect(result.output == String(repeating: "x\n", count: 200))
    }

    /// A file without an end isn't read for ever where all of it would be parsed.
    @Test(.enabled(if: SecureParity.isRunning, "The servers aren't running (mise run test starts them)"), arguments: ["--cacert", "--cert"])
    func endlessCertificates(_ option: String) throws {
        let folder = try TemporaryDirectory(prefix: "swurl")
        defer { folder.remove() }
        let result = try Program.run(
            #require(ParityPrograms.swurl), ["-q", "-sS", option, "/dev/zero", "https://127.0.0.1:\(SecureParity.port)/"], isWholeEnvironment: true, directory: folder.url.path(percentEncoded: false), timeout: .seconds(20)
        )
        #expect(result.exitCode == (option == "--cert" ? 58 : 77))
    }
}
