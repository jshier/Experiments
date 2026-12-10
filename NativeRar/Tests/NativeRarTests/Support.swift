import BytesTesting
import BytesTestSupport
import DiskTestSupport
import Foundation
import NativeRar
import System
import Testing

/// The RAR samples: `TestData/rar-samples` (`Tools/test-data fetch rar-samples`), or the directory `RAR_SAMPLES`
/// names. Each archive is listed in its `MANIFEST.tsv` (set, file); `passwords.tsv` gives encrypted ones' passwords;
/// `reference/unrar-t.tsv` and `reference/unrar-files.tsv` are unrar 7.30's verdicts (or the directory
/// `RAR_SAMPLES_REFERENCE` names).
enum Samples {
    static var root: URL {
        if let path = ProcessInfo.processInfo.environment["RAR_SAMPLES"], !path.isEmpty { return URL(filePath: path) }
        return TestData.directory(set: "rar-samples")
    }

    static var referenceDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["RAR_SAMPLES_REFERENCE"], !path.isEmpty { return URL(filePath: path) }
        return root.appending(path: "reference")
    }

    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: root.appending(path: "MANIFEST.tsv").path(percentEncoded: false))
    }

    static var hasReference: Bool {
        FileManager.default.fileExists(atPath: referenceDirectory.appending(path: "unrar-t.tsv").path(percentEncoded: false))
    }

    /// A sample's path from its name relative to the root (`set/file`).
    static func path(_ name: String) -> FilePath {
        FilePath(root.appending(path: name).path(percentEncoded: false))
    }

    /// Every sample's name relative to the root, sorted.
    static let names: [String] = {
        guard let text = try? String(contentsOf: root.appending(path: "MANIFEST.tsv"), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").dropFirst().compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 2 else { return nil }
            let set = String(fields[0]), file = String(fields[1])
            // Sources other samples are derived from, and dumps.
            if ["libarchive-test-uu", "clamav-xor", "junrar-corpus"].contains(set) || file.hasSuffix(".exp") { return nil }
            return "\(set)/\(file)"
        }.sorted()
    }()

    /// The RAR5 samples: those that start with RAR5's signature, or have it in their first 4 MiB (self-extractors).
    static let rar5: [String] = names.filter { isRAR5($0) }

    /// The RAR5 samples that open as one volume and have unrar's listing: those whose entries are compared with it.
    static let listedSingles: [String] = rar5.filter { name in
        guard referenceEntries[name] != nil, let archive = try? RarArchive(path: path(name)) else { return false }
        defer { archive.close() }
        return archive.volumePaths.count == 1
    }

    static func isRAR5(_ name: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path(name).string) else { return false }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: 4 << 20) else { return false }
        let signature: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]
        let first = [UInt8](bytes.prefix(8))
        if first == signature { return true }
        // A self-extractor's: RAR5's signature after its stub, unless an older one comes first.
        let older: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
        let all = [UInt8](bytes)
        guard all.count >= 8 else { return false }
        for offset in 1...(all.count - 8) where all[offset] == 0x52 {
            if all[offset..<(offset + 8)].elementsEqual(signature) { return true }
            if all[offset..<(offset + 7)].elementsEqual(older) { return false }
        }
        return false
    }

    /// Each encrypted sample's passwords.
    static let passwords: [String: [String]] = {
        var result: [String: [String]] = [:]
        guard let text = try? String(contentsOf: root.appending(path: "passwords.tsv"), encoding: .utf8) else { return [:] }
        for line in text.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { continue }
            result[String(fields[0]), default: []].append(String(fields[1]))
        }
        return result
    }()

    /// unrar's verdict on a sample without a password: its exit status's name (`ok`, `crc`, `bad-password`, …) and
    /// messages.
    struct Verdict {
        var exit: String
        var messages: String
    }

    static let verdicts: [String: Verdict] = {
        var result: [String: Verdict] = [:]
        guard let text = try? String(contentsOf: referenceDirectory.appending(path: "unrar-t.tsv"), encoding: .utf8) else { return [:] }
        for line in text.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 6, fields[1] == "-" else { continue }
            result[fields[0]] = Verdict(exit: fields[3], messages: fields[5])
        }
        return result
    }()

    /// A sample's entries as unrar lists and tests them, without a password.
    struct ReferenceEntry {
        var name: String
        var type: String
        var size: String
        var test: String
    }

    static let referenceEntries: [String: [ReferenceEntry]] = {
        var result: [String: [ReferenceEntry]] = [:]
        guard let text = try? String(contentsOf: referenceDirectory.appending(path: "unrar-files.tsv"), encoding: .utf8) else { return [:] }
        for line in text.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 14, fields[1] == "-" else { continue }
            result[fields[0], default: []].append(ReferenceEntry(name: unescape(fields[2]), type: fields[3], size: fields[4], test: fields[13]))
        }
        return result
    }()

    /// A reference TSV field, unescaped (`\\`, `\t`, `\r`, `\n`).
    static func unescape(_ field: String) -> String {
        guard field.contains("\\") else { return field }
        var result = ""
        var escaped = false
        for character in field {
            if escaped {
                switch character {
                case "t": result.append("\t")
                case "r": result.append("\r")
                case "n": result.append("\n")
                default: result.append(character)
                }
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                result.append(character)
            }
        }
        return result
    }
}

