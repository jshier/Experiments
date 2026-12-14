import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// The sdk-shaped set (`Tools/test-data fetch sdk-shaped`, made by NativeArchives/Fixtures/sdk-shaped/make-sdk-shaped.sh):
/// a fixed part of the installed macOS SDK, about 90 MB in 6,649 items (headers, frameworks with their symbolic links,
/// 22 levels, every file APFS-compressed, 36 hard-link groups), archived as `aa archive`, `/usr/bin/tar -czf`, and
/// `ditto -c -z` make it, each with the manifest of its reference extractor's tree (`aa extract`, bsdtar, `ditto -x`).
enum SDKShaped {
    static let set = "sdk-shaped"

    /// Whether the set is there.
    static var available: Bool {
        FileManager.default.fileExists(atPath: TestData.directory(set: set).appending(path: "archives.tsv").path(percentEncoded: false))
    }

    /// The archives NativeAEA reads.
    static let archives = ["sdk.aar", "sdk.tar.gz", "sdk.cpgz"]

    static func file(_ name: String) throws -> URL {
        try TestData.file(set: set, name: name)
    }

    /// Extracts `name` into `destination` (made) and returns its statistics and the manifest of what it made.
    static func extract(_ name: String, to destination: URL, options: AEAExtractionOptions = .init()) async throws -> (AEAStatistics, TreeManifest) {
        let started = Int(Date().timeIntervalSince1970)
        let path = try FilePath(file(name).path(percentEncoded: false))
        let statistics: AEAStatistics
        if name.hasSuffix(".aar") {
            let archive = try AppleArchiveFile(path: path)
            defer { archive.close() }
            statistics = try await archive.extract(to: FilePath(destination.path(percentEncoded: false)), options: options)
        } else {
            let archive = try StreamArchive(path: path)
            defer { archive.close() }
            let target = try Destination(FilePath(destination.path(percentEncoded: false)))
            defer { target.close() }
            statistics = try await archive.extract(into: target, options: options)
        }
        return try (statistics, TreeManifest(of: destination, nowAfter: started))
    }

    /// The differences from the reference extractor's tree NativeAEA keeps, by archive, each with its reason: a rule
    /// over the difference's field and values (they're per item, thousands of them), so a new kind of difference fails.
    ///
    /// - Parameter source: The tree as archived (source.json), by path.
    static func isExpected(_ difference: ManifestDifference, in name: String, source: [String: TreeManifest.Item]) -> Bool {
        switch name {
        case "sdk.aar", "sdk.tar.gz":
            // A compressed file's `UF_COMPRESSED` is in the archive (`aa archive`'s `FLG`; bsdtar's file flags) but no
            // codec is (Xcode's archives name one in `AFT`); `aa extract` and bsdtar compress such a file again with
            // their default codec, NativeAEA stores a file compressed only as `AFT` asks
            // (``DiskCompressionMode/archived``): plain, contents equal. (CoverageTests' expected differences,
            // 2026-11-24.)
            difference.field == .flags && difference.expected == "20" && difference.actual == "0"
        case "sdk.cpgz":
            // `ditto -x` gives symbolic links the extraction's time, and the directories it makes links in too (it makes
            // the links after setting the directories' times); NativeAEA keeps the archived times: the source's, to the
            // second (cpio's).
            difference.field == .mtime && difference.expected == "now"
                && source[difference.path].map { "\($0.mtime.prefix { $0 != "." }).000000000" } == difference.actual
        default:
            false
        }
    }
}

@Suite(.bulk, .diskLifetimes, .needs(.fileFlags, .extendedAttributes), .enabled(if: SDKShaped.available, "run `Tools/test-data fetch sdk-shaped` for the SDK-shaped set"))
struct SDKShapedBulkTests {
    /// Each archive, compared item by item with its reference extractor's manifest: exactly the listed differences.
    @Test(arguments: SDKShaped.archives)
    func extractsAsTheReferenceTool(_ name: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let expected = try TreeManifest(contentsOf: SDKShaped.file("\(name).json"))
        let source = try Dictionary(TreeManifest(contentsOf: SDKShaped.file("source.json")).items.map { ($0.path, $0) }) { first, _ in first }
        let (statistics, actual) = try await SDKShaped.extract(name, to: directory.path("out"))
        let differences = actual.differences(from: expected)
        let unexpected = differences.filter { !SDKShaped.isExpected($0, in: name, source: source) }
        // By field, a few of each: thousands of one kind would bury the rest.
        let summary = Dictionary(grouping: unexpected, by: \.field.rawValue).sorted { $0.key < $1.key }.map { field, group in
            "\(field): \(group.count), e.g.\n  " + group.prefix(4).map(\.description).joined(separator: "\n  ")
        }
        let matches = unexpected.isEmpty // Not in the expectation: its value would print every difference.
        #expect(matches, "\(name): \(unexpected.count) of \(differences.count):\n\(summary.joined(separator: "\n"))")
        #expect(actual.items.count == expected.items.count, "\(name)")
        #expect(statistics.duplicatesDropped == 0 && statistics.failures.isEmpty && statistics.unreleasedBuffers == 0, "\(name)")
        #expect(statistics.topLevelNames.isSingle && statistics.topLevelNames.first == Array("MacOSX.sdk".utf8), "\(name)")
    }
}
