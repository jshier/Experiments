import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// Entries that are one item on the destination's volume, in `.aar`, tar, and cpio archives: Disk decides
/// (`ExtractionSettings.duplicates`, through ``AEAExtractionOptions/disk``), NativeAEA's walkers and sink only pass the
/// entries on, so these check that every format's entries reach the policy whole (hard-link clusters, links by path,
/// AppleDouble entries, attachments), that the statistics and the progress count what was left out, and that the trees
/// are the reference tools' where one keeps the same entry.
enum Duplicates {
    enum Format: String, CaseIterable, Sendable, CustomStringConvertible {
        case aar, tar, cpio

        var description: String { rawValue }
    }

    /// An entry, written by each format's byte-level writer.
    enum Entry {
        case file(String, [UInt8], mode: UInt16 = 0o644)
        case directory(String, mode: UInt16 = 0o755)
        case link(String, target: String)
    }

    static let first = Array("1st entry\n".utf8)
    static let second = Array("2nd entry, longer\n".utf8)
    static let policies: [DuplicatePolicy] = [.keepFirst, .keepLast, .fail]

    /// The archive of `entries` in `format`.
    static func bytes(_ entries: [Entry], as format: Format) -> [UInt8] {
        switch format {
        case .aar:
            var writer = ArchiveStreamWriter()
            for entry in entries {
                switch entry {
                case let .file(path, data, mode): writer.file(path, data, mode: mode)
                case let .directory(path, mode): writer.directory(path, mode: mode)
                case let .link(path, target): writer.link(path, to: target)
                }
            }
            return writer.bytes
        case .tar:
            var bytes: [UInt8] = []
            for entry in entries {
                switch entry {
                case let .file(path, data, mode): bytes += TarEdgeTests.entry(path, data, mode: Int(mode))
                case let .directory(path, mode): bytes += TarEdgeTests.entry(path + "/", type: "5", mode: Int(mode))
                case let .link(path, target): bytes += TarEdgeTests.entry(path, type: "2", mode: 0o755, link: target)
                }
            }
            return bytes + TarEdgeTests.end
        case .cpio:
            var cpio = CpioBuilder()
            for entry in entries {
                switch entry {
                case let .file(path, data, mode): cpio.file(path, data, mode: Int(mode))
                case let .directory(path, mode): cpio.directory(path, mode: Int(mode))
                case let .link(path, target): cpio.link(path, to: target)
                }
            }
            cpio.end()
            return cpio.bytes
        }
    }

    /// `bytes` written as `name.FORMAT` in `directory`.
    static func write(_ bytes: [UInt8], _ name: String, _ format: Format, in directory: URL) throws -> URL {
        let url = directory.appending(path: "\(name).\(format)")
        try Data(bytes).write(to: url)
        return url
    }

    /// Extracts `archive` into `out` (made) under `policy`, with a progress: the statistics and the progress.
    static func extract(
        _ archive: URL, _ format: Format, into out: URL, policy: DuplicatePolicy, stops: Bool = false, writers: Int? = nil
    ) async throws -> (AEAStatistics, ExtractionProgress) {
        var options = AEAExtractionOptions()
        options.disk.duplicates = policy
        options.disk.stopsOnFirstFailure = stops
        if let writers { options.disk.writers = writers }
        let progress = ExtractionProgress()
        options.disk.progress = progress
        let destination = try Destination(FilePath(out.path(percentEncoded: false)))
        defer { destination.close() }
        let path = FilePath(archive.path(percentEncoded: false))
        let statistics: AEAStatistics
        if format == .aar {
            let opened = try AppleArchiveFile(path: path)
            defer { opened.close() }
            statistics = try await opened.extract(into: destination, options: options)
        } else {
            let opened = try StreamArchive(path: path)
            defer { opened.close() }
            statistics = try await opened.extract(into: destination, options: options)
        }
        return (statistics, progress)
    }

    /// A name with its non-ASCII scalars spelled out, so NFC and NFD differ (Swift's `==` and hashing treat them as one).
    static func spelled(_ path: String) -> String {
        path.unicodeScalars.map { $0.isASCII ? String($0) : "\\u{\(String($0.value, radix: 16))}" }.joined()
    }

