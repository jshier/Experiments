import BytesTesting
import BytesTestSupport
import DiskTesting
import DiskTestSupport
import Foundation
import Native7z
import System
import Testing

/// The sdk-shaped set (`Tools/test-data fetch sdk-shaped`, made by NativeArchives/Fixtures/sdk-shaped): a fixed part of
/// the macOS SDK (about 6,600 items, 90 MB, 22 levels, the SDK's symbolic links, one dangling) archived by `7zz a -snl`.
/// Native7z's extraction is compared item by item with the manifest of `7zz x -snld20`'s, made when the set was
/// generated; every difference must be one of the deliberate ones listed (``SDKShaped/differences``).
enum SDKShaped {
    static let set = "sdk-shaped"

    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: TestData.directory(set: set).appending(path: "sdk.7z").path(percentEncoded: false))
    }

    /// A difference Native7z keeps from `7zz x`, and why.
    struct Difference: CustomStringConvertible, Sendable {
        var reason: String
        var matches: @Sendable (ManifestDifference, _ expected: TreeManifest.Item?) -> Bool

        var description: String { reason }
    }

    static let differences: [Difference] = [
        // `7zz x` makes vecLib.framework's target `../../../../…//…` with one `/` (the archive keeps both); Native7z
        // makes links as stored, as every format here does.
        Difference(reason: "link targets as stored (7zz collapses a `//`)") { difference, _ in
            difference.field == .target && difference.actual.contains("//") && difference.actual.replacing("//", with: "/") == difference.expected
        },
    ]
}

@Suite(.bulk, .diskLifetimes, .enabled(if: SDKShaped.isAvailable, "the sdk-shaped set: run Tools/test-data fetch sdk-shaped"))
struct SDKShapedBulkTests {
    @Test func extractsAs7Zip() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zSDK")
        defer { directory.remove() }
        let archive = try SevenZipArchive(path: FilePath(TestData.file(set: SDKShaped.set, name: "sdk.7z").path(percentEncoded: false)))
        let started = Int(Date().timeIntervalSince1970)
        let (summary, root) = try await Fixtures.extract(archive, into: directory)
        #expect(summary.failures.isEmpty && summary.report.duplicatesDropped == 0, "\(summary.failures)")
        #expect(summary.report.topLevelNames.isSingle && summary.report.topLevelNames.first == Array("MacOSX.sdk".utf8))
        let expected = try TreeManifest(contentsOf: TestData.file(set: SDKShaped.set, name: "sdk.7z.json"))
        let actual = try TreeManifest(of: root, nowAfter: started)
        let expectedItems = Dictionary(expected.items.map { (Array($0.path.utf8), $0) }) { first, _ in first }
        let rules = SDKShaped.differences
        var counts = [Int](repeating: 0, count: rules.count)
        var unexplained: [ManifestDifference] = []
        for difference in actual.differences(from: expected) {
            if let rule = rules.indices.first(where: { rules[$0].matches(difference, expectedItems[Array(difference.path.utf8)]) }) {
                counts[rule] += 1
            } else {
                unexplained.append(difference)
            }
        }
        #expect(unexplained.isEmpty, "\(unexplained.count) unexplained:\n\(unexplained.prefix(40).map(\.description).joined(separator: "\n"))")
        print("sdk.7z: \(actual.items.count) items; deliberate differences: \(zip(rules, counts).map { "\($0.reason): \($1)" })")
    }
}
