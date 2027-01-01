import Bytes
import BytesTestSupport
import Disk
import DiskTestSupport
import Foundation
import NativeArchives
import Testing

// The cross-format collision matrix (LESSONS.md, "Names an archive repeats, full and read-only volumes"):
// the measurement's cases (a)–(e) (`~/Scratch/step7-measure.noindex/REPORT.md`), plus (e) in the other order, as zip,
// aar, tar, tar.gz, cpio, and 7z, in the three modes, on a volume. What each row should leave is computed by a model of
// the policy over the volume's own folding (confirmed on the volume with exclusive creates), so one table serves every
// volume type.
//
// Names are bytes throughout: Swift's `String ==` treats `é` composed and decomposed as equal, which is exactly what
// the matrix must tell apart.

/// The entries' contents, as the measurement's archives hold them: anything else on disk shows as `other(SIZE)`.
enum CollisionContents {
    static let first = Array("1st entry: first\n".utf8)
    static let second = Array("2nd entry: the second, longer\n".utf8)
    /// The trailing entry of the archives `-d` and `--overwrite` extract: extracted whatever the pair did.
    static let after = Array("after\n".utf8)

    static func label(_ contents: [UInt8]) -> String {
        switch contents {
        case first: "1st"
        case second: "2nd"
        case after: "after"
        default: "other(\(contents.count))"
        }
    }
}

/// A pair of entries that are one item on some volume.
enum CollisionCase: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// One path twice.
    case a
    /// `Readme.txt`, then `README.txt`.
    case b
    /// `é.txt` composed (`c3 a9`), then decomposed (`65 cc 81`).
    case c
    /// `Docs/a.txt`, then `docs/b.txt`: directories that merge.
    case d
    /// A file `data`, then `DATA/x.txt`.
    case e
    /// `DATA/x.txt`, then a file `data`: the directory first.
    case e2

    var testDescription: String { "(\(rawValue))" }

    /// The two entries' paths, in archive order.
    var paths: (String, String) {
        switch self {
        case .a: ("dup.txt", "dup.txt")
        case .b: ("Readme.txt", "README.txt")
        // Unicode scalars as written: Swift keeps them (it compares canonically, but never normalizes storage).
        case .c: ("\u{E9}.txt", "e\u{301}.txt")
        case .d: ("Docs/a.txt", "docs/b.txt")
        case .e: ("data", "DATA/x.txt")
        case .e2: ("DATA/x.txt", "data")
        }
    }
}

/// The formats that can hold every case, and how each reference tool is made to write them.
enum CollisionFormat: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case zip, aar, tar, tarGz = "tar.gz", cpio, sevenZip = "7z"

    var testDescription: String { rawValue }

    /// The formats written by tools every Mac has.
    static let everyMac: [CollisionFormat] = [.zip, .aar, .tar, .tarGz, .cpio]

    /// Homebrew's 7-Zip (`brew install sevenzip`), if installed.
    static let sevenZipTool = ExternalTool.locate("7zz")

    /// The system's bsdtar, whose `-s` renames the placeholders (macOS's `tar` is a link to it; GNU tar's options are
    /// different).
    static let tarTool = ExternalTool.systemTool("bsdtar")

    /// Apple Archive's `aa` (macOS only).
    static let appleArchiveTool = ExternalTool.systemTool("aa")

    /// The tool that writes the format; `nil` where there's none. (A zip is written here, byte by byte.)
    var writer: String? {
        switch self {
        case .zip: "zip"
        case .aar: Self.appleArchiveTool
        case .tar, .tarGz, .cpio: Self.tarTool
        case .sevenZip: Self.sevenZipTool
        }
    }

    /// The formats this machine can write: every Mac's (where their tools are), 7z only with `7zz`.
    static var available: [CollisionFormat] { allCases.filter { $0.writer != nil } }
}

/// What a row extracts: a file (its contents) or a directory, at a path of bytes.
struct CollisionEntry {
    var path: [UInt8]
    /// `nil`: a directory.
    var contents: [UInt8]?
}

/// How the extraction is asked for: the three modes `unwrap` and the app use.
enum CollisionMode: String, CaseIterable, Sendable {
    /// `ArchiveExpansion.expand`: Archive Utility's, the first kept (`.keepFirst`).
    case beside
    /// `-d`: `Archive.extract(to:)` with the default options (`.fail`: the later fails without stopping).
    case directory = "-d"
    /// `-d --overwrite`: `existingItems = .replace`, `duplicates = .keepLast` (the later replaces the earlier).
    case overwrite = "--overwrite"