    /// How ``view(_:names:)`` keys paths.
    enum Names {
        /// As listed: APFS keeps the creating spelling.
        case exact
        /// NFC: one key for the spellings every Mac volume treats as one (HFS+ and exFAT store NFD).
        case normalized
        /// Lowercase NFC: case too, for a volume that folds it.
        case folded

        func key(_ path: String) -> String {
            switch self {
            case .exact: Duplicates.spelled(path)
            case .normalized: Duplicates.spelled(path.precomposedStringWithCanonicalMapping)
            case .folded: Duplicates.spelled(path.precomposedStringWithCanonicalMapping.lowercased())
            }
        }
    }

    /// The tree under `root`, item by item: kind and contents by path, keyed by `names`. `._` files are left out:
    /// exFAT's kernel makes one for every item (none of these archives has one).
    static func view(_ root: URL, names: Names) throws -> [String: String] {
        var result: [String: String] = [:]
        for path in try treePaths(under: root) where !(path.split(separator: "/").last ?? "").hasPrefix("._") {
            let item = try readItem(at: root.appending(path: path))
            result[names.key(path)] = describe(item)
        }
        return result
    }

    static func describe(_ item: TreeItem) -> String {
        switch item.kind {
        case .file: "file \(String(decoding: item.contents ?? [], as: UTF8.self).debugDescription)"
        case .symbolicLink: "link \(item.linkTarget ?? "")"
        default: item.kind.rawValue
        }
    }

    /// `expected` (exact names) as ``view(_:names:)`` makes it.
    static func view(_ expected: [String: String], names: Names) -> [String: String] {
        var result: [String: String] = [:]
        for (path, value) in expected {
            result[names.key(path)] = value
        }
        return result
    }

    static func file(_ data: [UInt8]) -> String {
        "file \(String(decoding: data, as: UTF8.self).debugDescription)"
    }

    /// Clears locking flags under `url` (a test that leaves `uchg` behind can't remove its directory otherwise).
    static func unlocking(_ url: URL) {
        _ = try? ExternalTool.run("/usr/bin/chflags", ["-R", "nouchg,noschg", url.path(percentEncoded: false)])
    }
}

/// The measured collision cases (LESSONS.md, "Names an archive repeats, full and read-only volumes"): (a) one path
/// twice, (b) a case pair, (c) NFC then NFD, (d) a directory listed twice (two spellings, two modes), (e) a file and a
/// directory at one name, both orders. What each policy leaves, on a volume that folds case (or not), and what it
/// counts.
enum Collision: String, CaseIterable, Sendable, CustomStringConvertible {
    case sameName, casePair, normalization, directoryTwice, fileThenDirectory, directoryThenFile

    var description: String { rawValue }

    static let composed = "\u{E9}.txt"
    static let decomposed = "e\u{301}.txt"

    /// Whether the tests' disk takes the two spellings for one name (a Mac's volumes do; Linux's usual ones don't).
    static let foldsNormalization: Bool = {
        guard let directory = try? TemporaryDirectory() else { return false }
        defer { directory.remove() }
        guard (try? Data().write(to: directory.path(composed))) != nil else { return false }
        return FileManager.default.fileExists(atPath: directory.path(decomposed).path(percentEncoded: false))
    }()

    var entries: [Duplicates.Entry] {
        let first = Duplicates.first, second = Duplicates.second
        return switch self {
        case .sameName: [.file("dup.txt", first), .file("dup.txt", second)]
        case .casePair: [.file("Readme.txt", first), .file("README.txt", second)]
        case .normalization: [.file(Self.composed, first), .file(Self.decomposed, second)]
        case .directoryTwice: [.directory("Docs", mode: 0o750), .file("Docs/a.txt", first), .directory("docs", mode: 0o700), .file("docs/b.txt", second)]
        case .fileThenDirectory: [.file("data", first), .directory("DATA"), .file("DATA/x.txt", second)]
        case .directoryThenFile: [.directory("DATA"), .file("DATA/x.txt", first), .file("data", second)]
        }
    }

