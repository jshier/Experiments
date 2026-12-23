#if DEBUG && canImport(Darwin)
import BytesTestSupport
import Disk
import DiskTesting
import Synchronization
import Testing

/// The debug builds' check for file system calls on the main thread: Disk's own calls and a client's, there and not
/// elsewhere.
@Suite(.diskLifetimes) struct MainThreadCallsTests {
    private final class Calls: Sendable {
        let names = Mutex<[String]>([])
    }

    private nonisolated static func openAndClose(_ directory: TemporaryDirectory) throws {
        try Destination(directory.filePath("Made")).close()
        MainThreadCalls.note("a client's")
    }

    /// On the main actor because the main thread is what's checked.
    @Test @MainActor func `calls on the main thread are reported`() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let calls = Calls()
        try await MainThreadCalls.reporting(to: { call in calls.names.withLock { $0.append(call) } }) {
            try Self.openAndClose(directory)
        }
        let names = calls.names.withLock { $0 }
        #expect(names.contains("openat") && names.contains("close") && names.last == "a client's")
    }

    @Test func `calls on other threads aren't`() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let calls = Calls()
        try await MainThreadCalls.reporting(to: { call in calls.names.withLock { $0.append(call) } }) {
            try Self.openAndClose(directory)
        }
        #expect(calls.names.withLock { $0 } == [])
    }
}
#endif