    var policy: DuplicatePolicy {
        switch self {
        case .beside: .keepFirst
        case .directory: .fail
        case .overwrite: .keepLast
        }
    }
}

/// How a volume treats names, as the measurement found (`REPORT.md`, "How the volumes treat the names"; FAT from the
/// plan review's pairs and Disk's `DuplicateBulkTests`): NFC and NFD are one name everywhere; case folds everywhere
/// but case-sensitive APFS; APFS keeps the creating spelling, the others are compared decomposed (HFS+ and exFAT
/// store NFD).
struct VolumeRules: Sendable, CustomStringConvertible {
    var description: String
    var foldsCase: Bool
    /// The spelling an item was made with is the one `readdir` returns.
    var keepsSpelling: Bool
    /// `._NAME` files beside every item (exFAT and FAT keep extended attributes that way).
    var hasAppleDoubles: Bool

    static let apfs = VolumeRules(description: "APFS", foldsCase: true, keepsSpelling: true, hasAppleDoubles: false)

    init(description: String, foldsCase: Bool, keepsSpelling: Bool, hasAppleDoubles: Bool) {
        self.description = description
        self.foldsCase = foldsCase
        self.keepsSpelling = keepsSpelling
        self.hasAppleDoubles = hasAppleDoubles
    }

    init(_ fileSystem: TestVolume.FileSystem) {
        description = fileSystem.rawValue
        foldsCase = fileSystem != .caseSensitiveAPFS
        keepsSpelling = fileSystem == .apfs || fileSystem == .caseSensitiveAPFS
        hasAppleDoubles = fileSystem == .exFAT || fileSystem == .fat32
    }

    /// Whether two names are one on this volume.
    func same(_ first: [UInt8], _ second: [UInt8]) -> Bool {
        folded(first) == folded(second)
    }

    private func folded(_ name: [UInt8]) -> [UInt8] {
        let decomposed = Self.decomposed(name)
        guard foldsCase else { return decomposed }
        return Array(String(decoding: decomposed, as: UTF8.self).lowercased().utf8)
    }

    /// A name as it's compared on disk: as made on APFS, decomposed elsewhere.
    func spelling(_ name: [UInt8]) -> [UInt8] {
        keepsSpelling ? name : Self.decomposed(name)
    }

    static func decomposed(_ name: [UInt8]) -> [UInt8] {
        Array(String(decoding: name, as: UTF8.self).decomposedStringWithCanonicalMapping.utf8)
    }

    /// What the volume itself says, in `directory`: whether `first` and `second` are one name (the second's exclusive
    /// create fails `EEXIST`), as Disk's planner confirms candidates. Both removed after.
    static func probe(_ first: String, _ second: String, in directory: URL) throws -> Bool {
        let folder = FilePath(directory.path(percentEncoded: false)).appending("probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: folder.string, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: folder.string) }
        // System's calls, not Foundation's: Foundation decomposes names before they reach the file system.
        let made = try FileDescriptor.open(folder.appending(first), .writeOnly, options: [.create, .exclusiveCreate], permissions: .ownerReadWrite)
        try made.close()
        do {
            let other = try FileDescriptor.open(folder.appending(second), .writeOnly, options: [.create, .exclusiveCreate], permissions: .ownerReadWrite)
            try other.close()
            try? FileManager.default.removeItem(atPath: folder.appending(second).string)
            return false
        } catch Errno.fileExists {
            return true
        }
    }

    /// Checks the rules against the volume at `directory` for the case and normalization pairs.
    func confirm(in directory: URL) throws {
        let (readme, upper) = CollisionCase.b.paths
        let (composed, decomposed) = CollisionCase.c.paths
        #expect(try Self.probe(readme, upper, in: directory) == foldsCase, "\(self): case folding")
        #expect(try Self.probe(composed, decomposed, in: directory), "\(self): NFC and NFD as one name")
    }
}

/// A model of Disk's duplicate policy (`DuplicatePolicy`) over a volume's rules: what an extraction of `entries`
/// leaves, which entries are dropped or replaced, and which fail.
struct CollisionModel {
    final class Node {
        var name: [UInt8]
        /// `nil`: a directory.
        var contents: [UInt8]?
        var children: [Node] = []