    /// The first entry's first component: the statistics' first top-level name.
    var firstTopLevelName: String {
        switch entries[0] {
        case let .file(path, _, _), let .directory(path, _), let .link(path, _): String(path.split(separator: "/")[0])
        }
    }

    struct Expectation {
        /// The tree, by exact names.
        var tree: [String: String]
        var dropped = 0
        var failures = 0
        /// `Docs`'s mode (``directoryTwice``, where the volume keeps modes).
        var directoryMode: UInt16?
    }

    func expected(_ policy: DuplicatePolicy, foldsCase: Bool) -> Expectation {
        let first = Duplicates.file(Duplicates.first), second = Duplicates.file(Duplicates.second)
        // Two files: one name on the volume, or two.
        func pair(_ a: String, _ b: String, collide: Bool) -> Expectation {
            // Two names Swift's `==` may hold equal (NFC and NFD): spelled, so both are keys.
            guard collide else { return Expectation(tree: self == .normalization ? [Duplicates.spelled(a): first, Duplicates.spelled(b): second] : [a: first, b: second]) }
            return switch policy {
            case .keepFirst: Expectation(tree: [a: first], dropped: 1)
            case .keepLast: Expectation(tree: [b: second], dropped: 1)
            case .fail: Expectation(tree: [a: first], failures: 1)
            }
        }
        switch self {
        case .sameName: return pair("dup.txt", "dup.txt", collide: true)
        case .casePair: return pair("Readme.txt", "README.txt", collide: foldsCase)
        case .normalization: return pair(Self.composed, Self.decomposed, collide: Self.foldsNormalization)
        case .directoryTwice:
            guard foldsCase else { return Expectation(tree: ["Docs": "directory", "Docs/a.txt": first, "docs": "directory", "docs/b.txt": second]) }
            // Merged into the first-made directory, its fix the first listing's (the last's under `.keepLast`).
            return Expectation(
                tree: ["Docs": "directory", "Docs/a.txt": first, "Docs/b.txt": second], directoryMode: policy == .keepLast ? 0o700 : 0o750
            )
        case .fileThenDirectory:
            guard foldsCase else { return Expectation(tree: ["data": first, "DATA": "directory", "DATA/x.txt": second]) }
            // A directory never replaces a file: dropped with what's in it, or both refused.
            return policy == .keepFirst ? Expectation(tree: ["data": first], dropped: 2) : Expectation(tree: ["data": first], failures: 2)
        case .directoryThenFile:
            guard foldsCase else { return Expectation(tree: ["DATA": "directory", "DATA/x.txt": first, "data": second]) }
            // A file never replaces a directory.
            let tree = ["DATA": "directory", "DATA/x.txt": first]
            return policy == .keepFirst ? Expectation(tree: tree, dropped: 1) : Expectation(tree: tree, failures: 1)
        }
    }

    /// Extracts this case's archive in `format` under `policy` into `root` and checks the tree, the counts, the progress,
    /// and the top-level names; with failures expected, again with `stopsOnFirstFailure` (the same tree, then a throw).
    ///
    /// - Parameters:
    ///   - names: How names compare: exactly (APFS keeps the creating spelling), or as the volume folds them.
    ///   - modes: Check `Docs`'s mode (the volume keeps modes).
    func check(
        _ format: Duplicates.Format, _ policy: DuplicatePolicy, in root: URL, foldsCase: Bool, names: Duplicates.Names, modes: Bool
    ) async throws {
        let label = "\(self), \(format), \(policy)"
        let archive = try Duplicates.write(Duplicates.bytes(entries, as: format), "\(self)", format, in: root)
        let out = root.appending(path: "\(self)-\(format)-\(policy)")
        let (statistics, progress) = try await Duplicates.extract(archive, format, into: out, policy: policy)
        let expected = expected(policy, foldsCase: foldsCase)
        let tree = try Duplicates.view(out, names: names)
        #expect(tree == Duplicates.view(expected.tree, names: names), "\(label): \(tree)")
        #expect(statistics.duplicatesDropped == expected.dropped, "\(label)")
        #expect(statistics.failures.count == expected.failures, "\(label): \(statistics.failures)")
        #expect(statistics.entries == entries.count, "\(label)")
        #expect(statistics.unreleasedBuffers == 0, "\(label)")
        // Dropped, replaced, and refused entries count done: the progress reaches its totals.
        #expect(progress.entries == progress.expectedEntries && progress.expectedEntries == entries.count, "\(label): \(progress.read())")
        #expect(progress.bytes == progress.expectedBytes, "\(label): \(progress.read())")
        #expect(progress.read().fraction == 1, "\(label): \(progress.read())")
        // Archive Utility's count: as planned, exact bytes, dropped entries included.
        #expect(statistics.topLevelNames.first == Array(firstTopLevelName.utf8), "\(label)")
        #expect(statistics.topLevelNames.isSingle == (self == .sameName), "\(label)")
        if modes, let mode = expected.directoryMode {
            #expect(try readItem(at: out.appending(path: "Docs")).mode == mode, "\(label)")
        }
        guard expected.failures > 0 else { return }
        let stopped = root.appending(path: "\(self)-\(format)-\(policy)-stops")
        await #expect(throws: AEAError.self, "\(label)") {
            _ = try await Duplicates.extract(archive, format, into: stopped, policy: policy, stops: true)
        }
        #expect(try Duplicates.view(stopped, names: names) == Duplicates.view(expected.tree, names: names), "\(label), stopping")
    }
}

