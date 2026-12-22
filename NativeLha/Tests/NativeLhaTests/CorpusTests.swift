import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeLha
import Testing

/// lhasa's test archives (233, of 22 writers) extracted and compared with what lhasa extracts from them, item by item
/// (`lha-manifests`).
@Suite(.diskLifetimes) struct CorpusTests {
    struct Item: Equatable {
        var kind: String
        var mode: UInt16
        var time: Int64
        var size: Int
        var crc: UInt32?
        var target: String?
    }

    static let samples = TestData.directory(set: "lha-samples").appending(path: "test/archives")
    static let manifests = TestData.directory(set: "lha-manifests")

    static let names: [String] = {
        guard FileManager.default.fileExists(atPath: manifests.path(percentEncoded: false)) else { return [] }
        let paths = (try? FileManager.default.subpathsOfDirectory(atPath: samples.path(percentEncoded: false))) ?? []
        return paths.filter { path in
            FileManager.default.fileExists(atPath: manifests.appending(path: "\(path).tsv").path(percentEncoded: false))
        }.sorted()
    }()

    static func manifest(_ name: String) throws -> [String: Item] {
        let text = try String(decoding: Data(contentsOf: manifests.appending(path: "\(name).tsv")), as: UTF8.self)
        var items: [String: Item] = [:]
        for line in text.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            items[fields[5].removingPercentEncoding ?? fields[5]] = Item(
                kind: fields[0], mode: UInt16(fields[1], radix: 8)!, time: Int64(fields[2])!, size: Int(fields[3])!, crc: UInt32(fields[4], radix: 16),
                target: fields.count > 6 ? fields[6].removingPercentEncoding : nil
            )
        }
        return items
    }

    /// What this means to do otherwise, by archive: why the comparison leaves it out.
    static let differences: [String: String] = [
        "generated/pm1/pm1.pma": "-pm1- isn't decoded",
        "pmarc124/mtcd.pma": "-pm1- isn't decoded", "pmarc124/pm1.pma": "-pm1- isn't decoded", "pmarc124/pm1_long.pma": "-pm1- isn't decoded",
        "pmarc2/comment.pma": "-pm2- isn't decoded", "pmarc2/long.pma": "-pm2- isn't decoded", "pmarc2/pm2.pma": "-pm2- isn't decoded",
        "pmarc2/sfx.com": "-pm2- isn't decoded", "regression/evil_pm2.lzh": "-pm2- isn't decoded",
        "unlha32/lh2.lzh": "-lh2- isn't decoded", "unlha32/lh3.lzh": "-lh3- isn't decoded",
        "regression/dotdot.lzh": "`..` in a path is refused; lhasa drops it",
        "regression/truncated.lzh": "a cut file is removed; lhasa leaves what it decoded",
        "regression/symlink1.lzh": "the later entry of a path replaces the first; lhasa keeps the link",
        "regression/symlink2.lzh": "a file beneath a link: checked by `hostileLinks`",
        "regression/symlink3.lzh": "a file beneath a link: checked by `hostileLinks`",
        "morphos_lha_2717/h2_huge.lzh": "4 GiB: checked by the bulk tests",
        "lh2_222/easubdir.lzh": "LH/2 stores a folder's extended attributes as a file of its name: what's in the folder fails, as in lhasa",
        "lha_osk_201/h0_subdir.lzh": "folders without names, where lhasa stops", "lha_unix114i/h0_subdir.lzh": "folders without names, where lhasa stops",
        "regression/empty_fn.lzh": "files without names, which lhasa leaves out",
        // lhasa leaves the 128-byte header in the file where the archive's level says nothing of the Mac.
        "maclha_224/l0_lh0.lzh": "MacBinary at level 0", "maclha_224/l0_lh1.lzh": "MacBinary at level 0", "maclha_224/l0_lh5.lzh": "MacBinary at level 0",
    ]

    @Test(.enabled(if: !names.isEmpty, "no LHA samples: Tools/test-data fetch lha-samples lha-manifests"), .ownThreads(timeLimit: .minutes(2)))
    func everyArchive() async throws {
        #expect(Self.names.count == 233)
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let zone = TimeZone.current
        var compared = 0
        for (index, name) in Self.names.enumerated() {
            let archive = try LhaArchive(path: FilePath(Self.samples.appending(path: name).path(percentEncoded: false)))
            #expect(archive.damage == nil, "\(name)")
            if Self.differences[name] != nil { continue }
            let failures = try await archive.verify()
            #expect(failures.isEmpty, "\(name): \(failures)")
            let out = directory.url.appending(path: "\(index)")
            var options = LhaExtractionOptions()
            options.disk.stopsOnFirstFailure = false
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
            #expect(summary.failures.isEmpty, "\(name): \(summary.failures)")
            let tree = try readTree(out, including: [.contents, .modification])
            var expected = try Self.manifest(name)
            let entries = Dictionary(archive.entries.map { ($0.path, $0) }, uniquingKeysWith: { $1 })
            for (path, item) in tree {
                // lhasa writes names that are all capitals in lowercase.
                let known = expected.removeValue(forKey: path) ?? expected.removeValue(forKey: path.lowercased())
                guard let known else {
                    Issue.record("\(name): \(path) isn't lhasa's")
                    continue
                }
                compared += 1
                switch item.kind {
                case .directory: #expect(known.kind == "d", "\(name): \(path)")
                case .symbolicLink: #expect(known.kind == "l" && item.linkTarget == known.target, "\(name): \(path)")
                default:
                    let contents = item.contents ?? []
                    #expect(known.kind == "f" && contents.count == known.size, "\(name): \(path)")
                    #expect(CRC32.checksum(contents.span.bytes) == known.crc, "\(name): \(path)")
                    let entry = entries[path]
                    // OS-9's permissions aren't read; without any, lhasa takes the umask's and so does this.
                    if let mode = entry?.mode { #expect(item.mode == mode & 0o777 & ~UInt16(truncatingIfNeeded: Umask.current), "\(name): \(path)") }
                    if let time = entry?.modificationTime {
                        // MS-DOS's local times were read as UTC for the manifest.
                        let seconds = item.modification.map { Int64($0.seconds) } ?? 0
                        let local = seconds + Int64(zone.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(seconds))))
                        #expect(seconds == time.seconds && (seconds == known.time || local == known.time), "\(name): \(path): \(seconds), entry \(time.seconds), lhasa \(known.time)")
                    }
                }
            }
            #expect(expected.isEmpty, "\(name): missing \(expected.keys)")
        }
        #expect(compared > 250)
    }

    /// The methods without a decoder: each file fails by name, and says which.
    @Test(.enabled(if: !names.isEmpty, "no LHA samples: Tools/test-data fetch lha-samples lha-manifests"))
    func unsupportedMethods() async throws {
        for (name, reason) in Self.differences where reason.hasSuffix("isn't decoded") {
            let archive = try LhaArchive(path: FilePath(Self.samples.appending(path: name).path(percentEncoded: false)))
            let failures = try await archive.verify()
            #expect(!failures.isEmpty)
            for failure in failures {
                guard case let .unsupportedMethod(method, path) = failure.error else {
                    Issue.record("\(name): \(failure)")
                    continue
                }
                #expect(reason.hasPrefix(method.description) && path == failure.path)
            }
        }
    }

    /// MacLHA's files at level 0, which nothing marks: their header is found, and the file inside is the one the marked
    /// archives give.
    @Test(.enabled(if: !names.isEmpty, "no LHA samples: Tools/test-data fetch lha-samples lha-manifests"))
    func macFiles() throws {
        func contents(_ name: String) throws -> [[UInt8]] {
            let archive = try LhaArchive(path: FilePath(Self.samples.appending(path: "maclha_224/\(name)").path(percentEncoded: false)))
            return try archive.entries.map { try archive.contents(of: $0) }
        }
        for method in ["lh0", "lh1", "lh5"] {
            let unmarked = try contents("l0_\(method).lzh"), marked = try contents("l1_\(method).lzh")
            #expect(unmarked == marked && unmarked.count == 1, "\(method)")
        }
        #expect(try contents("l0_lh5.lzh")[0].count == 18092)
        // Written without MacBinary.
        #expect(try contents("l0_nm_lh5.lzh") == contents("l1_nm_lh5.lzh"))
    }

    /// A link to outside, then a file through it: the file is never written outside.
    @Test(.enabled(if: !names.isEmpty, "no LHA samples: Tools/test-data fetch lha-samples lha-manifests"))
    func hostileLinks() async throws {
        for name in ["symlink1.lzh", "symlink2.lzh", "symlink3.lzh", "dotdot.lzh", "abspath.lzh"] {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let archive = try LhaArchive(path: FilePath(Self.samples.appending(path: "regression/\(name)").path(percentEncoded: false)))
            let out = directory.url.appending(path: "a/b/out")
            var options = LhaExtractionOptions()
            options.disk.stopsOnFirstFailure = false
            _ = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
            let outside = try readTree(directory.url, including: []).keys.filter { !$0.hasPrefix("a/b/out") && $0 != "a" && $0 != "a/b" }
            #expect(outside.isEmpty, "\(name): \(outside)")
        }
    }
}