        init(name: [UInt8], contents: [UInt8]?) {
            self.name = name
            self.contents = contents
        }
    }

    let policy: DuplicatePolicy
    let rules: VolumeRules
    let root = Node(name: [], contents: nil)
    /// Entries dropped (`.keepFirst`) or replaced (`.keepLast`): the report's `duplicatesDropped`.
    var dropped = 0
    /// Entries that failed (`.fail`; a kind that can't replace another under `.keepLast`).
    var failures: [[UInt8]] = []

    init(policy: DuplicatePolicy, rules: VolumeRules, entries: [CollisionEntry]) {
        self.policy = policy
        self.rules = rules
        for entry in entries {
            apply(entry)
        }
    }

    private func child(of directory: Node, named name: [UInt8]) -> Node? {
        directory.children.first { rules.same($0.name, name) }
    }

    /// One entry that collides with an earlier item of another kind, or the same kind under `.fail`.
    private mutating func collide(_ entry: CollisionEntry, replacing earlier: Node?) {
        switch policy {
        case .keepFirst:
            dropped += 1
        case .fail:
            failures.append(entry.path)
        case .keepLast:
            guard let earlier, let contents = entry.contents, earlier.contents != nil else {
                // A file never replaces a directory, nor a directory a file.
                failures.append(entry.path)
                return
            }
            dropped += 1
            earlier.name = entry.path.split(separator: UInt8(ascii: "/")).last.map(Array.init) ?? entry.path
            earlier.contents = contents
        }
    }

    private mutating func apply(_ entry: CollisionEntry) {
        let components = entry.path.split(separator: UInt8(ascii: "/")).map(Array.init)
        var directory = root
        for component in components.dropLast() {
            if let existing = child(of: directory, named: component) {
                // An entry beneath a file is the directory that path would need: a directory against a file.
                guard existing.contents == nil else { return collide(CollisionEntry(path: entry.path, contents: nil), replacing: nil) }
                directory = existing
            } else {
                let made = Node(name: component, contents: nil)
                directory.children.append(made)
                directory = made
            }
        }
        let leaf = components.last!
        guard let existing = child(of: directory, named: leaf) else {
            directory.children.append(Node(name: leaf, contents: entry.contents))
            return
        }
        // Directories merge, the first's spelling kept.
        if existing.contents == nil, entry.contents == nil { return }
        collide(entry, replacing: existing)
    }

    /// The tree as `render` prints one.
    var rendered: [String] {
        var lines: [String] = []
        func walk(_ node: Node, _ prefix: [UInt8]) {
            for child in node.children {
                let path = prefix + rules.spelling(child.name)
                lines.append(CollisionMatrix.render(path, child.contents))
                if child.contents == nil { walk(child, path + [UInt8(ascii: "/")]) }
            }
        }
        walk(root, [])
        return lines.sorted()
    }
}

/// Building the archives, running a row, and checking what it left.
enum CollisionMatrix {
    /// The entries of `kase` as `format` stores them, in archive order (a trailing `after.txt` if `trailed`): 7-Zip's
    /// `a` lists a directory's entry first, before every file.
    static func entries(_ kase: CollisionCase, _ format: CollisionFormat, trailed: Bool) -> [CollisionEntry] {
        let (first, second) = kase.paths
        var files = [
            CollisionEntry(path: Array(first.utf8), contents: CollisionContents.first),
            CollisionEntry(path: Array(second.utf8), contents: CollisionContents.second),
        ]
        if trailed { files.append(CollisionEntry(path: Array("after.txt".utf8), contents: CollisionContents.after)) }
        guard format == .sevenZip else { return files }
        let directories = files.compactMap { entry -> CollisionEntry? in
            let components = entry.path.split(separator: UInt8(ascii: "/"))
            return components.count > 1 ? CollisionEntry(path: Array(components[0]), contents: nil) : nil
        }
        return directories + files
    }

    // MARK: Building

