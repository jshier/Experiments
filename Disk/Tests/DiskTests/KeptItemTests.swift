import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// Attachments given by an entry's path (`Planner.addAttachments(attributes:accessControlList:toPath:tag:)`, a tar's
/// `._NAME`) go to what the extraction made there, never to an item that was in the destination before it and was kept.
@Suite(.diskLifetimes, .ownThreads(timeLimit: .minutes(2))) struct KeptItemTests {
    /// When the attachments come: before their entry, or after it.
    enum Order: CaseIterable, Sendable { case before, after }

    /// The user's items, each at the path of an entry of another kind of plan: `NAME`, all plain files.
    static let kept = ["small", "own", "adds", "large", "hard", "copy", "symbolic", "pipe", "unlisted"]

    /// Every entry's kind, with attachments by its path, over a destination that holds a file of the user's at each:
    /// kept (`.skip`) or refused (`.fail`, going on), each is as it was. Entries with nothing in their way have theirs.
    @Test(
        .needs(.extendedAttributes),
        arguments: [ExistingItemPolicy.skip, .fail].flatMap { policy in Order.allCases.map { (policy, $0) } }, [DuplicatePolicy.fail, .keepLast]
    )
    func keepsTheUsersItemsAsTheyWere(_ existing: (policy: ExistingItemPolicy, order: Order), _ duplicates: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.path("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for name in Self.kept {
            try Data(name.utf8).write(to: out.appending(path: name))
        }
        let before = try readTree(out, including: .all)
        var options = DestinationOptions()
        options.existingItems = existing.policy
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        let order = existing.order
        let files = [Array("archive".utf8), testBytes(70_000, seed: 3, compressible: true)]
        let source = GatedSource(files, pieces: [files[1]])
        let report = try await Extraction.run(into: destination, source: source, settings: duplicateSettings(duplicates)) { (planner: inout Planner<GatedSource>) async throws(DiskError) in
            // Each entry twice: over the user's item, and with nothing in its way.
            for prefix in ["", "new-"] {
                func attach(_ when: Order, _ name: String) throws(DiskError) {
                    guard when == order else { return }
                    try withPath(prefix + name) { path throws(DiskError) in
                        try planner.addAttachments(attributes: testAttribute([7]).span.bytes, accessControlList: RawSpan(), toPath: path)
                    }
                }
                for name in ["small", "own", "adds"] {
                    try attach(.before, name)
                    let path = Array((prefix + name).utf8), own = WriterAttributeTests.blob([("com.example.own", [1])])
                    let token = try await planner.file(
                        EntryPath(validating: path.span.bytes), size: files[0].count, contents: 0, attachments: name == "adds",
                        extendedAttributes: name == "own" ? own.span.bytes : RawSpan()
                    )
                    if name == "adds" { try planner.addExtendedAttributes(own.span.bytes, to: token) }
                    try attach(.after, name)
                }
                try attach(.before, "large")
                let path = Array((prefix + "large").utf8)
                let large = try await planner.beginLargeFile(
                    EntryPath(validating: path.span.bytes), size: files[1].count, first: RawSpan(), minimumPieceSize: files[1].count
                )
                try await planner.piece(-1, of: large, at: 0, count: files[1].count)
                try attach(.after, "large")
                // A file of their own to link and copy, so that what they're given reaches no other entry.
                for name in ["hard", "copy"] {
                    _ = try await planFile(&planner, prefix + "for-" + name, index: 0, size: files[0].count)
                    try attach(.before, name)
                    try withPath(prefix + name) { path throws(DiskError) in
                        try withPath(prefix + "for-" + name) { target throws(DiskError) in
                            if name == "hard" { try planner.hardLink(path, toPath: target) } else { try planner.fileCopy(path, ofPath: target) }
                        }
                    }
                    try attach(.after, name)
                }
                try attach(.before, "symbolic")
                try withPath(prefix + "symbolic") { path throws(DiskError) in try planner.symbolicLink(path, target: Array("for-hard".utf8).span.bytes) }
                try attach(.after, "symbolic")
                try attach(.before, "pipe")
                try withPath(prefix + "pipe") { path throws(DiskError) in try planner.specialFile(path, .fifo) }
                try attach(.after, "pipe")
                try attach(.after, "unlisted")
                try attach(.before, "unlisted")
            }
        }
        let after = try readTree(out, including: .all)
        for name in Self.kept {
            #expect(after[name] == before[name], "\(name): \(String(describing: after[name]))")
        }
        for name in ["small", "own", "adds", "large", "hard", "copy"] {
            #expect(after["new-" + name]?.attributes?["com.example.t"] == [7], "\(name): \(String(describing: after["new-" + name]))")
        }
        #expect(after["new-pipe"]?.kind == .fifo && after["new-symbolic"]?.kind == .symbolicLink && after["new-unlisted"] == nil)
        // Eight entries kept or refused (the unlisted item has none), and nothing else fails.
        #expect(report.skipped == (existing.policy == .skip ? 8 : 0) && report.failures.count == (existing.policy == .fail ? 8 : 0), "\(report)")
    }
}
