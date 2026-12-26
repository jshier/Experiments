import BytesTesting
import BytesTestSupport
import Disk
import DiskTestSupport
import Foundation
import Native7z
import Testing

/// The fixtures: `TestData/native7z-formats` (`Tools/test-data fetch native7z-formats`), made by 7-Zip's own `7zz`
/// (Fixtures/make-fixtures.sh), each archive with 7-Zip's listing (`.slt`) and the tree `7zz x` extracted (`.manifest`).
enum Fixtures {
    static let set = "native7z-formats"
    static let password = "secret"
    /// `aes-password`'s: long, and beyond ASCII and 16 bits.
    static let longPassword = "pässwörd 日本語 😀 Ελληνικά, forty-odd characters of it"
    static let coders = ["copy", "lzma", "lzma2", "ppmd", "bzip2", "deflate", "deflate64"]
    /// The filters over several LZMA2 blocks: `blocks-…`, and behind AES `aes-blocks-…`.
    static let blockFilters = filters + ["bcj2", "delta7"]
    static let filters = ["bcj", "arm", "armt", "arm64", "ppc", "sparc", "ia64", "riscv", "delta4", "swap2", "swap4"]

    static var directory: URL { TestData.directory(set: set) }

    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: "lzma2.7z").path(percentEncoded: false))
    }

    static func url(_ name: String) throws -> URL {
        try TestData.file(set: set, name: name)
    }

    static func path(_ name: String) throws -> FilePath {
        try FilePath(url(name).path(percentEncoded: false))
    }

    static func archive(_ name: String, password: String? = nil) throws -> SevenZipArchive {
        try SevenZipArchive(path: path("\(name).7z"), password: password)
    }

    /// The archives with a manifest of 7-Zip's extraction, and the password each needs.
    static let extracted: [(name: String, password: String?)] = [
        ("lzma2", nil), ("lzma2-nonsolid", nil), ("lzma2-fast", nil), ("lzma", nil), ("lzma-eos", nil), ("ppmd", nil),
        ("ppmd-order32", nil), ("bzip2", nil), ("bzip2-mt", nil), ("deflate", nil), ("deflate64", nil), ("copy", nil),
        ("copy-plain-header", nil), ("lzma2-plain-header", nil), ("times", nil), ("solid-blocks", nil),
        ("filter-bcj", nil), ("filter-bcj2", nil), ("filter-arm", nil), ("filter-armt", nil), ("filter-arm64", nil),
        ("filter-ppc", nil), ("filter-sparc", nil), ("filter-ia64", nil), ("filter-riscv", nil), ("filter-delta4", nil),
        ("filter-swap2", nil), ("filter-swap4", nil), ("filter-bcj-lzma", nil), ("filter-bcj2-ppmd", nil),
        ("aes", password), ("aes-header", password), ("aes-nonsolid", password), ("aes-data-nonsolid", password), ("aes-copy", password), ("aes-ppmd", password),
        ("aes-bcj2", password), ("lzma2-blocks", nil), ("empty", nil),
        ("aes-lzma", password), ("aes-bzip2", password), ("aes-deflate", password), ("aes-deflate64", password), ("aes-lzma2-blocks", password),
        ("aes-password", longPassword),
    ] + filters.map { ("aes-filter-\($0)", password) } + blockFilters.flatMap { [("blocks-\($0)", nil), ("aes-blocks-\($0)", password)] }
        + coders.flatMap { [("sizes-\($0)", nil), ("aes-sizes-\($0)", password)] }

    /// The archives a debug build takes long to decode (PPMd and bzip2 over 5 MB: tens of seconds each; the filters over blocks, 26 of 8 MB, which
    /// have their own test): left to optimized builds' runs, as the extraction comparison's arguments.
    static let slowInDebug: Set<String> = Set(["ppmd", "ppmd-order32", "aes-ppmd", "filter-bcj2-ppmd", "bzip2", "bzip2-mt", "aes-bzip2"])
        .union(blockFilters.flatMap { ["blocks-\($0)", "aes-blocks-\($0)"] })

    /// ``extracted``, less ``slowInDebug`` in a debug build.
    static var compared: [(name: String, password: String?)] {
        isOptimizedBuild ? extracted : extracted.filter { !slowInDebug.contains($0.name) }
    }

    /// 7-Zip's listing: each item's properties (`Path`, `Size`, `CRC`, `Attributes`, …).
    static func listing(_ name: String) throws -> [[String: String]] {
        let text = try String(contentsOf: url("\(name).slt"), encoding: .utf8)
        var items: [[String: String]] = []
        var current: [String: String]?
        var inItems = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line == "----------" {
                inItems = true
                continue
            }
            guard inItems else { continue }
            if line.isEmpty {
                if let item = current { items.append(item) }
                current = nil
                continue
            }
            guard let separator = line.range(of: " = ") else { continue }
            let key = String(line[..<separator.lowerBound]), value = String(line[separator.upperBound...])
            if current == nil { current = [:] }
            current![key] = value
        }
        if let item = current { items.append(item) }
        return items
    }

    /// An item of a tree: what the manifests record.
    struct Item: Equatable, CustomStringConvertible {
        var path: String
        var type: String
        var mode: String
        var size: Int
        /// Microseconds since 1970.
        var mtime: Int64
        /// A file's SHA-256, a link's target.
        var detail: String

        var description: String { "\(path) \(type) \(mode) \(size) \(mtime) \(detail.prefix(16))" }
    }

    /// 7-Zip's extraction of `name`, from its manifest.
    static func manifest(_ name: String, set: String = set) throws -> [Item] {
        try TabSeparated.rows(contentsOf: TestData.file(set: set, name: "\(name).manifest")).map { fields in
            let parts = fields[4].split(separator: ".")
            let seconds = Int64(parts[0])!
            let micros = Int64(parts[1])!
            return Item(
                path: fields[0], type: fields[1], mode: fields[2], size: Int(fields[3])!,
                mtime: seconds * 1_000_000 + (seconds < 0 ? -micros : micros), detail: fields[5]
            )
        }
    }

    /// The tree under `root`, as the manifests record it.
    static func items(of root: URL) throws -> [Item] {
        let manifest = try TreeManifest(of: root)
        return manifest.items.map { item in
            let type = switch item.type {
            case "file": "f"
            case "directory": "d"
            case "symbolicLink": "l"
            default: item.type
            }
            let parts = item.mtime.split(separator: ".")
            let seconds = Int64(parts[0])!
            let nanos = Int64(parts[1])!
            return Item(
                path: item.path, type: type, mode: item.mode, size: type == "d" ? 0 : Int(item.size ?? Int64(item.target?.utf8.count ?? 0)),
                mtime: seconds * 1_000_000 + (seconds < 0 ? -(nanos / 1000) : nanos / 1000),
                detail: item.sha256 ?? item.target ?? "-"
            )
        }
    }

    /// Every difference between two trees' items, matched by path bytes.
    static func differences(_ actual: [Item], _ expected: [Item]) -> [String] {
        var byPath: [[UInt8]: Item] = [:]
        for item in actual {
            byPath[Array(item.path.utf8)] = item
        }
        var result: [String] = []
        for item in expected {
            guard let found = byPath.removeValue(forKey: Array(item.path.utf8)) else {
                result.append("missing: \(item)")
                continue
            }
            // Times to the microsecond: the manifest rounds a float to six places, the tree's is truncated.
            var matched = found
            if abs(found.mtime - item.mtime) <= 1 { matched.mtime = item.mtime }
            // Where links have no mode of their own (Linux: always 0777), the manifests' are macOS's.
            if item.type == "l", !TestDisk.current.has(.symbolicLinkModes) { matched.mode = item.mode }
            if matched != item { result.append("expected \(item), got \(found)") }
        }
        for item in byPath.values {
            result.append("unexpected: \(item)")
        }
        return result.sorted()
    }

    /// Extracts `archive` into a new directory under `directory`: its summary and the extracted root.
    static func extract(
        _ archive: SevenZipArchive, into directory: TemporaryDirectory, name: String = "out", options: SevenZipExtractionOptions = .init()
    ) async throws -> (SevenZipSummary, URL) {
        let root = directory.path(name)
        let summary = try await archive.extract(to: FilePath(root.path(percentEncoded: false)), options: options)
        return (summary, root)
    }
}

extension Trait where Self == ConditionTrait {
    /// Runs only when the fixtures are there.
    static var fixtures: Self {
        .enabled(if: Fixtures.isAvailable, "the fixtures: run Tools/test-data fetch native7z-formats")
    }
}