    /// Writes `kase` as `format` into `directory` (named `CASE.EXT`, so its folder is the case's name), from files the
    /// tool renames into the colliding names: no volume, even a case-sensitive one, holds both spellings of (a) or
    /// (c), so none is archived from a tree of them.
    ///
    /// - tar, tar.gz, cpio: bsdtar's `-s` renames placeholder files (`--no-mac-metadata`: no `._` entries).
    /// - aar: `aa archive -a raw -rename` of each entry alone, the archives concatenated (an uncompressed Apple Archive
    ///   is a sequence of entries: `aa archive` can't store one path twice), as the measurement made them.
    /// - 7z: `7zz a` of placeholders, then `7zz rn` to the names (it renames a directory's entries with it).
    /// - zip: written byte by byte (stored, UTF-8 names, Unix modes, no directory entries, as the measurement's
    ///   `craft.pl`): Info-ZIP's `zip` stores what's on disk only, and `zipnote -w` fails here ("Temporary file
    ///   failure").
    static func makeArchive(_ kase: CollisionCase, _ format: CollisionFormat, trailed: Bool, in directory: URL) throws -> FilePath {
        let archive = directory.appending(path: "\(kase.rawValue).\(format.rawValue)").path(percentEncoded: false)
        let files = entries(kase, format == .sevenZip ? .zip : format, trailed: trailed)
        if format == .zip {
            try Data(zip(files)).write(to: URL(filePath: archive))
            return FilePath(archive)
        }
        let source = directory.appending(path: "source-\(kase.rawValue)-\(format.rawValue)-\(trailed)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: source) }
        // Placeholder `pN` for entry N: its first component (7z renames that), the rest of its path kept.
        var placeholders: [String] = []
        var renames: [(String, String)] = []
        for (index, entry) in files.enumerated() {
            let path = String(decoding: entry.path, as: UTF8.self)
            let components = path.split(separator: "/", maxSplits: 1).map(String.init)
            let placeholder = "p\(index)"
            let rest = components.count > 1 ? "/" + components[1] : ""
            if format == .sevenZip {
                if !rest.isEmpty { try FileManager.default.createDirectory(at: source.appending(path: placeholder), withIntermediateDirectories: true) }
                try Data(entry.contents!).write(to: source.appending(path: placeholder + rest))
                placeholders.append(placeholder)
                renames.append((placeholder, components[0]))
            } else {
                try Data(entry.contents!).write(to: source.appending(path: placeholder))
                placeholders.append(placeholder)
                renames.append((placeholder, path))
            }
        }
        switch format {
        case .tar, .tarGz, .cpio:
            var arguments = ["-c", "--no-mac-metadata", "-f", archive]
            arguments += format == .cpio ? ["--format", "odc"] : ["--format", "ustar"]
            if format == .tarGz { arguments.append("-z") }
            for (placeholder, name) in renames {
                arguments += ["-s", ",^\(placeholder)$,\(name),"]
            }
            try runExactly(#require(CollisionFormat.tarTool), arguments + placeholders, in: source)
        case .aar:
            var bytes: [UInt8] = []
            let tool = try #require(CollisionFormat.appleArchiveTool)
            for (placeholder, name) in renames {
                let part = source.appending(path: "\(placeholder).aar").path(percentEncoded: false)
                try runExactly(tool, [
                    "archive", "-a", "raw", "-exclude-field", "xat,ctm,btm", "-d", source.path(percentEncoded: false),
                    "-i", placeholder, "-rename", placeholder, name, "-o", part,
                ])
                bytes += try [UInt8](Data(contentsOf: URL(filePath: part)))
            }
            try Data(bytes).write(to: URL(filePath: archive))
        case .sevenZip:
            let tool = try #require(CollisionFormat.sevenZipTool)
            try ExternalTool.run(tool, ["a", "-mx=0", "-ms=off", "-bd", archive] + placeholders, in: source)
            try runExactly(tool, ["rn", "-bd", archive] + renames.flatMap { [$0.0, $0.1] })
        case .zip:
            break
        }
        return FilePath(archive)
    }

    /// Runs `tool` with `arguments` as their exact bytes. `Process` passes arguments through their file system
    /// representation, which decomposes them (`é` composed arrives as `e` and a combining accent: case (c)'s two names
    /// become one), so they go to a shell as ASCII escapes, decoded there by `printf %b`.
    static func runExactly(_ tool: String, _ arguments: [String], in directory: URL? = nil) throws {
        let escaped = arguments.map { argument in
            argument.utf8.map { byte in
                byte < 0x80 && byte != UInt8(ascii: "\\") ? String(UnicodeScalar(byte)) : "\\0" + String(byte, radix: 8)
            }.joined()
        }
        let script = #"args=(); for a in "$@"; do args+=("$(printf '%b' "$a")"); done; exec "${args[@]}""#
        try ExternalTool.run("/bin/bash", ["-c", script, "bash", tool] + escaped, in: directory)
    }

    /// A stored zip of `files`, in order.
    static func zip(_ files: [CollisionEntry]) -> [UInt8] {
        var archive: [UInt8] = []
        var central: [UInt8] = []
        func le16(_ value: Int, _ bytes: inout [UInt8]) { bytes += little(value, 2) }
        func le32(_ value: UInt32, _ bytes: inout [UInt8]) { bytes += little(value, 4) }
        // 2026-01-01 12:00, MS-DOS form.
        let time = 12 << 11, date = (2026 - 1980) << 9 | 1 << 5 | 1
        for file in files {
            let contents = file.contents!
            let crc = CRC32.checksum(contents.span.bytes)
            let offset = UInt32(archive.count)
            le32(0x0403_4B50, &archive)
            le16(20, &archive)
            le16(0x0800, &archive) // UTF-8 names
            le16(0, &archive) // stored
            le16(time, &archive)
            le16(date, &archive)
            le32(crc, &archive)
            le32(UInt32(contents.count), &archive)
            le32(UInt32(contents.count), &archive)
            le16(file.path.count, &archive)
            le16(0, &archive)
            archive += file.path + contents

            le32(0x0201_4B50, &central)
            le16(3 << 8 | 20, &central) // made by Unix
            le16(20, &central)
            le16(0x0800, &central)
            le16(0, &central)
            le16(time, &central)
            le16(date, &central)
            le32(crc, &central)
            le32(UInt32(contents.count), &central)
            le32(UInt32(contents.count), &central)
            le16(file.path.count, &central)
            le16(0, &central) // extra
            le16(0, &central) // comment
            le16(0, &central) // disk
            le16(0, &central) // internal attributes
            le32(UInt32(0o100644) << 16, &central)
            le32(offset, &central)
            central += file.path
        }
        let centralOffset = UInt32(archive.count)
        archive += central
        le32(0x0605_4B50, &archive)
        le16(0, &archive)
        le16(0, &archive)
        le16(files.count, &archive)
        le16(files.count, &archive)
        le32(UInt32(central.count), &archive)
        le32(centralOffset, &archive)
        le16(0, &archive)
        return archive
    }

    // MARK: Reading what's on disk

    /// A path as a line: non-ASCII bytes as `<hex>`, a directory with `/`, a file with `=` and its contents' label.
    static func render(_ path: [UInt8], _ contents: [UInt8]?) -> String {
        var text = ""
        for byte in path {
            text += byte < 0x80 ? String(UnicodeScalar(byte)) : "<\(String(byte, radix: 16))>"
        }
        return contents.map { text + "=" + CollisionContents.label($0) } ?? text + "/"
    }

    /// The tree under `root` (`readdir`, names as bytes; `._` files left out where the volume makes them), rendered and
    /// sorted, names compared as the volume spells them.
    static func tree(_ root: FilePath, rules: VolumeRules) throws -> [String] {
        let rootURL = URL(filePath: root.string, directoryHint: .isDirectory)
        var lines: [String] = []
        for relative in try treePaths(under: rootURL) {
            let components = relative.split(separator: "/", omittingEmptySubsequences: false)
            if rules.hasAppleDoubles, components.contains(where: { $0.hasPrefix("._") }) { continue }
            let path = root.string + "/" + relative
            var info = stat()
            // Unsafe: `lstat` writes `info`. Safe: the path is a C string for the call; `info` is a local.
            guard unsafe lstat(path, &info) == 0 else { throw TestFailure(description: "lstat \(relative): \(Errno(rawValue: errno))") }
            let spelled = components.map { rules.spelling(Array($0.utf8)) }.joined(separator: [UInt8(ascii: "/")])
            try lines.append(render(Array(spelled), info.st_mode & S_IFMT == S_IFDIR ? nil : contents(of: FilePath(path))))
        }
        return lines.sorted()
    }

    /// A file's bytes, opened through System by its exact name (Foundation decomposes names, and FAT finds a name only
    /// through the spelling that made it).
    static func contents(of path: FilePath) throws -> [UInt8] {
        let descriptor = try FileDescriptor.open(path, .readOnly)
        defer { try? descriptor.close() }
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = try buffer.withUnsafeMutableBytes { try descriptor.read(into: $0) }
            if count == 0 { return bytes }
            bytes += buffer.prefix(count)
        }
    }

    /// The names in `directory` (`readdir`, as bytes), `._` files left out where the volume makes them.
    static func names(in directory: FilePath, rules: VolumeRules) throws -> [[UInt8]] {
        try treePaths(under: URL(filePath: directory.string, directoryHint: .isDirectory))
            .filter { !$0.contains("/") && !(rules.hasAppleDoubles && $0.hasPrefix("._")) }
            .map { Array($0.utf8) }
            .sorted { $0.lexicographicallyPrecedes($1) }
    }

    // MARK: Running

    /// The archives a row reads: bare (the pair: the expansion's one-item-or-folder answer depends on it) and trailed
    /// (the pair and `after.txt`: `-d` goes on past a failure).
    struct Archives {
        var bare: FilePath
        var trailed: FilePath
    }

    static func makeArchives(_ kase: CollisionCase, _ format: CollisionFormat, in directory: URL) async throws -> Archives {
        let bare = directory.appending(path: "bare")
        let trailed = directory.appending(path: "trailed")
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trailed, withIntermediateDirectories: true)
        let archives = try Archives(bare: makeArchive(kase, format, trailed: false, in: bare), trailed: makeArchive(kase, format, trailed: true, in: trailed))
        // The fixture holds the names as bytes, in order (the listing isn't the extraction under test).
        for (path, trailed) in [(archives.bare, false), (archives.trailed, true)] {
            let opened = try Archive.open(path)
            defer { opened.close() }
            var listed: [String] = []
            for item in try await opened.catalog() where item.kind != .directory {
                listed.append(render(Array(item.path.description.utf8), []))
            }
            let expected = entries(kase, format, trailed: trailed).filter { $0.contents != nil }.map { render($0.path, []) }
            #expect(listed == expected, "the \(format.rawValue) archive of (\(kase.rawValue))")
        }
        return archives
    }

