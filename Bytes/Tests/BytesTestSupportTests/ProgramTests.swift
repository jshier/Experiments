#if os(macOS)
import BytesTestSupport
import Darwin
import Testing

struct ProgramTests {
    @Test func `more than pipes hold goes in and out`() throws {
        let bytes = SampleBytes.random(1 << 20)
        let result = try Program.run("/bin/cat", [], input: bytes)
        #expect(result.outputBytes == bytes && result.exitCode == 0 && result.errors == "")
        #expect(try Program.run("/bin/cat", [], input: []).outputBytes == [] && Program.run("/bin/cat", []).exitCode == 0)
    }

    /// (`head` goes away before it has read everything.)
    @Test func `input that nobody wants is dropped`() throws {
        let result = try Program.run("/usr/bin/head", ["-c", "3"], input: [UInt8](repeating: 0x61, count: 1 << 20))
        #expect(result.output == "aaa" && result.exitCode == 0)
    }

    @Test func `the folder and the environment`() throws {
        #expect(try Program.run("/bin/pwd", ["-P"], directory: "/usr/lib").output == "/usr/lib\n")
        #expect(try Program.run("/usr/bin/env", [], environment: ["A": "b"], isWholeEnvironment: true).output == "A=b\n")
        let output = try Program.run("/usr/bin/env", [], environment: ["A": "b"]).output
        #expect(output.contains("A=b\n") && output.contains("PATH=/usr/bin:/bin\n") && output.contains("TMPDIR="))
    }

    @Test func `text and bytes of both outputs, and how it ended`() throws {
        let result = try Program.run("/bin/sh", ["-c", "printf 'a\\377'; printf b >&2; exit 3"])
        #expect(result.outputBytes == [0x61, 0xFF] && result.output == "a\u{FFFD}" && result.errorBytes == [0x62] && result.errors == "b" && result.exitCode == 3)
        #expect(try Program.run("/bin/sh", ["-c", "kill -9 $$"]).exitCode == -9)
        #expect(throws: Program.Failure.self) { try Program.run("/nowhere/program", [], input: [1]) }
    }

    @Test func `one that says nothing for too long is stopped`() throws {
        let result = try Program.run("/bin/sh", ["-c", "echo a; exec sleep 1000"], timeout: .milliseconds(300))
        #expect(result.output == "a\n" && result.exitCode == Program.hung)
    }
}
#endif
