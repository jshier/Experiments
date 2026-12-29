import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeStuffIt
import Testing

/// The stuffit-samples set (`Tools/test-data fetch stuffit-samples`): real archives, checked by their own CRC-16s.
enum StuffItSamples {
    static let directory = TestData.directory(set: "stuffit-samples")
    static let available = FileManager.default.fileExists(atPath: directory.appending(path: "StuffIt-Go/SITv1-13.sit").path(percentEncoded: false))

    static func path(_ name: String) -> FilePath {
        FilePath(directory.appending(path: name).path(percentEncoded: false))
    }

    /// Every sample with a signature this reads at its start (classic, StuffIt 5).
    static func readable() throws -> [String] {
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        var names: [String] = []
        while let url = enumerator?.nextObject() as? URL {
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            let head = [UInt8]((try? handle.read(upToCount: 100)) ?? Data())
            try? handle.close()
            if StuffItArchive.hasMagic(head.span.bytes) {
                names.append(String(url.path(percentEncoded: false).dropFirst(directory.path(percentEncoded: false).count)))
            }
        }
        return names.sorted()
    }

    /// Samples whose stored CRC doesn't match their bytes, as `unar` finds too ("Wrong checksum").
    /// Samples unar fails too: a wrong CRC (Jaz); StuffIt 1's "new DES" encryption, which sets no encryption bit (methods
    /// 19 and 24 read as 3 and 8); one Huffman fork whose stored CRC is wrong (the same fork decodes in four other samples).
    static let damaged: Set = [
        "/archive.org-Macintosh_Garden_Apps_J_2017/Jaz_Install_4.3.img_.sit", "/StuffIt-Go/v1-lzm-newde-password123.sit",
        "/StuffIt-Go/v1-huffman.sit",
    ]

    /// StuffIt X archives with recovery records ("recoverability", "redundancy"): their elements aren't the ones
    /// XADMaster reads (lsar: "Archive parsing failed"), and this refuses them as damaged too.
    static let recoveryRecords: Set = [
        "/ssokolow-stuffit-test-files/testfile.stuffit7_dlx.mac9.recoverability.sitx",
        "/ssokolow-stuffit-test-files/testfile.stuffit7_dlx.macx1.recoverability.sitx",
        "/ssokolow-stuffit-test-files/testfile.stuffit_deluxe_2009.win.redundancy.sitx",
        "/ssokolow-stuffit-test-files/testfile.stuffit_deluxe_2010.win.redundancy.sitx",
    ]

    /// The methods the samples use that have no decoder here: any other refused method is an issue (an empty fork
    /// once refused as "stored" hid behind a blanket `.unsupportedMethod`).
    static let withoutDecoders: Set<StuffItMethod> = [.blend, .otherX(7), .preprocessing(4)]

    /// The passwords the samples' sources give: ssokolow's "password", StuffIt-Go's in the name, XADMaster's the name's
    /// stem, kasper5's the stem of the archive.
    static func password(for name: String) -> String? {
        let file = (name as NSString).lastPathComponent
        if name.hasPrefix("/ssokolow-stuffit-test-files/"), file.contains(".password.") { return "password" }
        if file.contains("-password123") { return "password123" }
        if name.hasPrefix("/XADMaster/"), let stem = file.split(separator: ".").first, stem.allSatisfy(\.isNumber) { return String(stem) }
        if name.hasPrefix("/kasper5/") { return ["holy", "ii$Qcq"].first { file.hasPrefix($0) } }
        return nil
    }

    /// Verifies the archive, with its password if it's known: failures other than an unsupported method, encryption
    /// this can't decrypt, or a password that isn't known are issues. Returns the forks checked and refused.
    static func check(_ name: String) async throws -> (checked: Int, unsupported: Int) {
        let archive = try StuffItArchive(path: path(name))
        defer { archive.close() }
        let password = password(for: name)
        let failures = try await archive.verify(password: password)
        var unsupported = 0
        for failure in failures {
            switch failure.error {
            case let .unsupportedMethod(method, _) where StuffItSamples.withoutDecoders.contains(method): unsupported += 1
            case .encrypted: unsupported += 1
            case .passwordRequired where password == nil: unsupported += 1
            case .crcMismatch where damaged.contains(name), .decoding where damaged.contains(name): continue
            default: Issue.record("\(name): \(failure)")
            }
        }
        let forks = archive.entries.reduce(0) { $0 + ($1.dataFork == nil ? 0 : 1) + ($1.resourceFork == nil ? 0 : 1) }
        return (forks - unsupported, unsupported)
    }
}

