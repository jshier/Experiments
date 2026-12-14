import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeZip
import Testing

/// The sdk-shaped set (`Tools/test-data fetch sdk-shaped`, made by NativeArchives/Fixtures/sdk-shaped): a fixed part of
/// the macOS SDK (about 6,600 items, 90 MB, 22 levels, the SDK's symbolic links, one dangling) zipped by `ditto -c -k
/// --sequesterRsrc --keepParent` and by Info-ZIP's `zip -r -y`. NativeZip's extraction of each is compared item by
/// item with the manifest of `ditto -x -k`'s, made when the set was generated; every difference must be one of the
/// deliberate ones listed (``SDKShaped/Difference``).
enum SDKShaped {
    static let set = "sdk-shaped"

    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: TestData.directory(set: set).appending(path: "sdk-zip-ry.zip").path(percentEncoded: false))
    }

    /// A difference NativeZip keeps from `ditto -x -k`, and why.
    struct Difference: CustomStringConvertible, Sendable {
        var reason: String
        var matches: @Sendable (ManifestDifference, _ expected: TreeManifest.Item?) -> Bool

        var description: String { reason }
    }

    /// What NativeZip makes differently from `ditto -x -k`, for both archives.
    static let differences: [Difference] = [
        // `ditto -x -k` sets a directory's time before it writes the files in it (so the extraction's time stays), and
        // gives the top directory the extraction's time; NativeZip sets directories' times after their contents, from
        // the archive (to the second, as ZIP keeps them).
        Difference(reason: "directories keep their archived times (ditto's read now)") { difference, expected in
            difference.field == .mtime && expected?.type == "directory" && difference.expected == "now" && difference.actual != "now"
        },
        // Info-ZIP's archive: `ditto -x -k` reads the MS-DOS time (2-second resolution: an odd second reads as the next
        // even one); NativeZip reads Info-ZIP's extended timestamp (UTC seconds), the source's second.
        Difference(reason: "odd seconds from the extended timestamp (ditto's DOS time rounds them up)") { difference, _ in
            guard difference.field == .mtime, let theirs = Int(difference.expected.prefix { $0 != "." }),
                  let ours = Int(difference.actual.prefix { $0 != "." })
            else { return false }
            return theirs == ours + 1 && theirs % 2 == 0
        },
    ]

    /// Extracts `name` with `options`, compares it with `reference`, and checks every difference is listed: the
    /// unexplained ones, and the count of each listed one (for the record).
    static func check(_ name: String, against reference: String, options: sending ZipExtractionOptions = .init()) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeZipSDK")
        defer { directory.remove() }
        let root = directory.path("out")
        let started = Int(Date().timeIntervalSince1970)
        let summary = try await ZipArchive(url: TestData.file(set: set, name: name)).extract(to: FilePath(root.path(percentEncoded: false)), options: options)
        #expect(summary.failures.isEmpty && summary.report.duplicatesDropped == 0, "\(name): \(summary.failures)")
        #expect(summary.report.topLevelNames.isSingle && summary.report.topLevelNames.first == Array("MacOSX.sdk".utf8), "\(name)")
        let expected = try TreeManifest(contentsOf: TestData.file(set: set, name: reference))
        let actual = try TreeManifest(of: root, nowAfter: started)
        let expectedItems = Dictionary(expected.items.map { (Array($0.path.utf8), $0) }) { first, _ in first }
        var counts = [Int](repeating: 0, count: differences.count)
        var unexplained: [ManifestDifference] = []
        for difference in actual.differences(from: expected) {
            if let rule = differences.indices.first(where: { differences[$0].matches(difference, expectedItems[Array(difference.path.utf8)]) }) {
                counts[rule] += 1
            } else {
                unexplained.append(difference)
            }
        }
        #expect(unexplained.isEmpty, "\(name): \(unexplained.count) unexplained:\n\(unexplained.prefix(40).map(\.description).joined(separator: "\n"))")
        print("\(name): \(actual.items.count) items; deliberate differences: \(zip(differences, counts).map { "\($0.reason): \($1)" })")
    }
}

@Suite(.bulk, .diskLifetimes, .needs(.fileFlags, .extendedAttributes), .enabled(if: SDKShaped.isAvailable, "the sdk-shaped set: run Tools/test-data fetch sdk-shaped"))
struct SDKShapedBulkTests {
    /// Finder's Compress: AppleDouble entries under `__MACOSX` merged into their items.
    @Test func extractsDittosArchiveAsDittoDoes() async throws {
        try await SDKShaped.check("sdk-ditto.zip", against: "sdk-ditto.zip.json")
    }

    /// Info-ZIP's `zip -r -y`: links as links, no metadata.
    @Test func extractsInfoZIPsArchiveAsDittoDoes() async throws {
        try await SDKShaped.check("sdk-zip-ry.zip", against: "sdk-zip-ry.zip.json")
    }
}
