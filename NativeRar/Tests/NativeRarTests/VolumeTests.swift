import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeRar
import Testing

/// Volume sets, copied into a temporary directory and broken: every volume missing in turn, volumes out of order, a
/// volume from another archive, old-style names.
@Suite(.samples, .diskLifetimes)
struct VolumeTests {
    /// Sets of 3 or more volumes: a solid one, a non-solid one with a file across every volume, BLAKE2sp parts.
    static let sets: [(directory: String, base: String, digits: Int, count: Int)] = [
        ("rarfile", "rar5-vols", 1, 3),
        ("libarchive-test", "test_read_format_rar5_multiarchive_solid", 2, 4),
        ("junrar/test/resources/com/github/junrar/volumes/rar5-part", "blake", 1, 3),
        ("junrar/test/resources/com/github/junrar/volumes/rar5-part", "solid", 1, 4),
    ]

    static func name(_ base: String, _ number: Int, digits: Int) -> String {
        "\(base).part\(String(repeating: "0", count: max(0, digits - String(number).count)))\(number).rar"
    }

    /// Copies a set into `directory`, returning its volumes' names.
    static func copy(_ set: (directory: String, base: String, digits: Int, count: Int), into directory: TemporaryDirectory) throws -> [String] {
        try (1...set.count).map { number in
            let name = name(set.base, number, digits: set.digits)
            try FileManager.default.copyItem(at: Samples.root.appending(path: "\(set.directory)/\(name)"), to: directory.path(name))
            return name
        }
    }

    static func path(_ directory: TemporaryDirectory, _ name: String) -> FilePath {
        FilePath(directory.path(name).path(percentEncoded: false))
    }

    /// The set extracted from its first volume: every file, unrar's contents.
    static func extractedTree(_ archive: RarArchive, into directory: TemporaryDirectory) async throws -> [TreeItem] {
        let root = directory.path("out")
        let summary = try await archive.extract(to: FilePath(root.path(percentEncoded: false)))
        #expect(summary.failures.isEmpty)
        return try TreeItem.items(of: root)
    }

    @Test(arguments: 0..<sets.count) func fromAnyVolume(_ index: Int) async throws {
        let set = Self.sets[index]
        let directory = try TemporaryDirectory(prefix: "NativeRarVolumes")
        defer { directory.remove() }
        let names = try Self.copy(set, into: directory)
        let first = try RarArchive(path: Self.path(directory, names[0]))
        #expect(first.volumePaths == names.map { Self.path(directory, $0) })
        #expect(try await first.verify().isEmpty)
        let expected = try Extractions.isAvailable ? Extractions.manifest("\(set.directory)/\(names[0])", tool: "unrar") : nil
        for name in names.dropFirst() {
            let later = try RarArchive(path: Self.path(directory, name))
            #expect(later.volumePaths == first.volumePaths)
            #expect(Array(later.entries) == Array(first.entries))
        }
        if let expected {
            let tree = try await Self.extractedTree(first, into: directory)
            #expect(ComparisonTests.contentDifferences(tree, expected) == [])
        }
    }

