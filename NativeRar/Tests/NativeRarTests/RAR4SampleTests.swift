import Disk
import Foundation
import NativeRar
import System
import Testing

/// Every RAR 1.4 and RAR 1.5–4.x sample: opened and listed against unrar's listing (names, kinds, sizes, attributes,
/// checksums, modification times), refused where unrar refuses to open it, and its stored entries verified.
@Suite(.reference)
struct RAR4SampleTests {
    /// The samples whose signature is RAR 1.5–4.x's (at the start or past a self-extractor's stub) or RAR 1.4's.
    static let rar4: [String] = Samples.names.filter { name in
        guard let handle = FileHandle(forReadingAtPath: Samples.path(name).string) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 8), head.count >= 7 else { return false }
        let start = [UInt8](head)
        if start[0..<4].elementsEqual([0x52, 0x45, 0x7E, 0x5E]) || start[0..<7].elementsEqual([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]) { return true }
        // A self-extractor's stub (Windows' `MZ`, ELF): the first signature in its first 4 MiB.
        guard start[0..<2].elementsEqual([0x4D, 0x5A]) || start[0..<4].elementsEqual([0x7F, 0x45, 0x4C, 0x46]),
              let rest = try? handle.read(upToCount: 4 << 20) else { return false }
        let bytes = start + [UInt8](rest)
        let older: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
        for offset in 0...(bytes.count - 7) where bytes[offset] == 0x52 {
            if bytes[offset..<(offset + 7)].elementsEqual(older) { return true }
            if bytes[offset..<(offset + 6)].elementsEqual(older.prefix(6)) { return false }
        }
        return false
    }

    /// unrar's listing of a sample, every column.
    struct Row {
        var name: String
        var type: String
        var size: String
        var attributes: String
        var mtime: String
        var checksum: String
        var test: String
    }

    static let rows: [String: [Row]] = {
        var result: [String: [Row]] = [:]
        guard let text = try? String(contentsOf: Samples.referenceDirectory.appending(path: "unrar-files.tsv"), encoding: .utf8) else { return [:] }
        for line in text.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 14, fields[1] == "-", fields[3] != "Service" else { continue }
            result[fields[0], default: []].append(Row(
                name: Samples.unescape(fields[2]), type: fields[3], size: fields[4], attributes: fields[7], mtime: fields[6],
                checksum: fields[8], test: fields[13]
            ))
        }
        return result
    }()

    /// The samples unrar lists (or can't open), each with its listing.
    static let listed: [String] = rar4.filter { rows[$0] != nil || Samples.verdicts[$0]?.exit == "open" }

    static let nameDifferences: Set<String> = ["junrar/test/resources/com/github/junrar/unicode/rar3-ansi-name.rar", "rarfile/unicode2.rar"]

    /// Attributes as unrar's `ListFileAttr` shows them.
    static func attributes(_ entry: RarEntry) -> String {
        let value = UInt32(truncatingIfNeeded: entry.attributes)
        func bit(_ mask: UInt32, _ set: Character, _ clear: Character = ".") -> Character { value & mask != 0 ? set : clear }
        switch entry.host {
        case .windows:
            return String([bit(0x2000, "I"), bit(0x800, "C"), bit(0x20, "A"), bit(0x10, "D"), bit(0x4, "S"), bit(0x2, "H"), bit(0x1, "R")])
        case .unix:
            let type: Character = switch value & 0xF000 {
            case 0x4000: "d"
            case 0xA000: "l"
            default: "-"
            }
            func exec(_ mask: UInt32, _ special: UInt32, _ on: Character, _ off: Character) -> Character {
                value & mask != 0 ? (value & special != 0 ? on : "x") : (value & special != 0 ? off : "-")
            }
            return String([
                type, bit(0x100, "r", "-"), bit(0x80, "w", "-"), exec(0x40, 0x800, "s", "S"), bit(0x20, "r", "-"), bit(0x10, "w", "-"),
                exec(0x8, 0x400, "s", "S"), bit(0x4, "r", "-"), bit(0x2, "w", "-"), exec(0x1, 0x200, "t", "T"),
            ])
        case .other:
            return "?"
        }
    }

    /// A listing's local time (`2004-09-06 01:37:56,000000000`) as seconds and nanoseconds.
    static func time(_ text: String) -> (Int64, UInt32)? {
        let parts = text.split(whereSeparator: { " -:,".contains($0) }).compactMap { Int($0) }
        guard parts.count == 7 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let components = DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: parts[3], minute: parts[4], second: parts[5])
        guard let date = calendar.date(from: components) else { return nil }
        return (Int64(date.timeIntervalSince1970.rounded()), UInt32(parts[6]))
    }

    /// Every RAR 1.4 and 1.5–4.x volume set, opened from its first volume: its entries are unrar's listings of the volumes
    /// in turn (a file split across volumes listed once), and its stored files verify.
    @Test func volumeSets() async throws {
        var sets = 0
        // First volumes by name: `.partN.rar`, `.000.rar`, or `.rar` beside a `.r00`.
        let firsts = Self.rar4.filter { name in
            name.contains(".part") || name.contains(".000.") || name.hasSuffix(".rar") && FileManager.default.fileExists(atPath: Samples.path(String(name.dropLast(4)) + ".r00").string)
        }
        for name in firsts {
            guard let archive = try? RarArchive(path: Samples.path(name)) else { continue }
            defer { archive.close() }
            guard archive.volumePaths.count > 1, archive.volumePaths[0] == Samples.path(name) else { continue }
            let root = Samples.path("").string + "/"
            var expected: [Row] = []
            for path in archive.volumePaths {
                let relative = String(path.string.dropFirst(root.count))
                for row in Self.rows[relative] ?? [] where expected.last?.name != row.name || expected.last?.type != row.type {
                    expected.append(row)
                }
            }
            sets += 1
            #expect(archive.entries.map(\.path) == expected.map(\.name), "\(name)")
            for (entry, row) in zip(archive.entries, expected) where entry.kind == .file {
                #expect(entry.size.map(String.init) ?? "?" == row.size, "\(name): \(entry.path)")
            }
            let failures = try await archive.verify()
            for failure in failures where failure.entry.method == 0 && !failure.entry.isEncrypted {
                Issue.record("\(name): \(failure.entry.path): \(failure.error)")
            }
        }
        #expect(sets >= 10)
    }

    @Test(arguments: listed) func listing(_ name: String) async throws {
        if Samples.verdicts[name]?.exit == "open" {
            // A later volume whose first file continues the volume before: unrar reads from the volume it's given and
            // can't start; this reader opens the set from its first volume (here `.000`).
            if name.hasSuffix("new-numbers/test-documents.001.rar") {
                let archive = try RarArchive(path: Samples.path(name))
                #expect(archive.volumePaths.count == 3)
                archive.close()
                return
            }
            #expect(throws: RarError.self, "unrar can't open it") { _ = try RarArchive(path: Samples.path(name)) }
            return
        }
        let archive: RarArchive
        do {
            archive = try RarArchive(path: Samples.path(name))
        } catch {
            // unrar lists what it can of a damaged archive (its verdict `crc` or `fatal`); this reader refuses headers or
            // data that run past the volume.
            let verdict = Samples.verdicts[name]?.exit ?? "-"
            #expect(verdict == "crc" || verdict == "fatal", "\(error)")
            return
        }
        defer { archive.close() }
        // A volume set's listing is per volume: only single archives are compared entry by entry.
        guard archive.volumePaths.count == 1, let reference = Self.rows[name] else { return }
        // Known differences: names that aren't UTF-8 read as code page 437 (unrar on Unix stops at the first invalid byte),
        // and Unicode names past the BMP decoded from their surrogates (unrar on Unix drops the entry). A third, with no
        // sample: in an encoded name's copy runs, unrar sign-extends narrow bytes from 0x80 (its `char` is signed) into
        // invalid characters; this reader reads them as Latin-1 (U+0080–U+00FF).
        guard !Self.nameDifferences.contains(name) else { return }
        #expect(archive.entries.map(\.path) == reference.map(\.name))
        guard archive.entries.count == reference.count else { return }
        let failures = try await archive.verify()
        let failed = Dictionary(failures.map { ($0.entry.index, $0.error) }, uniquingKeysWith: { first, _ in first })
        for (entry, row) in zip(archive.entries, reference) {
            let kind: RarEntry.Kind = switch row.type {
            case "File": .file
            case "Directory": .directory
            default: .symbolicLink
            }
            #expect(entry.kind == kind, "\(entry.path): \(row.type)")
            if entry.kind == .file { #expect(entry.size.map(String.init) ?? "?" == row.size, "\(entry.path)") }
            #expect(Self.attributes(entry) == row.attributes || entry.unpackVersion == 13, "\(entry.path): \(Self.attributes(entry)) \(row.attributes)")
            if row.checksum.hasPrefix("CRC32:") {
                #expect(entry.crc.map { String(format: "CRC32:%08X", $0) } == row.checksum, "\(entry.path)")
            }
            if let (seconds, nanoseconds) = Self.time(row.mtime) {
                #expect(entry.modificationTime?.seconds == seconds && entry.modificationTime?.nanoseconds == nanoseconds,
                        "\(entry.path): \(String(describing: entry.modificationTime)) \(row.mtime)")
            }
            // Entries verify as unrar tests them, except RAR 1.3's compression (RAR 1.4's files), not decoded: an
            // unsupported method, and the later files of their solid stream with it. PPMd blocks decode.
            let error = failed[entry.index]
            let unsupported = switch error {
            case .unsupportedMethod?, .precedingFailure?: true
            default: false
            }
            if unsupported, entry.method != 0 {
                #expect(entry.unpackVersion == 13, "\(entry.path)")
            } else if entry.kind == .file, !entry.isEncrypted {
                switch row.test {
                case "ok": #expect(error == nil, "\(entry.path): \(String(describing: error))")
                case "failed": #expect(error != nil, "\(entry.path)")
                default: break
                }
            }
        }
    }
}

