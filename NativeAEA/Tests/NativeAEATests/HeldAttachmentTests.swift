import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// A filtered tar extraction's `._NAME` attachments given by path (followups plan item 9): one for a refused file that
/// a selected hard link names reaches the file made for the link, wherever it comes; what's held for entries not
/// selected (yet) is bounded by ``AEAExtractionOptions/maximumMetadataByteCount``, past which the entry that lost its
/// attachments is a failure, and past which again for the paths the walk fails.
@Suite(.diskLifetimes) struct HeldAttachmentTests {
    /// Where `._f` comes, `f` refused and its hard link `l` selected: before `f` not adjoining it (`g` between), after
    /// `f` (before `l`), after `l`, and adjoining `f` (merged into its entry, carried by the second walk).
    enum Layout: String, CaseIterable, Sendable {
        case beforeNotAdjoining, betweenFileAndLink, afterLink, adjoining
    }

    @Test(.needs(.extendedAttributes), arguments: Layout.allCases)
    func refusedFilesAttachmentsReachTheirLateFile(_ layout: Layout) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let double = try TarEdgeTests.entry("._f", DuplicateTests.appleDouble(["user.note": "carried"], in: directory))
        let g = TarEdgeTests.entry("g", Array("other".utf8)), f = TarEdgeTests.entry("f", Array("abc".utf8))
        let l = TarEdgeTests.entry("l", type: "1", link: "f")
        let bytes: [UInt8] = switch layout {
        case .beforeNotAdjoining: double + g + f + l
        case .betweenFileAndLink: g + f + double + l
        case .afterLink: g + f + l + double
        case .adjoining: g + double + f + l
        }
        let archive = try TarEdgeTests.archive(bytes + TarEdgeTests.end, in: directory)
        defer { archive.close() }

        let full = directory.path("full")
        let whole = try await Self.extract(archive, into: full, filter: nil)
        #expect(whole.failures.isEmpty)
        let fullTree = try readTree(full, including: StreamFilterTests.parts)
        #expect(fullTree["l"]?.attributes?["user.note"] == Array("carried".utf8), "\(layout): \(fullTree)")