    @Test(arguments: 0..<sets.count) func missingVolume(_ index: Int) throws {
        let set = Self.sets[index]
        for missing in 0..<set.count {
            let directory = try TemporaryDirectory(prefix: "NativeRarVolumes")
            defer { directory.remove() }
            let names = try Self.copy(set, into: directory)
            try FileManager.default.removeItem(at: directory.path(names[missing]))
            // From every volume still there, the missing one is named.
            for (opened, name) in names.enumerated() where opened != missing {
                #expect(throws: RarError.missingVolume(Self.path(directory, names[missing]).string)) {
                    _ = try RarArchive(path: Self.path(directory, name))
                }
            }
        }
    }

    @Test(arguments: 0..<sets.count) func outOfOrder(_ index: Int) throws {
        let set = Self.sets[index]
        let directory = try TemporaryDirectory(prefix: "NativeRarVolumes")
        defer { directory.remove() }
        let names = try Self.copy(set, into: directory)
        // Volumes 2 and 3 swapped.
        let swap = directory.path("swap")
        try FileManager.default.moveItem(at: directory.path(names[1]), to: swap)
        try FileManager.default.moveItem(at: directory.path(names[2]), to: directory.path(names[1]))
        try FileManager.default.moveItem(at: swap, to: directory.path(names[2]))
        #expect(throws: RarError.wrongVolume(Self.path(directory, names[1]).string)) {
            _ = try RarArchive(path: Self.path(directory, names[0]))
        }
    }

    @Test func foreignVolume() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarVolumes")
        defer { directory.remove() }
        // rarfile's set with junrar's `vols` second volume in its place.
        let names = try Self.copy(Self.sets[0], into: directory)
        try FileManager.default.removeItem(at: directory.path(names[1]))
        try FileManager.default.copyItem(
            at: Samples.root.appending(path: "junrar/test/resources/com/github/junrar/volumes/rar5-part/vols.part2.rar"), to: directory.path(names[1])
        )
        #expect(throws: RarError.wrongVolume(Self.path(directory, names[1]).string)) {
            _ = try RarArchive(path: Self.path(directory, names[0]))
        }
    }

    /// The same set named the old way (`name.rar`, `name.r00`, `name.r01`): found from any volume.
    @Test func oldNames() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarVolumes")
        defer { directory.remove() }
        let names = try Self.copy(Self.sets[0], into: directory)
        let old = ["old.rar", "old.r00", "old.r01"]
        for (name, renamed) in zip(names, old) {
            try FileManager.default.moveItem(at: directory.path(name), to: directory.path(renamed))
        }
        for name in old {
            let archive = try RarArchive(path: Self.path(directory, name))
            #expect(archive.volumePaths == old.map { Self.path(directory, $0) })
            #expect(try await archive.verify().isEmpty)
        }
    }

    /// A first volume with another extension (a self-extractor's `name.part1.exe`) is found from a later one.
    @Test func firstVolumeAnotherExtension() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarVolumes")
        defer { directory.remove() }
        let names = try Self.copy(Self.sets[0], into: directory)
        try FileManager.default.moveItem(at: directory.path(names[0]), to: directory.path("rar5-vols.part1.exe"))
        let archive = try RarArchive(path: Self.path(directory, names[1]))
        #expect(archive.volumePaths.first == Self.path(directory, "rar5-vols.part1.exe"))
    }

    /// So it is where the volumes' names are decomposed, and the later one's is given composed. (The volumes to which those are one name are those to which `a` and
    /// `A` are.)
    @Test(.needs(.caseInsensitiveNames)) func firstVolumeInAnotherNormalization() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarVolumes")
        defer { directory.remove() }
        let names = try Self.copy(Self.sets[0], into: directory)
        // By `rename`: Foundation's calls decompose names themselves.
        for (index, name) in names.enumerated() {
            #expect(rename(directory.path(name).path, "\(directory.url.path)/e\u{301}.part\(index + 1).\(index == 0 ? "exe" : "rar")") == 0)
        }
        let archive = try RarArchive(path: Self.path(directory, "\u{E9}.part2.rar"))
        #expect(archive.volumePaths.first?.lastComponent?.string == "e\u{301}.part1.exe")
    }

    /// A packed part's checksum (non-last parts carry their own) is checked: a byte flipped in a middle volume's part is
    /// a warning naming the volume, and the file's own checksum (or its decoding) fails it, as unrar reports both.
    @Test func packedChecksum() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarVolumes")
        defer { directory.remove() }
        let names = try Self.copy(Self.sets[0], into: directory)
        let middle = directory.path(names[1])
        var bytes = try [UInt8](Data(contentsOf: middle))
        bytes[bytes.count / 2] ^= 0x01
        try Data(bytes).write(to: middle)
        let archive = try RarArchive(path: Self.path(directory, names[0]))
        let verification = try await archive.verification()
        #expect(!verification.failures.isEmpty)
        let volume = Self.path(directory, names[1]).string
        #expect(verification.warnings.count == 1)
        for warning in verification.warnings {
            guard case let .packedChecksumMismatch(_, failed) = warning.issue else {
                Issue.record("\(warning)")
                continue
            }
            #expect(failed == volume)
        }
        for failure in verification.failures {
            if case .packedChecksumMismatch = failure.error { Issue.record("\(failure)") }
        }
        // Extraction notes it as its readers pass the part, the same once.
        var options = RarExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let summary = try await archive.extract(to: FilePath(directory.path("out").path(percentEncoded: false)), options: options)
        #expect(!summary.failures.isEmpty)
        #expect(summary.warnings.map(\.issue) == verification.warnings.map(\.issue))
        archive.close()
    }
}

/// Sets recognized from names alone, as the Unwrap app and `unwrap` group volumes before opening any.
struct VolumeNameTests {
    @Test(arguments: [
        ("backup.part03.rar", "backup.part01.rar", "backup", true),
        ("backup.part1.rar", "backup.part1.rar", "backup", true),
        ("Backup.PART10.RAR", "Backup.PART01.RAR", "Backup", true),
        ("v1.2.part099.rar", "v1.2.part001.rar", "v1.2", true),
        ("backup.rar", "backup.rar", "backup", false),
        ("backup.r00", "backup.rar", "backup", false),
        ("backup.s12", "backup.rar", "backup", false),
        ("backup.Z99", "backup.rar", "backup", false),
        ("backup1.rar", "backup1.rar", "backup1", false),
        ("backup.part.rar", "backup.part.rar", "backup.part", false),
    ])
    func recognized(_ name: String, first: String, set: String, isNew: Bool) {
        let found = RarArchive.volumeSet(ofFileNamed: name)
        #expect(found?.firstVolume == first)
        #expect(found?.name == set)
        #expect(found?.isNewNumbering == isNew)
    }

    @Test(arguments: ["backup.zip", "backup.a01", "backup.r0", "backup.r000", "rar", ".rar", "backup", "backup.part03.zip"])
    func notAVolume(_ name: String) {
        #expect(RarArchive.volumeSet(ofFileNamed: name) == nil)
    }
}
