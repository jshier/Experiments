import Bytes
import BytesAsync
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import Testing

// Every archive a TestData set lists in a `tree.tsv` (Tools/tree-manifest: what its reference tool expands it to), expanded and
// verified, whole. Run by Tools/bulk-tests, in release, apart from the other tests: the manifest declares this target only then.

/// An archive, and what it expands to.
struct BulkArchive: CustomTestStringConvertible, Sendable {
    /// An item, as its line in the manifest has it: `content` is a file's SHA-256 or a link's target.
    struct Item: Equatable, Sendable {
        var kind: String, size: Int, content: String
    }

    let name: String
    let url: URL
    var items: [String: Item] = [:]
    var byteCount = 0

    var testDescription: String { name }

    /// Every archive listed that's there, the largest first, so that none is left to run alone at the end.
    static let all: [BulkArchive] = {
        let sets = (try? FileManager.default.contentsOfDirectory(at: TestData.root, includingPropertiesForKeys: nil)) ?? []
        var archives: [BulkArchive] = []
        for set in sets.sorted(by: { $0.path < $1.path }) {
            guard let text = try? String(contentsOf: set.appending(path: "tree.tsv"), encoding: .utf8) else { continue }
            // `bulk-trees` lists other sets' archives; any other set, its own.
            let base = set.lastPathComponent == "bulk-trees" ? TestData.root : set
            for line in text.split(separator: "\n") {
                let fields = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
                guard fields.count == 5, let size = Int(fields[2]) else { fatalError("\(set.lastPathComponent)/tree.tsv: \(line)") }
                if archives.last?.name != fields[0] || archives.last?.url != base.appending(path: fields[0]) {
                    archives.append(BulkArchive(name: fields[0], url: base.appending(path: fields[0])))
                }
                archives[archives.count - 1].items[unescaped(fields[4])] = Item(kind: fields[1], size: size, content: fields[3])
                archives[archives.count - 1].byteCount += size
            }
        }
        return archives.filter { FileManager.default.fileExists(atPath: $0.url.path(percentEncoded: false)) }.sorted { $0.byteCount > $1.byteCount }
    }()

    private static func unescaped(_ text: String) -> String {
        guard text.contains("\\") else { return text }
        return text.replacing("\\n", with: "\n").replacing("\\t", with: "\t").replacing("\\\\", with: "\\")
    }
}

@Suite(.diskLifetimes, .enabled(if: isOptimizedBuild, "optimized builds only: Tools/bulk-tests")) struct ArchiveBulkTests {
    /// What's being written at once: a few large archives, or many small ones.
    static let room = AsyncByteBudget(capacity: 8 << 30)

    @Test(arguments: BulkArchive.all) func expandsAsItsReferenceDoes(_ expected: BulkArchive) async throws {
        let share = min(max(expected.byteCount, 64 << 20), Self.room.capacity)
        try #require(await Self.room.acquire(bytes: share))
        defer { Self.room.release(share) }

        let directory = try TemporaryDirectory(prefix: "ArchiveBulkTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let archive = try Archive.open(FilePath(expected.url.path(percentEncoded: false)))
        defer { archive.close() }
        #expect(archive.problems.isEmpty, "\(expected.name) is called damaged")
        let out = directory.url.appending(path: "out")
        let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)))
        #expect(summary.failures.isEmpty, "\(expected.name): \(summary.failures.prefix(3))")

        let found = try await Self.items(in: out)
        // Told apart, a few of each: a whole tree's difference would be megabytes.
        let missing = expected.items.keys.filter { found[$0] == nil }.sorted(), extra = found.keys.filter { expected.items[$0] == nil }.sorted()
        #expect(missing.isEmpty, "\(expected.name): \(missing.count) missing, \(missing.prefix(3))")
        #expect(extra.isEmpty, "\(expected.name): \(extra.count) extra, \(extra.prefix(3))")
        let different = expected.items.filter { path, item in found[path].map { $0 != item } ?? false }.sorted { $0.key < $1.key }
        #expect(different.isEmpty, "\(expected.name): \(different.count) different, \(different.prefix(3).map { "\($0.key): \($0.value), found \(found[$0.key]!)" })")
    }

    @Test(arguments: BulkArchive.all) func verifies(_ expected: BulkArchive) async throws {
        let archive = try Archive.open(FilePath(expected.url.path(percentEncoded: false)))
        defer { archive.close() }
        let failures = try await archive.verify()
        #expect(failures.isEmpty, "\(expected.name): \(failures.prefix(3))")
    }

    /// The tree at `root` as the manifests list one, its files hashed on every core.
    private static func items(in root: URL) async throws -> [String: BulkArchive.Item] {
        let tree = try Array(readTree(root, including: .size))
        return try await withThrowingTaskGroup(of: [(String, BulkArchive.Item)].self) { group in
            let share = max(1, tree.count / 256 + 1)
            for start in stride(from: 0, to: tree.count, by: share) {
                group.addTask {
                    try tree[start..<min(start + share, tree.count)].map { path, item in
                        switch item.kind {
                        case .directory: return (path, BulkArchive.Item(kind: "d", size: 0, content: "-"))
                        case .symbolicLink: return (path, BulkArchive.Item(kind: "l", size: 0, content: item.linkTarget ?? ""))
                        case .file:
                            let size = Int(item.size ?? 0), place = root.appending(path: path).path(percentEncoded: false)
                            // (A package may keep a file from its own owner: `etc/shadow`.)
                            if item.mode & 0o400 == 0 { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: place) }
                            let file = try size > 0 ? MappedFile(path: FilePath(place)) : nil
                            let digest = file.map { SHA256.hash($0.bytes) } ?? SHA256.hash(RawSpan())
                            return (path, BulkArchive.Item(kind: "f", size: size, content: String(hexadecimal: digest.span.bytes)))
                        case .fifo, .other: return (path, BulkArchive.Item(kind: "o", size: 0, content: "-"))
                        }
                    }
                }
            }
            var items: [String: BulkArchive.Item] = [:]
            for try await part in group { items.merge(part) { first, _ in first } }
            return items
        }
    }
}