@Suite(.bulk, .diskLifetimes) struct CorpusBulkTests {
    /// A 4 GiB file in 24 KB, its sizes in 64 bits.
    @Test(.enabled(if: !CorpusTests.names.isEmpty, "no LHA samples: Tools/test-data fetch lha-samples lha-manifests"))
    func huge() async throws {
        let archive = try LhaArchive(path: FilePath(CorpusTests.samples.appending(path: "morphos_lha_2717/h2_huge.lzh").path(percentEncoded: false)))
        #expect(archive.entries[0].size > 1 << 32)
        #expect(try await archive.verify().isEmpty)
    }

    static let large = TestData.directory(set: "lha-large")

    /// LHa for UNIX's archives of Silesia and of 2,000 files, and its Japanese names at each level.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: large.path(percentEncoded: false)), "no large LHA archives: Tools/test-data fetch lha-large"))
    func largeArchives() async throws {
        for name in ["silesia-lh1", "silesia-lh5", "silesia-lh6", "silesia-lh7", "small-lh5"] {
            let archive = try LhaArchive(path: FilePath(Self.large.appending(path: "\(name).lzh").path(percentEncoded: false)))
            #expect(archive.entries.count > 1 && archive.damage == nil)
            #expect(try await archive.verify().isEmpty)
        }
        let names: Set = ["日本語", "日本語/ソース表.txt", "日本語/フォルダ", "日本語/フォルダ/能力.txt", "日本語/フォルダ/ﾃｽﾄ.txt", "表.txt"]
        for name in ["names-l0-sjis", "names-l1-sjis", "names-l2-sjis", "names-l2-utf8"] {
            let archive = try LhaArchive(path: FilePath(Self.large.appending(path: "\(name).lzh").path(percentEncoded: false)))
            #expect(Set(archive.entries.map(\.path)) == names, "\(name)")
        }
    }
}
