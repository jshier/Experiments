import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import Testing

/// Every kind of set, damaged every way a set is (a part missing, extra, swapped, cut short, from another set, a byte of a
/// header changed), used every way an archive is: reported each time, or right.
@Suite(.diskLifetimes, .ownThreads(timeLimit: .minutes(5))) struct DamagedSetTests {
    /// An archive to cut into parts.
    struct Subject: Sendable, CustomTestStringConvertible {
        enum Source: Sendable {
            case made(VolumeFixtures.Format)
            /// A Debian package of a made `.tar.gz`.
            case package
            case sample(set: String, String)
            /// Bytes of no format.
            case unknown
        }

        let name: String
        let source: Source
        /// Another archive of its format, for a part from another set; made ones make their own.
        var other: Source?
        /// Whether its files' contents carry checksums.
        var hasChecksums = true
        /// Whether something in it shows where it ends.
        var showsEnd = true
        /// Whether it's large enough (a thousand files) that the fast tests try only some damage.
        var isLarge = false

        var testDescription: String { name }

        /// The archive's bytes, and its files' contents.
        func make(_ source: Source, seed: UInt64, in directory: TemporaryDirectory) throws -> (bytes: Data, contents: [Data]) {
            switch source {
            case let .made(format):
                // Files of odd sizes, small enough that each part has headers, and unlike another set's.
                var contents = VolumeFixtures.Contents(files: 0, size: 0)
                for index in 0..<8 {
                    let bytes = SampleBytes.random(90 + 37 * index + Int(seed) * 11, seed: seed * 100 + UInt64(index))
                    contents.files["Fill/f\(index)"] = bytes
                    contents.single += bytes
                }
                let work = "work-\(format.rawValue)-\(seed)"
                let archive = try VolumeFixtures.make(format, contents, source: directory.path(work), in: directory.path(work + "/made"))
                return try (Data(contentsOf: URL(filePath: archive.string)), format.isSingleFile ? [Data(contents.single)] : contents.files.values.map { Data($0) })
            case .package:
                let data = try make(.made(.tarGz), seed: seed, in: directory)
                var bytes = Data("!<arch>\n".utf8)
                for (name, member) in [("debian-binary", Data("2.0\n".utf8)), ("control.tar.gz", data.bytes), ("data.tar.gz", data.bytes)] {
                    let size = String(member.count)
                    bytes += Data((name + String(repeating: " ", count: 16 - name.count) + "0           0     0     100644  ").utf8)
                    bytes += Data((size + String(repeating: " ", count: 10 - size.count) + "`\n").utf8) + member + (member.count % 2 == 1 ? [0x0A] : [])
                }
                return (bytes, data.contents)
            case let .sample(set, name): return try (Data(contentsOf: TestData.file(set: set, name: name)), [])
            case .unknown: return (Data(SampleBytes.random(5_000, seed: seed)), [])
            }
        }
    }

    static let subjects: [Subject] = {
        var subjects: [Subject] = VolumeFixtures.Format.available.map { format in
            var subject = Subject(name: format.fileName, source: .made(format))
            subject.hasChecksums = ![.tar, .cpio, .aar, .uu].contains(format)
            subject.showsEnd = format != .aar
            return subject
        }
        let rar = "libarchive-test/test_read_format_rar"
        subjects += [
            Subject(name: "five.rar", source: .sample(set: "rar-samples", rar + "5_multiple_files.rar"), other: .sample(set: "rar-samples", rar + "5_stored_manyfiles.rar")),
            Subject(name: "four.rar", source: .sample(set: "rar-samples", rar + "_unicode.rar"), other: .sample(set: "rar-samples", rar + "_windows.rar")),
            Subject(name: "icons.sit", source: .sample(set: "stuffit-samples", "archive.org-mg-icons/mac_os_hd_icons.sit"), other: .sample(set: "stuffit-samples", "archive.org-mg-icons/IconExchanger5.0.sit")),
            Subject(name: "icons.cpt", source: .sample(set: "compactpro-archives", "util-digsimramcircuit.cpt"), other: .sample(set: "compactpro-archives", "afterdark-crabs10.cpt")),
            Subject(name: "text.hqx", source: .sample(set: "mac-encodings", "binhex.hqx"), other: .sample(set: "mac-encodings", "binhex-cr.hqx")),
            Subject(name: "text.bin", source: .sample(set: "mac-encodings", "macbinary2.bin"), other: .sample(set: "mac-encodings", "macbinary-slash.bin"), hasChecksums: false),
            Subject(name: "package.deb", source: .package),
            Subject(name: "package.rpm", source: .sample(set: "linux-packages", "v4-gzip.rpm"), other: .sample(set: "linux-packages", "v6-gzip.rpm"), isLarge: true),
            Subject(name: "library.a", source: .sample(set: "linux-packages", "gnu.a"), other: .sample(set: "linux-packages", "bsd.a"), hasChecksums: false, showsEnd: false),
            Subject(name: "files.lzh", source: .sample(set: "lha-samples", "test/archives/lha_unix114i/h2_lh5.lzh"), other: .sample(set: "lha-samples", "test/archives/lha_unix114i/h0_lh0.lzh")),
            Subject(name: "audio.cab", source: .sample(set: "cabinet-samples", "Feb2010_X3DAudio_x86.cab"), other: .sample(set: "cabinet-samples", "NOV2007_X3DAudio_x86.cab")),
            // TNEF's sum of bytes can't see bytes moved, as two parts swapped within an attachment move them.
            Subject(name: "files.dat", source: .sample(set: "tnef-samples", "long-and-short.dat"), other: .sample(set: "tnef-samples", "one.dat"), hasChecksums: false, showsEnd: false),
            Subject(name: "installer.pkg", source: .sample(set: "installer-packages", "twins.pkg"), other: .sample(set: "installer-packages", "attributes.pkg")),
            Subject(name: "film.mkv", source: .unknown, other: .unknown, hasChecksums: false, showsEnd: false),
        ]
        return subjects
    }()

    /// What a use of a set gave.
    enum Outcome: Equatable {
        case reported(String)
        /// Nothing found, and said that nothing would be.
        case warned(String)
        case shown
    }

    /// `unwrap`'s uses of an archive, each reporting what's wrong or not.
    struct Uses {
        var list: Outcome, test: Outcome, extract: Outcome, info: Outcome
        /// What listing and extracting gave, where they reported nothing.
        var listing: [String] = [], tree: [String: Data] = [:]
        /// Whether it was read as the joined file of no format: one whose first part isn't its first.
        var isJoined = false
        var all: [(name: String, outcome: Outcome)] { [("list", list), ("test", test), ("extract", extract), ("info", info)] }
    }

    private static func outcome(_ body: () async throws(ArchiveError) -> [ArchiveFailure]) async -> Outcome {
        do throws(ArchiveError) {
            let failures = try await body()
            return failures.isEmpty ? .shown : .reported(failures.map(\.description).joined(separator: "; "))
        } catch {
            return .reported(error.message)
        }
    }

    static func use(_ path: FilePath, credentials: ArchiveCredentials, into output: URL) async throws -> Uses {
        let archive: Archive
        do throws(ArchiveError) { archive = try Archive.open(path, credentials: credentials) } catch {
            let failed = Outcome.reported(error.message)
            return Uses(list: failed, test: failed, extract: failed, info: failed)
        }
        defer { archive.close() }
        var uses = Uses(list: .shown, test: .shown, extract: .shown, info: .shown)
        uses.isJoined = archive.format == .splitFile
        var listing: [String] = []
        uses.list = await outcome { () async throws(ArchiveError) in
            listing = try await archive.catalog().map { "\($0.path) \($0.size ?? -1)" }
            return archive.problems
        }
        uses.listing = listing
        uses.test = await outcome { () async throws(ArchiveError) in try await archive.verify() }
        if uses.test == .shown, let unshown = archive.unshownEnd { uses.test = .warned(unshown) }
        uses.info = await outcome { () async throws(ArchiveError) in
            try await archive.checkEnd()
            return archive.problems
        }
        uses.extract = await outcome { () async throws(ArchiveError) in
            try await archive.extract(to: FilePath(output.path(percentEncoded: false))).failures
        }
        if uses.extract == .shown { uses.tree = try files(in: output) }
        return uses
    }

    private static func files(in folder: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path(percentEncoded: false)) {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.appending(path: path).path(percentEncoded: false), isDirectory: &isFolder), !isFolder.boolValue else { continue }
            files[path] = try Data(contentsOf: folder.appending(path: path))
        }
        return files
    }

    /// A set damaged one way.
    struct Damage {
        enum Kind: Equatable { case none, missing(Int), short(Int), extra, swapped, foreign(Int) }
        let kind: Kind
        let comment: String
        var files: [(name: String, bytes: Data)]
    }

    static func partName(_ name: String, _ number: Int) -> String { "\(name).\(String(repeating: "0", count: 3 - String(number).count))\(number)" }

    static func parts(_ name: String, _ bytes: Data, size: Int) -> [(name: String, bytes: Data)] {
        stride(from: 0, to: bytes.count, by: size).enumerated().map { (partName(name, $0.offset + 1), Data(bytes[$0.element..<min($0.element + size, bytes.count)])) }
    }

    /// `bytes` in five parts, the last the smallest, and every damage to them.
    static func damages(_ name: String, _ bytes: Data, other: Data) -> [Damage] {
        let size = bytes.count / 5 + (bytes.count / 5 % 2 == 0 ? 23 : 22) + bytes.count / 100
        let whole = parts(name, bytes, size: size), foreign = parts(name, other, size: size)
        var damages = Self.damages(whole, foreign: foreign.map(\.bytes))
        for extra in [whole[1].bytes, whole[whole.count - 1].bytes, foreign[foreign.count - 1].bytes, Data([0]), Data()] {
            damages.append(Damage(kind: .extra, comment: "an extra part of \(extra.count) bytes", files: whole + [(partName(name, whole.count + 1), extra)]))
        }
        return damages
    }

    static func damages(_ whole: [(name: String, bytes: Data)], foreign: [Data]) -> [Damage] {
        var damages = [Damage(kind: .none, comment: "whole", files: whole)]
        for index in whole.indices {
            let number = index + 1
            damages.append(Damage(kind: .missing(number), comment: "without part \(number)", files: whole.filter { $0.name != whole[index].name }))
            for count in Set([0, 1, whole[index].bytes.count / 2, whole[index].bytes.count - 1]) {
                var files = whole
                files[index].bytes = files[index].bytes.prefix(count)
                damages.append(Damage(kind: .short(number), comment: "part \(number) cut to \(count)", files: files))
            }
            if index + 1 < whole.count {
                var files = whole
                (files[index].bytes, files[index + 1].bytes) = (files[index + 1].bytes, files[index].bytes)
                damages.append(Damage(kind: .swapped, comment: "parts \(number) and \(number + 1) swapped", files: files))
            }
            if index < foreign.count {
                var files = whole
                files[index].bytes = foreign[index]
                damages.append(Damage(kind: .foreign(number), comment: "part \(number) of another set", files: files))
            }
        }
        return damages
    }

    /// Sets the formats make themselves, whose files have names of their own: RAR 5's, RAR 4's, and ZIP's.
    @Test(arguments: [
        ("rar-samples", (1...4).map { "libarchive-test/test_read_format_rar5_multiarchive_solid.part0\($0).rar" }),
        ("rar-samples", (1...6).map { "libarchive-test/test_rar_multivolume_multiple_files.part\($0).rar" }),
        ("nativezip-split", ["zip64.z01", "zip64.z02", "zip64.z03", "zip64.z04", "zip64.z05", "zip64.z06", "zip64.z07", "zip64.z08", "zip64.z09", "zip64.zip"]),
    ]) func volumes(set: String, names: [String]) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let whole = try names.map { try (name: $0.split(separator: "/").last.map(String.init)!, bytes: Data(contentsOf: TestData.file(set: set, name: $0))) }
        var right: Uses?
        for (index, damage) in Self.damages(whole, foreign: []).enumerated() {
            let folder = directory.path("d\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in damage.files { try file.bytes.write(to: folder.appending(path: file.name)) }
            for opened in Set([damage.files[0].name, damage.files[damage.files.count - 1].name]) {
                let uses = try await Self.use(FilePath(folder.appending(path: opened).path(percentEncoded: false)), credentials: ArchiveCredentials(), into: folder.appending(path: "out-\(opened)"))
                guard let right else {
                    #expect(uses.all.allSatisfy { $0.outcome == .shown || $0.name == "test" } && !uses.tree.isEmpty, "\(uses)")
                    right = uses
                    continue
                }
                for (name, outcome) in uses.all {
                    guard case .shown = outcome else { continue }
                    // The list of a set whose data is damaged is right.
                    let isRight = uses.listing == right.listing && (name == "list" || name == "info" || uses.tree == right.tree)
                    #expect(isRight, "\(name): \(damage.comment), from \(opened): silent (\(uses.listing.count) entries, \(uses.tree.count) files)")
                }
            }
        }
    }

    /// Every byte of small archives' headers changed, in a set: found, or every file still there and matching its checksum.
    static let checked: [String] = ["fill.zip", "fill.7z", "fill.tar", "fill.tar.gz", "fill.aea", "five.rar", "four.rar", "icons.sit", "icons.cpt", "text.hqx", "files.lzh", "files.dat"]

    static func changeBytes(_ subject: Subject, step: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let (bytes, contents) = try subject.make(subject.source, seed: 1, in: directory)
        let credentials = subject.name.hasSuffix(".aea") ? VolumeFixtures.credentials(.aea) : ArchiveCredentials()
        let size = bytes.count / 3 + 7
        for part in parts(subject.name, bytes, size: size) { try part.bytes.write(to: directory.path(part.name)) }
        let path = FilePath(directory.path(partName(subject.name, 1)).path(percentEncoded: false))
        let whole = try Archive.open(path, credentials: credentials)
        let count = try await whole.catalog().count
        whole.close()
        // Data nothing checks isn't damage a set could show.
        let unchecked: [Range<Int>] = subject.hasChecksums ? [] : contents.compactMap { content in
            bytes.firstRange(of: content).map { bytes.distance(from: bytes.startIndex, to: $0.lowerBound)..<bytes.distance(from: bytes.startIndex, to: $0.upperBound) }
        }
        for position in stride(from: 0, to: bytes.count, by: step) where !unchecked.contains(where: { $0.contains(position) }) {
            for change: UInt8 in [0x01, 0x55, 0xFF] {
                var part = Data(bytes[(position / size * size)..<min((position / size + 1) * size, bytes.count)])
                let file = directory.path(partName(subject.name, position / size + 1))
                part[position % size] ^= change
                try part.write(to: file)
                do throws(ArchiveError) {
                    let archive = try Archive.open(path, credentials: credentials)
                    defer { archive.close() }
                    let failures = try await archive.verify()
                    if failures.isEmpty {
                        let entries = try await archive.catalog().count
                        #expect(entries == count, "\(subject.name): byte \(position) changed by \(change): \(entries) entries of \(count)")
                    }
                } catch {} // Found.
            }
            try Data(bytes[(position / size * size)..<min((position / size + 1) * size, bytes.count)]).write(to: directory.path(partName(subject.name, position / size + 1)))
        }
    }

    @Test(arguments: subjects.filter { checked.contains($0.name) }) func changedBytes(subject: Subject) async throws {
        try await Self.changeBytes(subject, step: 11)
    }

    @Test(arguments: subjects) func parts(subject: Subject) async throws {
        try await Self.damageParts(subject, step: subject.isLarge ? 7 : 1)
    }

    static func damageParts(_ subject: Subject, step: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = try subject.make(subject.source, seed: 1, in: directory).bytes
        let other = try subject.make(subject.other ?? subject.source, seed: 2, in: directory).bytes
        let credentials = subject.name.hasSuffix(".aea") ? VolumeFixtures.credentials(.aea) : ArchiveCredentials()
        var right: Uses?
        for (index, damage) in Self.damages(subject.name, bytes, other: other).enumerated() where index % step == 0 {
            let folder = directory.path("d\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in damage.files { try file.bytes.write(to: folder.appending(path: file.name)) }
            for opened in Set([damage.files[0].name, damage.files[damage.files.count - 1].name]) {
                let uses = try await Self.use(
                    FilePath(folder.appending(path: opened).path(percentEncoded: false)), credentials: credentials, into: folder.appending(path: "out-\(opened)")
                )
                guard let whole = right else {
                    // The set itself, right as nothing can show it isn't.
                    #expect(uses.all.allSatisfy { if case .reported = $0.outcome { false } else { true } }, "\(uses)")
                    #expect(!uses.listing.isEmpty && !uses.tree.isEmpty)
                    if case .warned = uses.test { #expect(!subject.showsEnd) } else { #expect(subject.showsEnd) }
                    right = uses
                    continue
                }
                let comment: Comment = "\(damage.comment), from \(opened)"
                let isRight = uses.tree == whole.tree && uses.listing == whole.listing
                for (name, outcome) in uses.all {
                    switch outcome {
                    case let .reported(message):
                        // The file's named: the missing one, or one that's too short.
                        switch damage.kind {
                        case let .missing(number) where number < 5: #expect(message.contains(Self.partName(subject.name, number)), "\(name): \(comment): \(message)")
                        case .missing: #expect(message.contains(subject.name + ".00"), "\(name): \(comment): \(message)")
                        case let .short(number) where number < 5: #expect(message.contains(Self.partName(subject.name, number)), "\(name): \(comment): \(message)")
                        case .none: Issue.record("\(name): \(comment): \(message)")
                        default: break
                        }
                    case .warned:
                        // Only what nothing can show: parts missing at the end, and a joined file's bytes.
                        let isUnknowable: Bool = switch damage.kind {
                        case .missing(5), .short(5), .extra: true
                        default: uses.isJoined || !subject.hasChecksums && uses.listing.count == whole.listing.count
                        }
                        #expect(isRight || isUnknowable, "\(name): \(comment)")
                    case .shown:
                        if isRight { continue }
                        // Listing, extracting, and info say no more than testing can.
                        if case .warned = uses.test { continue }
                        // A list is right about files whose data isn't.
                        if name != "extract", name != "test", uses.listing == whole.listing { continue }
                        // Nor does anything check the data of a format without checksums, where its headers are right.
                        if !subject.hasChecksums, uses.listing.count == whole.listing.count { continue }
                        Issue.record("\(name): \(comment): silent (\(uses.listing.count) entries, \(uses.tree.count) files)")
                    }
                }
            }
        }
    }
}

/// Every byte, rather than one in eleven.
@Suite(.bulk, .diskLifetimes) struct DamagedSetBulkTests {
    @Test(arguments: DamagedSetTests.subjects.filter { DamagedSetTests.checked.contains($0.name) })
    func everyChangedByte(subject: DamagedSetTests.Subject) async throws {
        try await DamagedSetTests.changeBytes(subject, step: 1)
    }

    @Test(arguments: DamagedSetTests.subjects.filter(\.isLarge)) func everyDamagedPart(subject: DamagedSetTests.Subject) async throws {
        try await DamagedSetTests.damageParts(subject, step: 1)
    }
}
