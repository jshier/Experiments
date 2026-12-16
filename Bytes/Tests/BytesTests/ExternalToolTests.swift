import BytesTestSupport
import Testing

/// `ExternalTool`, the reference tools' runner.
@Suite struct ExternalToolTests {
    /// A tool that exits without reading all of its input (a decoder stopping at damage) doesn't take the test process
    /// with it: the input's writer sees the closed pipe as an error, not `SIGPIPE`. In a child process, so a regression
    /// fails this test instead of ending the run.
    @Test func toolThatStopsReading() async {
        await #expect(processExitsWith: .success) {
            for _ in 0..<5 {
                // 8 MiB: far past a pipe's buffer, so the writer is still writing when `true` exits.
                _ = try ExternalTool.output("/usr/bin/true", [], input: [UInt8](repeating: 0x41, count: 8 << 20))
            }
        }
    }
}
