import BytesTesting
import BytesTestSupport
import Foundation
import Testing
@preconcurrency import UnwrapCommand

/// `--fetch-wkms-key`'s download, with programs of the tests' own in `curl`'s place: nothing here reaches the network.
struct KeyDownloadTests {
    /// Downloads with a shell script in `curl`'s place.
    private static func text(at address: String = "https://example.com/key.pem", script: String, in directory: TemporaryDirectory) async throws -> String {
        let program = directory.url.appending(path: "curl")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        return try await KeyDownload.text(at: address, program: program.path)
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func givesWhatWasSent() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        #expect(try await Self.text(script: "printf 'a key\\n'", in: directory) == "a key\n")
        // The address is the option's value, whatever is in it, and nothing goes through a shell.
        let address = "https://example.com/$(id);`id`&-o#x[1-9]{a,b}"
        let arguments = try await Self.text(at: address, script: "for each in \"$@\"; do echo \"$each\"; done", in: directory)
        #expect(arguments.split(separator: "\n").map(String.init) == KeyDownload.arguments(for: address))
        #expect(KeyDownload.arguments(for: address).suffix(2) == ["--url", address])
        #expect(KeyDownload.arguments(for: address).first == "--disable")
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func refusesWhatIsNoKey() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        func failure(_ script: String) async -> String {
            do { return try await "none: \(Self.text(script: script, in: directory).utf8.count)" } catch { return "\(error)" }
        }
        #expect(await failure("printf partial; exit 22").contains("can't be downloaded"))
        #expect(await failure("head -c \(KeyDownload.limit) /dev/zero") == "none: \(KeyDownload.limit)")
        // One that doesn't end is ended.
        #expect(await failure("exec cat /dev/zero").contains("too large"))
        #expect(await failure("printf '\\377\\376'").contains("not a key"))
        await #expect(throws: (any Error).self) { try await KeyDownload.text(at: "https://example.com", program: directory.url.path + "/nothing") }
        // Nothing at all isn't a key either (an answer without a body).
        #expect(await failure("exit 0").contains("not a key"))
        // What isn't a URL as it's written: nothing that a terminal would obey reaches the message.
        let long = "https://example.com/" + String(repeating: "a", count: 4_000)
        for address in [
            "", "http://example.com/key", "file:///etc/passwd", "-o/tmp/x", "https:/x", "https://a\0b", "https://x/\u{1B}]0;title\u{7}", "https://x/a\nb", "https://x/a b", "https://é.com/", long,
        ] {
            do {
                _ = try await Self.text(at: address, script: "echo reached", in: directory)
                Issue.record("\(address.debugDescription) was fetched")
            } catch {
                #expect("\(error)".utf8.allSatisfy { $0 >= 0x20 && $0 < 0x7F } && "\(error)".utf8.count < 200, "\(address.debugDescription)")
            }
        }
    }

    /// The real one takes these arguments, and nothing but HTTPS with them.
    @Test func curlTakesTheArguments() throws {
        let result = try Program.run("/usr/bin/curl", KeyDownload.arguments(for: "http://127.0.0.1:1/"))
        #expect(result.exitCode == 1, "\(result)") // CURLE_UNSUPPORTED_PROTOCOL
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func endsWhenCancelled() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let started = directory.url.appending(path: "started").path
        #expect(mkfifo(started, 0o600) == 0)
        let download = Task(executorPreference: OwnThreads.executor) {
            // Ignores what this tool ignores, as `curl` would by inheriting it.
            try await Self.text(script: "trap '' TERM INT; echo > '\(started)'; exec sleep 600", in: directory)
        }
        // Opening the pipe waits for the script to write to it.
        let pipe = open(started, O_RDONLY)
        #expect(pipe >= 0)
        close(pipe)
        download.cancel()
        await #expect(throws: CancellationError.self) { try await download.value }
        // One that's cancelled before it begins doesn't.
        let never = Task(executorPreference: OwnThreads.executor) {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Self.text(script: "echo reached", in: directory)
        }
        await #expect(throws: CancellationError.self) { try await never.value }
    }
}