/// The RAR 1.5–4.x corpus with the most entries (`Tools/test-data fetch rar-corpora`): howfar's 29,210, listed in a
/// catalog as compact as RAR5's (its compressed files wait for the decoder).
@Suite(.bulk, .diskLifetimes, .enabled(if: RAR4Corpora.isAvailable, "the RAR corpora: run Tools/test-data fetch rar-corpora"))
struct RAR4CorpusBulkTests {
    @Test func howfarListing() throws {
        let archive = try RarArchive(path: RarCorpora.path(RAR4Corpora.howfar))
        defer { archive.close() }
        #expect(archive.entries.count == 29210)
        let versions = Set(archive.entries.map(\.unpackVersion))
        #expect(versions == [29] || versions == [20, 29], "\(versions)")
        #expect(!archive.entries.contains { $0.hasDamagedHeader })
        // A record (88 bytes), a piece (24), a stream start (8), and the name's bytes an entry (2% slack: the reservation
        // counts names as the headers show them): nothing else kept per entry, and the arena never doubled.
        let names = archive.entries.reduce(0) { $0 + $1.path.utf8.count }
        #expect(archive.catalogBytes <= archive.entries.count * (88 + 24 + 8) + names + names / 50 + 4096, "\(archive.catalogBytes) bytes, \(names) of names")
    }
}

enum RAR4Corpora {
    static let howfar = "zenodo-rar4-howfar/howfar.rar"
    static let isAvailable = FileManager.default.fileExists(atPath: RarCorpora.path(howfar).string)
}