    /// Every mode of one format and case, each in its own folder under `base` (on the volume under test), the archive
    /// copied there. A row's failures are recorded with its name, and the next row runs.
    static func runModes(_ format: CollisionFormat, _ kase: CollisionCase, archives: Archives, rules: VolumeRules, base: URL) async {
        for mode in CollisionMode.allCases {
            let row = "\(format.rawValue) (\(kase.rawValue)) \(mode.rawValue) on \(rules)"
            do {
                let folder = base.appending(path: "\(format.rawValue)-\(kase.rawValue)-\(mode == .beside ? "beside" : mode == .directory ? "d" : "overwrite")")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let source = mode == .beside ? archives.bare : archives.trailed
                let archive = FilePath(folder.path(percentEncoded: false)).appending(source.lastComponent!)
                try FileManager.default.copyItem(atPath: source.string, toPath: archive.string)
                try await run(row, format, kase, mode, archive: archive, rules: rules)
            } catch {
                Issue.record("\(row): \(error)")
            }
        }
    }

    /// One row: the extraction, then what it left, its counts, its progress, and its failures.
    static func run(_ row: String, _ format: CollisionFormat, _ kase: CollisionCase, _ mode: CollisionMode, archive: FilePath, rules: VolumeRules) async throws {
        var entries = entries(kase, format, trailed: mode != .beside)
        // Which of two directories comes first is up to `7zz rn` (since 26.07 `docs` before `Docs`, whatever they were before), so it's read from the archive.
        if format == .sevenZip {
            let opened = try Archive.open(archive)
            defer { opened.close() }
            let stored = try await opened.catalog().filter { $0.kind == .directory }.map { Array($0.path.description.utf8) }
            let directories = entries.filter { $0.contents == nil }
            let places = try directories.map { try #require(stored.firstIndex(of: $0.path), "\(row): \(render($0.path, nil)) isn't in the archive") }
            entries = Swift.zip(places, directories).sorted { $0.0 < $1.0 }.map(\.1) + entries.filter { $0.contents != nil }
        }
        // Archive Utility's names: a ZIP's written decomposed (`decomposesNames`).
        if mode == .beside, format == .zip {
            entries = entries.map { CollisionEntry(path: VolumeRules.decomposed($0.path), contents: $0.contents) }
        }
        let model = CollisionModel(policy: mode.policy, rules: rules, entries: entries)
        let progress = ExtractionProgress()
        let folder = archive.removingLastComponent()
        switch mode {
        case .beside:
            let before = try names(in: folder, rules: rules)
            let result = try await ArchiveExpansion.expand(archive, progress: progress)
            await ArchiveExpansion.waitForRemovals()
            #expect(result.summary.duplicatesDropped == model.dropped, "\(row): duplicates dropped")
            #expect(result.summary.failures.isEmpty, "\(row): \(result.summary.failures)")
            // One item or a folder, from the archive's top-level names as Archive Utility counts them (exact bytes;
            // a ZIP's and a 7z's decomposed), dropped entries included.
            let counted = entries.map { entry in
                let first = Array(entry.path.split(separator: UInt8(ascii: "/"))[0])
                return format == .sevenZip ? VolumeRules.decomposed(first) : first
            }
            let single = counted.allSatisfy { $0 == counted[0] }
            let published = Array(result.path.lastComponent!.string.utf8)
            if single, model.root.children.count == 1 {
                let item = model.root.children[0]
                #expect(rules.spelling(published) == rules.spelling(item.name), "\(row): published as \(render(published, nil))")
                if let contents = item.contents {
                    let actual = try CollisionMatrix.contents(of: result.path)
                    #expect(CollisionContents.label(actual) == CollisionContents.label(contents), "\(row): the item's contents")
                } else {
                    let under = model.rendered.filter { $0.contains("/") }.map { String($0.drop { $0 != "/" }.dropFirst()) }
                    let actual = try tree(result.path, rules: rules)
                    #expect(actual == under.filter { !$0.isEmpty }, "\(row)")
                }
            } else {
                #expect(published == Array(kase.rawValue.utf8), "\(row): a folder named after the archive, not \(render(published, nil))")
                if published == Array(kase.rawValue.utf8) {
                    let actual = try tree(result.path, rules: rules)
                    #expect(actual == model.rendered, "\(row)")
                }
            }
            // Nothing else beside the archive: no staging directory, no second item.
            let after = try names(in: folder, rules: rules)
            let expected = (before + [published]).sorted { $0.lexicographicallyPrecedes($1) }
            #expect(after.map { render($0, nil) } == expected.map { render($0, nil) }, "\(row): beside the archive")
            checkProgress(progress, row)
        case .directory, .overwrite:
            var options = ArchiveOptions()
            if mode == .overwrite {
                options.existingItems = .replace
                options.disk.duplicates = .keepLast
            }
            options.disk.progress = progress
            let opened = try Archive.open(archive)
            defer { opened.close() }
            // Each format sets the totals itself (NativeZip and Native7z add their directories').
            let out = folder.appending("out")
            let failure: ArchiveError?
            do {
                let summary = try await opened.extract(to: out, options: options)
                failure = nil
                if model.failures.isEmpty {
                    #expect(summary.failures.isEmpty, "\(row): \(summary.failures)")
                    #expect(summary.duplicatesDropped == model.dropped, "\(row): duplicates dropped")
                } else {
                    // Listed rather than thrown: each one an item in the way.
                    #expect(!summary.failures.isEmpty, "\(row): the collision should fail (\(model.failures.map { render($0, nil) }))")
                    for listed in summary.failures {
                        #expect(isCollision(listed.error), "\(row): \(listed)")
                    }
                }
            } catch {
                failure = error
            }
            if let failure {
                #expect(!model.failures.isEmpty, "\(row): unexpected failure: \(failure)")
                #expect(isCollision(failure), "\(row): not a collision: \(failure)")
            }
            // A failed entry counts done too: the extraction went on past it.
            checkProgress(progress, row)
            // The first kept (or the last, with --overwrite), everything else extracted.
            let actual = try tree(out, rules: rules)
            #expect(actual == model.rendered, "\(row)")
        }
    }

    /// An entry that failed because an item is in its way: `exists`, or `notADirectory` for one beneath a file.
    static func isCollision(_ error: ArchiveError) -> Bool {
        switch error.diskError {
        case .exists?, .notADirectory?: true
        default: false
        }
    }

    static func checkProgress(_ progress: ExtractionProgress, _ row: String) {
        #expect(progress.expectedEntries > 0, "\(row): no totals")
        #expect(progress.entries == progress.expectedEntries, "\(row): \(progress.entries) of \(progress.expectedEntries) entries")
        #expect(progress.bytes == progress.expectedBytes, "\(row): \(progress.bytes) of \(progress.expectedBytes) bytes")
    }
}
