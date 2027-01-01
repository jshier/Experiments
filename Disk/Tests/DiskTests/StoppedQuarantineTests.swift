import BytesAsync
import BytesTesting
import BytesTestSupport
import Darwin
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// What an extraction leaves that stops before its end: every item there has the destination's quarantine, folders too (a bundle is judged by
/// its folder's), however far the extraction got.
@Suite(.diskLifetimes, .needs(.extendedAttributes)) struct StoppedQuarantineTests {
    /// How an extraction stops.
    enum Stop: CaseIterable { case fileFails, planThrows, cancelled }

    private static func isMarked(_ url: URL) -> Bool {
        // Unsafe: asks for the attribute's size. Safe: no buffer is passed.
        unsafe getxattr(url.path(percentEncoded: false), "com.apple.quarantine", nil, 0, 0, 0) > 0
    }

    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: Stop.allCases, [300, 3_000])
    func everythingLeftIsQuarantined(_ stop: Stop, _ count: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = [UInt8](repeating: 0x41, count: 900)
        let source = ArraySource([[UInt8]](repeating: bytes, count: count), failingAfterWriting: stop == .fileFails ? [count - 1] : [])
        var options = DestinationOptions()
        options.quarantine = Quarantine(value: Array("0083;673e3000;Safari;".utf8))
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        await #expect(throws: (any Error).self) {
            _ = try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                for index in 0..<count {
                    if index % 10 == 0 {
                        try withPath("\(index / 10).app/Contents") { path throws(DiskError) in _ = try planner.directory(path, metadata: EntryMetadata(mode: 0o755)) }
                    }
                    _ = try await planFile(&planner, "\(index / 10).app/Contents/\(index)", index: index, size: bytes.count, tag: index)
                }
                switch stop {
                case .fileFails: break
                case .planThrows: throw .refused("the plan's own error")
                case .cancelled: withUnsafeCurrentTask { unsafe $0?.cancel() }
                }
            }
        }
        // (The folder itself is the caller's.)
        let left = try FileManager.default.subpathsOfDirectory(atPath: directory.path("out").path(percentEncoded: false))
        #expect(!left.isEmpty)
        let unmarked = left.filter { !Self.isMarked(directory.path("out/\($0)")) }
        #expect(unmarked.isEmpty, "\(unmarked.count) of \(left.count): \(unmarked.prefix(5))")
    }
}