extension Trait where Self == ConditionTrait {
    /// Runs only when the samples are there.
    static var samples: Self {
        .enabled(if: Samples.isAvailable, "the RAR samples: run Tools/test-data fetch rar-samples (or set RAR_SAMPLES)")
    }

    /// Runs only when the samples and unrar's verdicts on them are there.
    static var reference: Self {
        .enabled(if: Samples.isAvailable && Samples.hasReference, "unrar's verdicts on the RAR samples: run Tools/test-data fetch rar-samples")
    }
}

extension Trait where Self == LifetimeChecks {
    /// Every test: nothing left open under its temporary directories, and no Disk descriptor closed at `deinit`.
    static var diskLifetimes: Self {
        .lifetimeChecked(audit: "descriptors closed at deinit") { try await DiskLifetimes.dropped(during: $0) }
    }
}

/// A tree's items as the tests compare them.
struct TreeItem: Equatable, CustomStringConvertible {
    var path: String
    var type: String
    var mode: String
    var size: Int
    /// Microseconds since 1970.
    var mtime: Int64
    /// A file's SHA-256, a link's target.
    var detail: String

    var description: String { "\(path) \(type) \(mode) \(size) \(mtime) \(detail.prefix(16))" }

    /// The tree under `root`. Items it can't read are made readable first (their modes as they were).
    static func items(of root: URL) throws -> [TreeItem] {
        var modes: [String: String] = [:]
        func walk(_ relative: String) {
            let path = root.path(percentEncoded: false) + (relative.isEmpty ? "" : "/" + relative)
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { return }
            let isDirectory = info.st_mode & S_IFMT == S_IFDIR
            let wanted: mode_t = isDirectory ? 0o700 : 0o400
            if !relative.isEmpty, info.st_mode & wanted != wanted {
                modes[relative] = String(format: "%04o", info.st_mode & 0o7777)
                chmod(path, (info.st_mode & 0o7777) | wanted)
            }
            guard isDirectory else { return }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
                walk(relative.isEmpty ? name : relative + "/" + name)
            }
        }
        walk("")
        let manifest = try TreeManifest(of: root)
        return manifest.items.map { item in
            let type = switch item.type {
            case "file": "f"
            case "directory": "d"
            case "symbolicLink": "l"
            default: item.type
            }
            let parts = item.mtime.split(separator: ".")
            let seconds = Int64(parts[0]) ?? 0
            let nanos = parts.count > 1 ? Int64(parts[1]) ?? 0 : 0
            return TreeItem(
                path: item.path, type: type, mode: modes[item.path] ?? item.mode, size: type == "d" ? 0 : Int(item.size ?? Int64(item.target?.utf8.count ?? 0)),
                mtime: seconds * 1_000_000 + (seconds < 0 ? -(nanos / 1000) : nanos / 1000), detail: item.sha256 ?? item.target ?? "-"
            )
        }
    }

    /// A manifest the generator wrote (manifest.pl's lines).
    static func items(manifest url: URL) throws -> [TreeItem] {
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").map { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            let parts = fields[4].split(separator: ".")
            let seconds = Int64(parts[0])!
            let micros = Int64(parts[1])!
            return TreeItem(
                path: fields[0], type: fields[1], mode: fields[2], size: Int(fields[3])!,
                mtime: seconds * 1_000_000 + (seconds < 0 ? -micros : micros), detail: fields[5]
            )
        }
    }
}

/// Opens a sample, recording what happened.
enum Outcome: Hashable, CustomStringConvertible {
    case opened
    case failed(String)

    var description: String {
        switch self {
        case .opened: "opened"
        case let .failed(kind): kind
        }
    }
}

extension RarError {
    /// The case's name, for tallies.
    var kind: String {
        Mirror(reflecting: self).children.first?.label ?? "\(self)"
    }
}

/// What unar and unrar extract from each RAR5 sample: `TestData/rar-extractions`
/// (TestDataGenerators/make-extractions.sh), or the directory `RAR_EXTRACTIONS` names.
enum Extractions {
    static var root: URL {
        if let path = ProcessInfo.processInfo.environment["RAR_EXTRACTIONS"], !path.isEmpty { return URL(filePath: path) }
        return TestData.directory(set: "rar-extractions")
    }

    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: root.appending(path: "extractions.tsv").path(percentEncoded: false))
    }

    /// Each sample's exit status per tool (`unar`, `unrar`).
    static let exits: [String: [String: String]] = {
        var result: [String: [String: String]] = [:]
        guard let text = try? String(contentsOf: root.appending(path: "extractions.tsv"), encoding: .utf8) else { return [:] }
        for line in text.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 3 else { continue }
            result[fields[0], default: [:]][fields[1]] = fields[2]
        }
        return result
    }()

    static func manifest(_ sample: String, tool: String) throws -> [TreeItem] {
        try TreeItem.items(manifest: root.appending(path: tool).appending(path: "\(sample).manifest"))
    }
}

extension Trait where Self == ConditionTrait {
    /// Runs only when the samples and the reference extractions are there.
    static var extractions: Self {
        .enabled(
            if: Samples.isAvailable && Extractions.isAvailable,
            "the reference extractions: run NativeRar/TestDataGenerators/make-extractions.sh (or set RAR_EXTRACTIONS)"
        )
    }
}