        let filter = RecordingFilter { name, _, _ in name != "f" }
        let part = directory.path("part")
        let statistics = try await Self.extract(archive, into: part, filter: filter)
        #expect(statistics.failures.isEmpty, "\(layout): \(statistics.failures)")
        #expect(Set(filter.selected) == ["g", "l"])
        let partTree = try readTree(part, including: StreamFilterTests.parts)
        let differences = subsetDifferences(partTree, full: fullTree, selected: Set(filter.selected))
        #expect(differences.isEmpty, "\(layout): \(differences)")
        #expect(partTree["l"]?.attributes?["user.note"] == Array("carried".utf8), "\(layout): \(partTree)")
    }

    /// Where `._l` comes, `f` selected and its hard link `l` refused: before `f` (`g` between), between `f` and `l` not
    /// adjoining either (`g` after it), after `l`, and adjoining `l` (merged into its entry).
    enum RefusedLinkLayout: String, CaseIterable, Sendable {
        case beforeFile, betweenFileAndLink, afterLink, adjoiningLink
    }

    /// A `._l` for a refused tar hard link `l` to the selected file `f`: the whole extraction puts it on the inode `f`
    /// and `l` share, so the filtered one puts it on `f` (the selected tree equals the whole one restricted to it,
    /// extended attributes included).
    @Test(.needs(.extendedAttributes), arguments: RefusedLinkLayout.allCases)
    func refusedLinksAttachmentsReachTheSelectedFile(_ layout: RefusedLinkLayout) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let double = try TarEdgeTests.entry("._l", DuplicateTests.appleDouble(["user.note": "linked"], in: directory))
        let g = TarEdgeTests.entry("g", Array("other".utf8)), f = TarEdgeTests.entry("f", Array("abc".utf8))
        let l = TarEdgeTests.entry("l", type: "1", link: "f")
        let bytes: [UInt8] = switch layout {
        case .beforeFile: double + g + f + l
        case .betweenFileAndLink: f + double + g + l
        case .afterLink: g + f + l + double
        case .adjoiningLink: g + f + double + l
        }
        let archive = try TarEdgeTests.archive(bytes + TarEdgeTests.end, in: directory)
        defer { archive.close() }

        let full = directory.path("full")
        let whole = try await Self.extract(archive, into: full, filter: nil)
        #expect(whole.failures.isEmpty)
        let fullTree = try readTree(full, including: StreamFilterTests.parts)
        // On the inode both names share (Disk takes a hard link's file for attachments by the link's path). Merged into
        // the tar link's own entry (adjoining), the blobs have no entry to go to: a link by path is planned without one.
        let expected = layout == .adjoiningLink ? nil : Array("linked".utf8)
        #expect(fullTree["f"]?.attributes?["user.note"] == expected, "\(layout): \(fullTree)")
        #expect(fullTree["l"]?.attributes?["user.note"] == expected, "\(layout): \(fullTree)")

        let filter = RecordingFilter { name, _, _ in name != "l" }
        let part = directory.path("part")
        let statistics = try await Self.extract(archive, into: part, filter: filter)
        #expect(statistics.failures.isEmpty, "\(layout): \(statistics.failures)")
        #expect(Set(filter.selected) == ["g", "f"])
        let partTree = try readTree(part, including: StreamFilterTests.parts)
        let differences = subsetDifferences(partTree, full: fullTree, selected: Set(filter.selected))
        #expect(differences.isEmpty, "\(layout): \(differences)")
        #expect(partTree["f"]?.attributes?["user.note"] == fullTree["f"]?.attributes?["user.note"], "\(layout): \(partTree)")
    }

    /// Twelve `._rN` (2,000-byte attributes) before their refused files `rN`, links `l0 -> r0` and `l11 -> r11`
    /// selected, 16 KiB held at most: `._r0` is held and reaches `l0`; `._r11`, past the limit, isn't, and `l11` is a
    /// failure (listed, or thrown when the first failure stops the extraction), the rest extracted.
    @Test(.needs(.extendedAttributes), arguments: [false, true])
    func attachmentsPastTheLimitAreFailures(stopsOnFirstFailure: Bool) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let value = String(repeating: "v", count: 2000)
        let double = try DuplicateTests.appleDouble(["user.big": value], in: directory)
        let count = 12
        var bytes: [UInt8] = []
        for index in 0..<count {
            bytes += TarEdgeTests.entry("._r\(index)", double)
        }
        bytes += TarEdgeTests.entry("g", Array("other".utf8))
        for index in 0..<count {
            bytes += TarEdgeTests.entry("r\(index)", Array("file \(index)".utf8))
        }
        bytes += TarEdgeTests.entry("l0", type: "1", link: "r0") + TarEdgeTests.entry("l11", type: "1", link: "r11") + TarEdgeTests.end
        let archive = try TarEdgeTests.archive(bytes, in: directory)
        defer { archive.close() }
        let filter = RecordingFilter { name, _, _ in !name.hasPrefix("r") }
        let out = directory.path("out")
        if stopsOnFirstFailure {
            await #expect(throws: AEAError.disk(.refused(Self.lostMessage(limit: Self.limit, path: "l11")))) {
                _ = try await Self.extract(archive, into: out, filter: filter, limit: Self.limit, stopsOnFirstFailure: true)
            }
            return
        }
        let statistics = try await Self.extract(archive, into: out, filter: filter, limit: Self.limit)
        #expect(statistics.failures.map(\.path) == ["l11"], "\(statistics.failures)")
        if case let .disk(error)? = statistics.failures.first?.error {
            #expect(error == .refused(Self.lostMessage(limit: Self.limit, path: "l11")))
        }
        let tree = try readTree(out, including: StreamFilterTests.parts)
        #expect(tree["l0"]?.attributes?["user.big"] == Array(value.utf8))
        #expect(tree["l11"]?.contents == Array("file 11".utf8) && tree["l11"]?.attributes?["user.big"] == nil, "\(tree["l11"].map { "\($0)" } ?? "none")")
        #expect(tree["g"]?.contents == Array("other".utf8))
    }

    /// A hostile tar: hundreds of `._NAME` entries (90-byte names) for refused files, 16 KiB held at most: once the
    /// paths of those not held take as much, the walk fails, having held no more.
    @Test(.needs(.extendedAttributes)) func manyAttachmentsForRefusedFilesStayBounded() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let double = try DuplicateTests.appleDouble(["user.big": String(repeating: "v", count: 2000)], in: directory)
        var bytes: [UInt8] = []
        let count = 8 + Self.limit / 90 + 2
        for index in 0..<count {
            bytes += TarEdgeTests.entry("._" + Self.longName(index), double)
        }
        bytes += TarEdgeTests.entry("g", Array("other".utf8)) + TarEdgeTests.end
        let archive = try TarEdgeTests.archive(bytes, in: directory)
        defer { archive.close() }
        let filter = RecordingFilter { name, _, _ in name == "g" }
        do {
            _ = try await Self.extract(archive, into: directory.path("out"), filter: filter, limit: Self.limit)
            Issue.record("the walk held every attachment")
        } catch let AEAError.invalidArchive(message) {
            #expect(message.contains("than a filtered extraction holds"), "\(message)")
        }
        // One fewer name past the limit: held what fits, the paths of the rest kept, and nothing extracted lost them.
        bytes = []
        for index in 0..<(count - 4) {
            bytes += TarEdgeTests.entry("._" + Self.longName(index), double)
        }
        bytes += TarEdgeTests.entry("g", Array("other".utf8)) + TarEdgeTests.end
        let fewer = try TarEdgeTests.archive(bytes, "fewer.tar", in: directory)
        defer { fewer.close() }
        let statistics = try await Self.extract(fewer, into: directory.path("fewer"), filter: filter, limit: Self.limit)
        #expect(statistics.failures.isEmpty, "\(statistics.failures)")
    }

    static let limit = 16 << 10

    /// A 90-byte name, distinct per index.
    static func longName(_ index: Int) -> String {
        let digits = String(index)
        return String(repeating: "n", count: 90 - digits.count) + digits
    }

    static func lostMessage(limit: Int, path: String) -> String {
        "the extended attributes and ACL of an AppleDouble (`._NAME`) entry held past \(limit) bytes, for \(path)"
    }

    static func extract(
        _ archive: StreamArchive, into url: URL, filter: any EntryFilter?, limit: Int? = nil, stopsOnFirstFailure: Bool = false
    ) async throws -> AEAStatistics {
        var options = AEAExtractionOptions()
        options.filter = filter
        options.disk.stopsOnFirstFailure = stopsOnFirstFailure
        if let limit { options.maximumMetadataByteCount = limit }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let destination = try Destination(FilePath(url.path(percentEncoded: false)))
        defer { destination.close() }
        let statistics = try await archive.extract(into: destination, options: options)
        #expect(statistics.unreleasedBuffers == 0)
        return statistics
    }
}