@Suite(.enabled(if: StuffItSamples.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
struct CorpusTests {
    /// StuffIt-Go's one-method sample and an icon collection (folders, resource forks): every fork's CRC.
    @Test func samples() async throws {
        let one = try await StuffItSamples.check("StuffIt-Go/SITv1-13.sit")
        #expect(one.checked > 0 && one.unsupported == 0)
        let icons = try await StuffItSamples.check("archive.org-mg-icons/dilbert_icons.sit")
        #expect(icons.checked > 10 && icons.unsupported == 0)
        let archive = try StuffItArchive(path: StuffItSamples.path("archive.org-mg-icons/dilbert_icons.sit"))
        defer { archive.close() }
        #expect(archive.entries.contains { $0.kind == .directory })
        #expect(archive.entries.contains { $0.resourceFork != nil })
    }

    /// A StuffIt X file with only a resource fork ('Test Image', a PICT's icon) has an empty data fork in no stream: it
    /// verifies and extracts (it was refused as an unsupported "stored" method).
    @Test func stuffItXResourceOnly() async throws {
        let archive = try StuffItArchive(path: StuffItSamples.path("ssokolow-stuffit-test-files/testfile.stuffit7_dlx.mac9.sitx"))
        defer { archive.close() }
        let image = try #require(archive.entries.first { $0.path == "Test Image" })
        #expect(image.resourceFork != nil && image.dataFork?.size == 0)
        #expect(try await archive.contents(of: image).isEmpty)
        #expect(try await archive.verify().isEmpty)
    }

    /// Windows self-extractors: the archive after the program (at the overlay, or 32 bytes on) lists as the same
    /// archive made as a `.sit` does; StuffIt X ones (2009, 2010) list and verify as their `.sitx` do.
    @Test func windowsSelfExtractors() async throws {
        let folder = "ssokolow-stuffit-test-files/"
        for name in ["testfile.stuffit7_dlx.mac9", "testfile.stuffit7_dlx.macx1.comment", "testfile.stuffit651_dlx.mac9"] {
            let exe = try StuffItArchive(path: StuffItSamples.path(folder + name + ".exe"))
            defer { exe.close() }
            let sit = try StuffItArchive(path: StuffItSamples.path(folder + name + ".sit"))
            defer { sit.close() }
            #expect(exe.format == .stuffIt5 && !exe.entries.isEmpty)
            #expect(exe.entries.map(\.path) == sit.entries.map(\.path), "\(name)")
            #expect(exe.entries.map(\.dataFork?.size) == sit.entries.map(\.dataFork?.size), "\(name)")
        }
        let windows = try StuffItArchive(path: StuffItSamples.path(folder + "testfile.stuffit7.win.exe"))
        defer { windows.close() }
        #expect(!windows.entries.isEmpty)
        for year in ["2009", "2010"] {
            let exe = try StuffItArchive(path: StuffItSamples.path(folder + "testfile.stuffit_deluxe_\(year).win.install.exe"))
            defer { exe.close() }
            let sitx = try StuffItArchive(path: StuffItSamples.path(folder + "testfile.stuffit_deluxe_\(year).win.sitx"))
            defer { sitx.close() }
            #expect(exe.format == .stuffItX && !exe.entries.isEmpty)
            #expect(exe.entries.map(\.path) == sitx.entries.map(\.path), "\(year)")
            let failures = try await exe.verify()
            #expect(failures.isEmpty, "\(year): \(failures)")
        }
    }
}

@Suite(.bulk, .enabled(if: StuffItSamples.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
struct CorpusBulkTests {
    /// Every sample this reads (classic and StuffIt 5) opens and every fork with a supported method decodes to its CRC.
    @Test func everySample() async throws {
        var checked = 0, unsupported = 0, archives = 0
        var refusedArchives: [String] = []
        for name in try StuffItSamples.readable() {
            do {
                let result = try await StuffItSamples.check(name)
                checked += result.checked
                unsupported += result.unsupported
                archives += 1
            } catch let StuffItError.unsupportedFormat(format) {
                refusedArchives.append("\(name) (\(format))")
            } catch StuffItError.invalidHeader where StuffItSamples.recoveryRecords.contains(name) {
                refusedArchives.append("\(name) (recovery records)")
            } catch {
                Issue.record("\(name): \(error)")
            }
        }
        print("samples: \(archives) archives, \(checked) forks checked, \(unsupported) refused; \(refusedArchives.count) archives refused: \(refusedArchives)")
        // Measured 2026-12-12: 151 archives start with a signature this reads (classic, StuffIt 5, StuffIt X; the rest
        // are wrapped: BinHex, MacBinary, AppleSingle), 2,416 forks check, 79 are refused (encryption this can't
        // decrypt, the methods in `withoutDecoders`).
        #expect(archives >= 151 && checked >= 2416)
    }
}

/// Every sample lsar reads as classic StuffIt or StuffIt 5, listed here and compared with its `lsar -j` manifest (the
/// stuffit-manifests set, made under TZ=UTC): the same paths in the same order, and per fork with bytes its size,
/// method, and stored CRC; per entry its Finder type, creator, and flags, and its modification date's wall-clock time
/// (lsar's under UTC is the stored local time; this one's, shown in the zone it was made in, must give it back).
/// Entries this can't decode are compared too: listing needs no decoder.
@Suite(.enabled(if: StuffItManifests.available, "no manifests: Tools/test-data fetch stuffit-manifests"))
struct ManifestTests {
    @Test func everyManifest() throws {
        var archives = 0, forks = 0
        for name in try StuffItManifests.names() {
            let manifest = try StuffItManifests.load(name)
            guard ["StuffIt", "StuffIt 5"].contains(manifest.format) else { continue }
            let archive = try StuffItArchive(path: StuffItSamples.path(name))
            defer { archive.close() }
            forks += StuffItManifests.compare(archive, with: manifest, name: name)
            archives += 1
        }
        // Measured 2026-12-12: 113 archives (lsar refuses the other 6 this reads: encrypted), 1,279 forks with bytes.
        #expect(archives >= 113 && forks >= 1279, "\(archives) archives, \(forks) forks")
    }
}

/// What shows an archive isn't whole: every sample StuffIt wrote states its size, and StuffIt 5's headers match their CRCs and
/// lead to its end. (stuffit-rs's archives don't.)
@Suite(.enabled(if: StuffItSamples.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
struct StatedSizeTests {
    @Test func everySample() throws {
        var archives = 0
        for name in try StuffItSamples.readable() where !name.contains("stuffit-rs/") {
            guard let archive = try? StuffItArchive(path: StuffItSamples.path(name)), let stated = archive.statedByteCount else { continue }
            defer { archive.close() }
            #expect(stated == archive.byteCount && archive.damagedHeaderCount == 0, "\(name): \(stated) of \(archive.byteCount), \(archive.damagedHeaderCount) damaged")
            archives += 1
        }
        #expect(archives >= 90)
    }
}

/// The stuffit-manifests set: `lsar -j` per sample.
enum StuffItManifests {
    static let directory = TestData.directory(set: "stuffit-manifests")
    static let available = StuffItSamples.available
        && FileManager.default.fileExists(atPath: directory.appending(path: "StuffIt-Go/SITv1-13.sit.json").path(percentEncoded: false))

    struct Manifest {
        var format: String
        var entries: [[String: Any]]
    }

    /// The samples with a manifest, as paths in the samples set.
    static func names() throws -> [String] {
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        var names: [String] = []
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "json" else { continue }
            names.append(String(url.deletingPathExtension().path(percentEncoded: false).dropFirst(directory.path(percentEncoded: false).count)))
        }
        return names.sorted()
    }

    static func load(_ name: String) throws -> Manifest {
        let data = try Data(contentsOf: directory.appending(path: name + ".json"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return Manifest(format: object["format"] as? String ?? "", entries: object["entries"] as? [[String: Any]] ?? [])
    }

    /// Compares the archive's entries with lsar's; returns the forks with bytes compared.
    static func compare(_ archive: StuffItArchive, with manifest: Manifest, name: String) -> Int {
        // lsar's paths in order of first appearance (a file with both forks is two entries).
        var paths: [String] = []
        for entry in manifest.entries {
            let path = entry["XADFileName"] as? String ?? ""
            if paths.last != path { paths.append(path) }
        }
        let entries = Array(archive.entries)
        let mine = entries.map(\.path)
        guard mine == paths else {
            Issue.record("\(name): paths \(mine.prefix(5))… vs lsar's \(paths.prefix(5))…")
            return 0
        }
        let byPath = Dictionary(entries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var compared = 0
        for listed in manifest.entries {
            let path = listed["XADFileName"] as? String ?? ""
            guard let entry = byPath[path] else { continue }
            let int = { (key: String) in (listed[key] as? NSNumber)?.int64Value }
            if (listed["XADIsDirectory"] as? Bool) == true {
                if entry.kind != .directory { Issue.record("\(name): \(path) isn't a folder here") }
                continue
            }
            let isResource = (listed["XADIsResourceFork"] as? Bool) == true
            if let type = int("XADFileType"), UInt32(type) != entry.finderInfo.type.rawValue {
                Issue.record("\(name): \(path): type \(entry.finderInfo.type) vs lsar's \(type)")
            }
            if let creator = int("XADFileCreator"), UInt32(creator) != entry.finderInfo.creator.rawValue {
                Issue.record("\(name): \(path): creator \(entry.finderInfo.creator) vs lsar's \(creator)")
            }
            if let flags = int("XADFinderFlags"), UInt16(flags) != entry.finderInfo.flags {
                Issue.record("\(name): \(path): Finder flags \(entry.finderInfo.flags) vs lsar's \(flags)")
            }
            if let date = listed["XADLastModificationDate"] as? String, !date.hasPrefix("1904-01-01"), let wall = wallClock(entry.modificationTime),
               wall != String(date.prefix(19)) {
                Issue.record("\(name): \(path): modified \(wall) vs lsar's \(date)")
            }
            let size = int("XADFileSize") ?? -1
            guard size > 0 else { continue }
            guard let fork = isResource ? entry.resourceFork : entry.dataFork else {
                Issue.record("\(name): \(path): no \(isResource ? "resource" : "data") fork here")
                continue
            }
            if Int64(fork.size) != size { Issue.record("\(name): \(path): size \(fork.size) vs lsar's \(size)") }
            if let method = int("StuffItCompressionMethod"), Int64(fork.method.number) != method & 0x0F {
                Issue.record("\(name): \(path): method \(fork.method.number) vs lsar's \(method)")
            }
            if let crc = int("StuffItCRC16"), Int64(fork.crc) != crc { Issue.record("\(name): \(path): CRC \(fork.crc) vs lsar's \(crc)") }
            compared += 1
        }
        return compared
    }

    /// The local wall-clock time of `time`, as lsar prints a stored local time under UTC.
    static func wallClock(_ time: Timestamp?) -> String? {
        guard let time else { return nil }
        var seconds = time_t(time.seconds)
        var fields = tm()
        guard localtime_r(&seconds, &fields) != nil else { return nil }
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d", fields.tm_year + 1900, fields.tm_mon + 1, fields.tm_mday, fields.tm_hour, fields.tm_min,
            fields.tm_sec
        )
    }
}

/// Records each difference between an extraction here and unar's of the archive `name`, leaving out the paths `refused` here: an
/// item's data, resource fork, Finder type, creator, and flags, and modification time (but for `undated`'s, which have none).
///
/// - Returns: The items compared.
func compareTrees(_ ours: URL, with theirs: URL, name: String, refused: Set<String> = [], undated: Set<String> = []) throws -> Int {
    var compared = 0
    let mine = try readTree(ours, including: [.contents, .attributes, .modification])
    let reference = try readTree(theirs, including: [.contents, .attributes, .modification]).filter { !refused.contains($0.key) }
    if Set(mine.keys) != Set(reference.keys) {
        Issue.record("\(name): paths only here \(Set(mine.keys).subtracting(reference.keys).sorted()), only unar's \(Set(reference.keys).subtracting(mine.keys).sorted())")
    }
    for (path, item) in mine {
        guard let other = reference[path] else { continue }
        if item.contents != other.contents { Issue.record("\(name): \(path): data differs") }
        if item.attributes?["com.apple.ResourceFork"] != other.attributes?["com.apple.ResourceFork"] {
            Issue.record("\(name): \(path): resource fork differs")
        }
        let finder = item.attributes?["com.apple.FinderInfo"].map { Array($0.prefix(10)) }
        let otherFinder = other.attributes?["com.apple.FinderInfo"].map { Array($0.prefix(10)) }
        if finder != otherFinder { Issue.record("\(name): \(path): Finder info \(String(describing: finder)) vs unar's \(String(describing: otherFinder))") }
        // Local times both, unar's with today's offset from UTC, these with the date's: an hour apart at most (since
        // 1970: before, the zone's history differs more, Local Mean Time in 1904). A stored 0 is no date here (the
        // time left as made) and 1904 for unar.
        if !undated.contains(path), let time = item.modification?.seconds, let other = other.modification?.seconds, time > 0, other > 0,
           ![0, 3600].contains(abs(time - other)) {
            Issue.record("\(name): \(path): modified \(time) vs unar's \(other)")
        }
        compared += 1
    }
    return compared
}

/// Every sample this reads extracted by this package and by `unar` (XADMaster 1.10.x, which every sample here was checked
/// with), item by item: the same paths, data, resource forks, Finder type, creator, and flags, and modification times (an hour apart at most:
/// unar applies today's offset from UTC, this the date's). Entries this package
/// refuses (methods without a decoder, encryption it can't decrypt or whose password isn't known) are left out of both sides; known passwords go to both; archives `unar` can't extract are skipped.
@Suite(.bulk, .diskLifetimes, .enabled(if: StuffItSamples.available && ExternalTool.locate("unar") != nil, "needs the StuffIt samples and unar"))
struct UnarComparisonTests {
    @Test func everySample() async throws {
        let unar = try #require(ExternalTool.locate("unar"))
        var compared = 0
        for name in try StuffItSamples.readable() {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let ours = directory.url.appending(path: "ours"), theirs = directory.url.appending(path: "theirs")
            let opened: StuffItArchive
            do {
                opened = try StuffItArchive(path: StuffItSamples.path(name))
            } catch .unsupportedFormat {
                continue // Counted by CorpusBulkTests.
            } catch .invalidHeader where StuffItSamples.recoveryRecords.contains(name) {
                continue // unar can't read them either.
            }
            let archive = opened
            defer { archive.close() }
            let password = StuffItSamples.password(for: name)
            var options = StuffItExtractionOptions()
            options.disk.stopsOnFirstFailure = false
            options.password = password
            let summary = try await archive.extract(to: FilePath(ours.path(percentEncoded: false)), options: options)
            let refused = Set(summary.failures.map(\.entry.path))
            for failure in summary.failures {
                switch failure.error {
                case let .unsupportedMethod(method, _) where StuffItSamples.withoutDecoders.contains(method): continue
                case .encrypted: continue
                case .passwordRequired where password == nil: continue
                case .crcMismatch where StuffItSamples.damaged.contains(name), .decoding where StuffItSamples.damaged.contains(name): continue
                default: Issue.record("\(name): \(failure)")
                }
            }
            do {
                try ExternalTool.run(unar, ["-q", "-D"] + (password.map { ["-p", $0] } ?? []) + ["-o", theirs.path(percentEncoded: false), StuffItSamples.path(name).string])
            } catch {
                continue
            }
            compared += try compareTrees(ours, with: theirs, name: name, refused: refused)
        }
        print("compared \(compared) items with unar")
        #expect(compared > 500)
    }
}
