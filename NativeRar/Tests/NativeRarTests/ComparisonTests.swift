import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeRar
import Testing

/// Every RAR5 sample unrar extracts whole: extracted, and compared item by item with what unrar and unar made.
@Suite(.extractions, .diskLifetimes)
struct ComparisonTests {
    /// The samples unrar extracts without an error: each set once (from its first volume).
    static var compared: [String] {
        Samples.rar5.filter { name in
            guard Extractions.exits[name]?["unrar"] == "0", let archive = try? RarArchive(path: Samples.path(name)) else { return false }
            return archive.volumePaths.first == Samples.path(name)
        }
    }

    /// Our extraction of `name` into `directory`: the summary and the tree.
    static func extract(_ name: String, into directory: TemporaryDirectory) async throws -> (RarSummary, [TreeItem]) {
        let archive = try RarArchive(path: Samples.path(name))
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        // unar's modes (0666 and 0777 less the umask), which it compares with.
        options.appliesUnixModes = false
        let root = directory.path("out")
        let summary = try await archive.extract(to: FilePath(root.path(percentEncoded: false)), options: options)
        return try (summary, TreeItem.items(of: root))
    }

    /// Differences in what's extracted (paths, types, sizes, contents, link targets) from `expected`.
    static func contentDifferences(_ actual: [TreeItem], _ expected: [TreeItem]) -> [String] {
        compare(actual, expected) { a, b in a.type == b.type && a.size == b.size && a.detail == b.detail }
    }

    /// Differences in one field (`mode`, `mtime`) from `expected`, for the items both have of the same type. Times the
    /// reference set when it ran (the archive has none) aren't compared.
    static func fieldDifferences(_ actual: [TreeItem], _ expected: [TreeItem], field: String) -> [String] {
        // The earlier of its birth and modification: Linux has no birth time to report through a container's mount.
        let attributes = try? FileManager.default.attributesOfItem(atPath: Extractions.root.appending(path: "extractions.tsv").path(percentEncoded: false))
        let made = [attributes?[.creationDate] as? Date, attributes?[.modificationDate] as? Date].compactMap(\.self).min()
        let generated = Int64(made?.timeIntervalSince1970 ?? 0) - 3600
        var byPath: [[UInt8]: TreeItem] = [:]
        for item in actual {
            byPath[Array(item.path.utf8)] = item
        }
        var result: [String] = []
        for item in expected {
            guard let found = byPath[Array(item.path.utf8)], found.type == item.type else { continue }
            switch field {
            case "mode":
                if found.mode != item.mode, item.type != "l" { result.append("mode \(item.path): expected \(item.mode), got \(found.mode)") }
            default:
                if item.mtime < generated * 1_000_000, abs(found.mtime - item.mtime) > 1 {
                    result.append("mtime \(item.path) \(item.type): expected \(item.mtime), got \(found.mtime)")
                }
            }
        }
        return result.sorted()
    }

    static func compare(_ actual: [TreeItem], _ expected: [TreeItem], _ same: (TreeItem, TreeItem) -> Bool) -> [String] {
        var byPath: [[UInt8]: TreeItem] = [:]
        for item in actual {
            byPath[Array(item.path.utf8)] = item
        }
        var result: [String] = []
        for item in expected {
            guard let found = byPath.removeValue(forKey: Array(item.path.utf8)) else {
                result.append("missing: \(item)")
                continue
            }
            if !same(found, item) { result.append("expected \(item), got \(found)") }
        }
        for item in byPath.values {
            result.append("unexpected: \(item)")
        }
        return result.sorted()
    }

    /// Where unar's tree differs from unrar's (and ours), and why.
    static let unarDiffers: [String: String] = [
        // unar makes hard links and file copies as symbolic links; unrar (and NativeRar) as hard links and copies.
        "junrar/test/resources/com/github/junrar/links/rar5-links-hostile.rar": "links",
        "junrar/test/resources/com/github/junrar/links/rar5-links.rar": "links",
        "libarchive-test/test_read_format_rar5_hardlink.rar": "links",
        "libarchive-test/test_read_format_rar5_unicode.rar": "links",
        "rarfile/rar5-dups.rar": "links",
        "rarfile/rar5-hlink.rar": "links",
        // unar decodes these damaged or edge-case streams differently from unrar (an empty file, other bytes).
        "libarchive-test/test_read_format_rar5_bad_tables.rar": "decoding",
        "libarchive-test/test_read_format_rar5_solid_window_grow.rar": "decoding",
        "libarchive-test/test_read_format_rar5_solid_window_history.rar": "decoding",
        // unar writes names decomposed (NFD); unrar and NativeRar as stored (NFC).
        "rarfile/rar5-subdirs.rar": "names",
    ]

    /// Our tree is unrar's (paths, types, sizes, contents, link targets, modification times), with unar's modes; and
    /// unar's, but for the samples ``unarDiffers`` lists.
    @Test(arguments: compared) func againstReferences(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarComparison")
        defer { directory.remove() }
        let (summary, items) = try await Self.extract(name, into: directory)
        #expect(summary.failures.isEmpty, "\(summary.failures)")
        #expect(summary.skipped.allSatisfy { $0.reason == .olderVersion }, "\(summary.skipped.map { ($0.entry.path, $0.reason) })")
        let unrar = try Extractions.manifest(name, tool: "unrar")
        let unar = try Extractions.manifest(name, tool: "unar")
        #expect(Self.contentDifferences(items, unrar) == [])
        #expect(Self.fieldDifferences(items, unrar, field: "mtime") == [])
        #expect(Self.fieldDifferences(items, unar, field: "mode") == [])
        let unarContent = Self.contentDifferences(items, unar)
        #expect(unarContent.isEmpty == (Self.unarDiffers[name] == nil), "\(unarContent)")
    }

    /// Samples with links whose targets leave the destination: unrar skips them (exit 1, a warning), and so do we; the
    /// rest is unrar's tree.
    @Test(arguments: [
        "rarfile/rar5-evil-symlink-traversal.rar", "rarfile/rar5-symlink-unix.rar", "rarfile/rar5-symlink-win.rar",
    ])
    func unsafeLinks(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarLinks")
        defer { directory.remove() }
        let (summary, items) = try await Self.extract(name, into: directory)
        #expect(summary.failures.isEmpty, "\(summary.failures)")
        #expect(!summary.skipped.isEmpty && summary.skipped.allSatisfy { $0.reason == .unsafeLink })
        #expect(try Self.contentDifferences(items, Extractions.manifest(name, tool: "unrar")) == [])
    }

    /// With `appliesUnixModes`, a Unix archive's modes are unrar's, less the umask.
    @Test(arguments: [
        "rarfile/rar5-readonly-unix.rar", "libarchive-test/test_read_format_rar5_arm.rar", "junrar/test/resources/com/github/junrar/rar5-nochecksum.rar",
        "libarchive-test/test_read_format_rar5_stored_manyfiles.rar",
    ])
    func unixModes(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarModes")
        defer { directory.remove() }
        let archive = try RarArchive(path: Samples.path(name))
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.appliesUnixModes = true
        let root = directory.path("out")
        let summary = try await archive.extract(to: FilePath(root.path(percentEncoded: false)), options: options)
        #expect(summary.failures.isEmpty)
        let umask = UInt16(Umask.current)
        let expected = try Extractions.manifest(name, tool: "unrar").map { item in
            var item = item
            item.mode = String(format: "%04o", UInt16(item.mode, radix: 8)! & ~umask)
            return item
        }
        #expect(try Self.fieldDifferences(TreeItem.items(of: root), expected, field: "mode") == [])
    }
}