@Suite(.diskLifetimes, .timeLimit(.minutes(2))) struct DuplicateTests {
    /// Whether the temporary directory's volume folds case (the boot volume's case-insensitive APFS does).
    static let foldsCase = TestCapability.caseInsensitiveNames.isAvailable

    /// Every case, in every format, under every policy, on the boot volume: exact names (the later's spelling under
    /// `.keepLast`, as bsdtar gives it), modes, counts, progress.
    @Test(arguments: Duplicates.Format.allCases, Duplicates.policies)
    func collisionCases(_ format: Duplicates.Format, _ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for collision in Collision.allCases {
            try await collision.check(format, policy, in: directory.url, foldsCase: Self.foldsCase, names: .exact, modes: true)
        }
    }

    /// The reference tools on the same archives, where one keeps what a policy keeps: `.keepLast` against bsdtar (names
    /// exactly), `aa extract` and `ditto -x` (folded: both keep the first's name with the later's contents), `.keepFirst`
    /// against bsdcpio (which keeps the first, as it keeps any existing file). Where a tool differs, the difference is
    /// listed (``referenceDifferences``) and must be exactly that.
    @Test(.enabled(if: foldsCase, "the temporary directory's volume is case-sensitive"), arguments: Duplicates.Format.allCases)
    func matchesTheReferenceTools(_ format: Duplicates.Format) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for collision in Collision.allCases {
            let archive = try Duplicates.write(Duplicates.bytes(collision.entries, as: format), "\(collision)", format, in: directory.url)
            for (tool, policy, names) in Self.references(format) {
                let label = "\(collision), \(format), \(tool)"
                let ours = directory.path("\(collision)-\(tool)-ours")
                _ = try await Duplicates.extract(archive, format, into: ours, policy: policy)
                let theirs = directory.path("\(collision)-\(tool)")
                try FileManager.default.createDirectory(at: theirs, withIntermediateDirectories: true)
                // Their exit statuses aren't ours to match (bsdtar's and aa's are 1 where a directory meets a file).
                _ = try? Self.run(tool, archive: archive, into: theirs)
                var expected = try Duplicates.view(theirs, names: names)
                for (path, value) in Self.referenceDifferences[label] ?? [:] {
                    expected[path] = value
                }
                let actual = try Duplicates.view(ours, names: names)
                #expect(actual == expected, "\(label): ours \(actual), \(tool)'s with the listed differences \(expected)")
            }
        }
    }

    /// Each format's reference tools: the tool, the policy it matches, and how names compare.
    static func references(_ format: Duplicates.Format) -> [(String, DuplicatePolicy, Duplicates.Names)] {
        switch format {
        case .aar: [("aa", .keepLast, .folded)]
        case .tar: [("bsdtar", .keepLast, .exact)]
        case .cpio: [("ditto", .keepLast, .folded), ("bsdcpio", .keepFirst, .exact)]
        }
    }

    static func run(_ tool: String, archive: URL, into directory: URL) throws {
        let input = archive.path(percentEncoded: false), output = directory.path(percentEncoded: false)
        switch tool {
        case "aa": try ExternalTool.run("/usr/bin/aa", ["extract", "-t", "1", "-i", input, "-d", output])
        case "bsdtar": try ExternalTool.run(bsdtar, ["-x", "-f", input, "-C", output])
        case "ditto": try ExternalTool.run("/usr/bin/ditto", ["-x", input, output])
        default: try ExternalTool.run("/usr/bin/cpio", ["-i", "-d", "-I", input], in: directory)
        }
    }

    /// Where a reference tool's tree differs from ours, by case, format, and tool: the items (in ``Duplicates/view``'s
    /// keys) ours has instead (`nil`: ours hasn't it).
    ///
    /// - bsdtar replaces a file with a later directory entry at its name (unlinks `data`, makes `DATA/`, then
    ///   `DATA/x.txt`); `aa`, `ditto`, Archive Utility, and Disk never replace a file with a directory (the directory
    ///   and what's in it fail or drop). Without the directory entry bsdtar fails `DATA/x.txt` too ("Not a directory":
    ///   the plan's measurement).
    static let referenceDifferences: [String: [String: String?]] = [
        "fileThenDirectory, tar, bsdtar": ["data": Duplicates.file(Duplicates.first), "DATA": nil, "DATA/x.txt": nil],
    ]

    /// A symbolic link `evil` to a directory outside, then `evil/planted`: nothing is ever written through the link.
    /// `aa extract` (probed: `~/Scratch/step7-aea.noindex/probes/link-then-beneath.sh`) makes `evil` a directory holding
    /// `planted` and fails the link ("File exists", exit 1); bsdtar and bsdcpio make the link and refuse `planted`
    /// ("Cannot extract through symlink"; exit 1 and 0). Ours: `.keepLast` as `aa` leaves the tree (the directory replaces
    /// the link, counted as a duplicate, no failure); `.keepFirst` as bsdcpio (the link stays, `planted` dropped);
    /// `.fail` as bsdtar (the link stays, `planted` refused, the extraction fails at the end).
    @Test(.systemTools("aea"), arguments: Duplicates.policies)
    func neverWritesThroughALink(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try SharedFixtures.keys.get()
        let outside = directory.path("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        var writer = ArchiveStreamWriter()
        writer.link("evil", to: outside.path)
        writer.file("evil/planted", Array("payload".utf8))
        let stream = directory.path("links.aar")
        try writer.write(to: stream)
        let url = try makeAEA(stream, keys: keys, in: directory)
        let out = directory.path("out")
        var options = AEAExtractionOptions()
        options.disk.duplicates = policy
        let extract = { () async throws -> AEAStatistics in
            let opened = try AEAArchive(url: url, signingKey: keys.signingKey)
            defer { opened.close() }
            return try await opened.extract(to: FilePath(out.path), options: options)
        }
        if policy == .fail {
            await #expect(throws: AEAError.self) { _ = try await extract() }
        } else {
            let statistics = try await extract()
            #expect(statistics.duplicatesDropped == 1 && statistics.failures.isEmpty)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        let tree = try readTree(out)
        if policy == .keepLast {
            #expect(tree == [
                "evil": TreeItem(kind: .directory, mode: 0o755),
                "evil/planted": TreeItem(kind: .file, mode: 0o644, contents: Array("payload".utf8)),
            ], "\(tree)")
        } else {
            #expect(tree.count == 1 && tree["evil"]?.kind == .symbolicLink && tree["evil"]?.linkTarget == outside.path, "\(tree)")
        }
    }

    /// A hard-link cluster whose first name is dropped (`.keepFirst`, `.fail`) keeps its contents for its other names
    /// (written under a hidden name, linked from there, the hidden name gone after); one whose first name is replaced
    /// (`.keepLast`) keeps the first contents for its other names, the replacement standing alone. NativeAEA's cluster
    /// tokens are Disk's: an aar's `HLC`, a cpio's inode.
    @Test(.needs(.caseInsensitiveNames), arguments: [Duplicates.Format.aar, .cpio], Duplicates.policies)
    func hardLinkClustersKeepTheirContents(_ format: Duplicates.Format, _ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let x = Array("cluster X\n".utf8), y = Array("cluster Y, longer\n".utf8)
        let bytes: [UInt8]
        if policy == .keepLast {
            // `k/a` and `k/a2` one file; then `k/A` replaces `k/a`.
            if format == .aar {
                var writer = ArchiveStreamWriter()
                writer.file("k/a", x, cluster: 7)
                writer.file("k/a2", [], cluster: 7)
                writer.file("k/A", y)
                bytes = writer.bytes
            } else {
                var cpio = CpioBuilder()
                cpio.hardLinks(["k/a", "k/a2"], x)
                cpio.file("k/A", y)
                cpio.end()
                bytes = cpio.bytes
            }
        } else {
            // `k/a` alone; then `k/A` (dropped or refused) and `k/b` one file.
            if format == .aar {
                var writer = ArchiveStreamWriter()
                writer.file("k/a", x)
                writer.file("k/A", y, cluster: 7)
                writer.file("k/b", [], cluster: 7)
                bytes = writer.bytes
            } else {
                var cpio = CpioBuilder()
                cpio.file("k/a", x)
                cpio.hardLinks(["k/A", "k/b"], y)
                cpio.end()
                bytes = cpio.bytes
            }
        }
        let archive = try Duplicates.write(bytes, "cluster", format, in: directory.url)
        let out = directory.path("out")
        let (statistics, progress) = try await Duplicates.extract(archive, format, into: out, policy: policy)
        let tree = try readTree(out, including: [.contents, .hardLinks])
        let names = try Set(treePaths(under: out.appending(path: "k")).map(Duplicates.spelled))
        if policy == .keepLast {
            #expect(names == ["A", "a2"], "\(tree)")
            #expect(tree["k/A"]?.contents == y && tree["k/A"]?.hardLinks == ["k/A"], "\(tree)")
            #expect(tree["k/a2"]?.contents == x && tree["k/a2"]?.hardLinks == ["k/a2"], "\(tree)")
        } else {
            #expect(names == ["a", "b"], "\(tree)")
            #expect(tree["k/a"]?.contents == x && tree["k/a"]?.hardLinks == ["k/a"], "\(tree)")
            #expect(tree["k/b"]?.contents == y && tree["k/b"]?.hardLinks == ["k/b"], "\(tree)")
        }
        // No probe directory or hidden name left.
        #expect(tree.count == 3, "\(tree)")
        #expect(statistics.duplicatesDropped == (policy == .fail ? 0 : 1) && statistics.failures.count == (policy == .fail ? 1 : 0))
        #expect(progress.entries == progress.expectedEntries && progress.bytes == progress.expectedBytes, "\(progress.read())")
    }

    /// tar's hard links name their targets by path: `g` to `f` before `F` replaces it keeps `f`'s first contents, as
    /// bsdtar gives them; `h` to `F` after links the survivor (`F` under `.keepLast`; `f` when `F` is dropped or
    /// refused). Under `.keepLast` the tree is bsdtar's, link groups included.
    @Test(.needs(.caseInsensitiveNames), arguments: Duplicates.policies)
    func tarLinksToDroppedAndReplacedNames(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let first = Duplicates.first, second = Duplicates.second
        let bytes = TarEdgeTests.entry("t/f", first) + TarEdgeTests.entry("t/g", type: "1", link: "t/f") + TarEdgeTests.entry("t/F", second)
            + TarEdgeTests.entry("t/h", type: "1", link: "t/F") + TarEdgeTests.end
        let archive = try Duplicates.write(bytes, "links", .tar, in: directory.url)
        let out = directory.path("out")
        let (statistics, progress) = try await Duplicates.extract(archive, .tar, into: out, policy: policy)
        let tree = try readTree(out, including: [.contents, .hardLinks])
        if policy == .keepLast {
            #expect(tree["t/F"]?.contents == second && tree["t/F"]?.hardLinks == ["t/F", "t/h"], "\(tree)")
            #expect(tree["t/g"]?.contents == first && tree["t/g"]?.hardLinks == ["t/g"], "\(tree)")
            let reference = directory.path("bsdtar")
            try FileManager.default.createDirectory(at: reference, withIntermediateDirectories: true)
            try Self.run("bsdtar", archive: archive, into: reference)
            #expect(try readTree(reference, including: [.contents, .hardLinks]) == tree)
            #expect(try Set(treePaths(under: out.appending(path: "t"))) == ["F", "g", "h"])
        } else {
            #expect(tree["t/f"]?.contents == first && tree["t/f"]?.hardLinks == ["t/f", "t/g", "t/h"], "\(tree)")
            #expect(try Set(treePaths(under: out.appending(path: "t"))) == ["f", "g", "h"])
        }
        #expect(statistics.duplicatesDropped == (policy == .fail ? 0 : 1) && statistics.failures.count == (policy == .fail ? 1 : 0))
        #expect(progress.entries == progress.expectedEntries && progress.bytes == progress.expectedBytes, "\(progress.read())")
    }

    /// `ditto -c`'s layout, `._NAME` after `NAME`: the AppleDouble entry after a dropped (or refused) entry goes with
    /// it, and a replaced entry's goes with that; the survivor has its own attributes only.
    @Test(.needs(.extendedAttributes), arguments: Duplicates.policies)
    func appleDoubleAfterADroppedOrReplacedEntry(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var cpio = CpioBuilder()
        cpio.file("n", Duplicates.first)
        try cpio.file("._n", Self.appleDouble(["user.first": "1"], in: directory))
        cpio.file("N", Duplicates.second)
        try cpio.file("._N", Self.appleDouble(["user.second": "2"], in: directory))
        cpio.end()
        let archive = try Duplicates.write(cpio.bytes, "appledouble", .cpio, in: directory.url)
        let out = directory.path("out")
        let (statistics, _) = try await Duplicates.extract(archive, .cpio, into: out, policy: policy)
        let tree = try readTree(out, including: [.contents, .attributes])
        #expect(tree.count == 1, "\(tree)")
        let item = tree.values.first
        if policy == .keepLast {
            #expect(try treePaths(under: out) == ["N"])
            #expect(item?.contents == Duplicates.second && item?.attributes == ["user.second": Array("2".utf8)], "\(tree)")
        } else {
            #expect(try treePaths(under: out) == ["n"])
            #expect(item?.contents == Duplicates.first && item?.attributes == ["user.first": Array("1".utf8)], "\(tree)")
        }
        #expect(statistics.duplicatesDropped == (policy == .fail ? 0 : 1) && statistics.failures.count == (policy == .fail ? 1 : 0))
    }

    /// An AppleDouble file holding `attributes`, as `copyfile` packs one (what `ditto -c` writes as `._NAME`).
    static func appleDouble(_ attributes: [String: String], in directory: TemporaryDirectory) throws -> [UInt8] {
        let source = directory.path("ad-source-\(UUID().uuidString)")
        let packed = directory.path("ad-packed-\(UUID().uuidString)")
        try Data().write(to: source)
        for (name, value) in attributes {
            do {
                try ExtendedAttributes.set(name, to: Array(value.utf8), onItemAt: source.path(percentEncoded: false))
            } catch {
                throw TestFailure(description: "setxattr \(name): \(error)")
            }
        }
        try packAppleDouble(source, into: packed)
        return try [UInt8](Data(contentsOf: packed))
    }

    /// A replaced entry with attributes and `uchg` (made by `aa archive`, each entry alone, the two concatenated): its
    /// attributes and flags don't reach the replacement, and the locked first is set aside all the same. (`aa extract`
    /// leaves the first's attributes on the later's contents: probed, `~/Scratch/step7-aea.noindex/probes/aafields.sh`.)
    @Test(.needs(.extendedAttributes, .fileFlags), .systemTools("xattr", "chflags", "aa"), arguments: Duplicates.policies)
    func replacedEntriesTakeTheirAttachmentsAndFlags(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        defer { Duplicates.unlocking(directory.url) }
        let source = directory.path("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(Duplicates.first).write(to: source.appending(path: "one"))
        try Data(Duplicates.second).write(to: source.appending(path: "two"))
        try ExternalTool.run(ExternalTool.systemTool("xattr")!, ["-w", "user.first", "1", source.appending(path: "one").path(percentEncoded: false)])
        try ExternalTool.run(ExternalTool.systemTool("xattr")!, ["-w", "user.second", "2", source.appending(path: "two").path(percentEncoded: false)])
        try ExternalTool.run(ExternalTool.systemTool("chflags")!, ["uchg", source.appending(path: "one").path(percentEncoded: false)])
        var bytes: [UInt8] = []
        for name in ["one", "two"] {
            let part = directory.path("\(name).aar")
            try ExternalTool.run("/usr/bin/aa", [
                "archive", "-a", "raw", "-d", source.path(percentEncoded: false), "-i", name, "-rename", name, "dup.txt",
                "-o", part.path(percentEncoded: false),
            ])
            bytes += try [UInt8](Data(contentsOf: part))
        }
        let archive = try Duplicates.write(bytes, "locked", .aar, in: directory.url)
        let out = directory.path("out")
        let (statistics, _) = try await Duplicates.extract(archive, .aar, into: out, policy: policy)
        let tree = try readTree(out, including: [.contents, .attributes, .flags])
        let item = tree["dup.txt"]
        #expect(tree.count == 1, "\(tree)")
        let locked = (item?.flags ?? 0) & FileFlags.immutable.rawValue != 0
        if policy == .keepLast {
            #expect(item?.contents == Duplicates.second && item?.attributes == ["user.second": Array("2".utf8)] && !locked, "\(tree)")
        } else {
            #expect(item?.contents == Duplicates.first && item?.attributes == ["user.first": Array("1".utf8)] && locked, "\(tree)")
        }
        #expect(statistics.duplicatesDropped == (policy == .fail ? 0 : 1) && statistics.failures.count == (policy == .fail ? 1 : 0))
    }

    /// One writer: a replacement waits for the earlier file's writer to finish, which is the only writer (it was popped
    /// first: no deadlock), and progress still reaches its totals.
    @Test(arguments: Duplicates.Format.allCases)
    func oneWriter(_ format: Duplicates.Format) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let collisions = [Collision.sameName]
            + (Self.foldsCase ? [.casePair] : []) + (Collision.foldsNormalization ? [.normalization] : [])
        for collision in collisions {
            let archive = try Duplicates.write(Duplicates.bytes(collision.entries, as: format), "\(collision)", format, in: directory.url)
            let out = directory.path("\(collision)-out")
            let (statistics, progress) = try await Duplicates.extract(archive, format, into: out, policy: .keepLast, writers: 1)
            let expected = collision.expected(.keepLast, foldsCase: Self.foldsCase).tree
            #expect(try Duplicates.view(out, names: .exact) == Duplicates.view(expected, names: .exact), "\(collision), \(format)")
            #expect(statistics.duplicatesDropped == 1 && progress.entries == progress.expectedEntries && progress.bytes == progress.expectedBytes)
        }
    }
}

/// The collision cases on every other volume type (`hdiutil` images): case-sensitive APFS keeps case pairs apart, HFS+
/// and exFAT fold them as APFS does, all fold NFC and NFD. Names compared folded (HFS+ and exFAT store NFD).
@Suite(.bulk, .diskLifetimes) struct DuplicateBulkTests {
    @Test(arguments: [TestVolume.FileSystem.caseSensitiveAPFS, .hfsPlus, .exFAT])
    func collisionCasesOnEveryVolume(_ fileSystem: TestVolume.FileSystem) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let volume = try TestVolume(fileSystem, in: directory.url)
        defer { volume.remove() }
        for format in Duplicates.Format.allCases {
            for policy in Duplicates.policies {
                let root = volume.path("\(format)-\(policy)")
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                for collision in Collision.allCases {
                    let foldsCase = fileSystem != .caseSensitiveAPFS
                    try await collision.check(
                        format, policy, in: root, foldsCase: foldsCase, names: foldsCase ? .folded : .normalized, modes: fileSystem != .exFAT
                    )
                }
            }
        }
    }
}
