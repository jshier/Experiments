import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeRar
import Testing

/// Extracting a subset of the entries (``RarExtractionOptions/subset``): the full extraction's tree restricted to them
/// and the folders above them; unselected entries not checked, streams without a needed file not decoded, a solid
/// stream decoded only up to its last needed file; hard links and copies whose targets aren't selected made from their
/// sources, written hidden.
@Suite(.diskLifetimes)
struct SubsetTests {
    typealias Build = RarBuilder

    /// The selected entries' paths in the destination (the archives here have clean names).
    static func paths(_ archive: RarArchive, _ indices: [Int]) -> Set<String> {
        Set(indices.map { archive.entries[$0].path })
    }

    /// Extracts `archive` (every entry, or `selected` with the sources their links and copies need) into `name`. Times
    /// are compared where every entry has one (one without is made now).
    static func extract(
        _ archive: RarArchive, _ selected: [Int]?, into directory: TemporaryDirectory, name: String, probe: ExtractionProbe? = nil,
        sources: [Int]? = nil, smallPool: Bool = false
    ) async throws -> (failures: [RarExtractionFailure], tree: [String: DiskTestSupport.TreeItem]) {
        let parts: TreeParts = archive.entries.allSatisfy { $0.modificationTime != nil } ? [.contents, .modification, .hardLinks] : [.contents, .hardLinks]
        var options = RarExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        options.probe = probe
        if smallPool {
            // Two 64 KiB chunks: an unselected file's chunks not given back stall the stream.
            options.chunkSize = 64 << 10
            options.decodingMemory = 128 << 10
        }
        if let selected { options.subset = EntrySubset(selected: selected, sources: sources ?? archive.linkSources(of: selected)) }
        let root = directory.path(name)
        let summary = try await archive.extract(to: FilePath(root.path(percentEncoded: false)), options: options)
        return try (summary.failures, readTree(root, including: parts))
    }

    static func write(_ files: [[UInt8]], solid: Bool = false, named name: String, in directory: TemporaryDirectory) throws -> RarArchive {
        let url = directory.path(name)
        try Data(Build.archive(files, solid: solid)).write(to: url)
        return try RarArchive(path: FilePath(url.path(percentEncoded: false)))
    }

    /// Samples, solid and not (small, no password, extracted without failures): the last file, the first, every third
    /// entry, each against the full extraction.
    @Test(.enabled(if: Samples.isAvailable, "the samples: run Tools/test-data fetch rar-samples"))
    func samplesSubsetsAreTheFullTreeRestricted() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarSubset")
        defer { directory.remove() }
        var solid = 0, plain = 0
        for name in Samples.listedSingles {
            guard solid < 6 || plain < 4 else { break }
            let path = Samples.path(name)
            guard let size = try? FileManager.default.attributesOfItem(atPath: path.string)[.size] as? Int, size < 1 << 20 else { continue }
            let archive = try RarArchive(path: path)
            defer { archive.close() }
            let entries = Array(archive.entries)
            let files = entries.filter { $0.kind == .file }.map(\.index)
            guard !archive.needsPassword, files.count >= 3, archive.isSolid ? solid < 6 : plain < 4 else { continue }
            let label = name.replacingOccurrences(of: "/", with: "_")
            let whole = try await Self.extract(archive, nil, into: directory, name: "\(label)-full")
            guard whole.failures.isEmpty else { continue }
            if archive.isSolid { solid += 1 } else { plain += 1 }
            for (number, subset) in [[files.last!], [files[0]], entries.indices.filter { $0 % 3 == 1 }].enumerated() {
                let made = try await Self.extract(archive, subset, into: directory, name: "\(label)-\(number)")
                #expect(made.failures.isEmpty, "\(name) \(subset): \(made.failures)")
                let differences = subsetDifferences(made.tree, full: whole.tree, selected: Self.paths(archive, subset))
                #expect(differences.isEmpty, "\(name) \(subset): \(differences.prefix(10).joined(separator: "\n"))")
            }
        }
        #expect(solid > 0 && plain > 0, "\(solid) solid and \(plain) other samples")
    }

    /// A solid stream: a small file, a 32 MiB one, and a byte at its very end. The first file alone decodes a fraction
    /// of the stream; the last alone, all of it; a copy of the second file (unselected) decodes up to it and is made
    /// from its hidden source. With a pool of two chunks, the unselected files' chunks must go back as they're decoded.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [false, true])
    func solidStreamStopsAtTheLastNeededFile(smallPool: Bool) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarSubset")
        defer { directory.remove() }
        let (first, firstSize) = Build.zeros(repeats: 0)
        let large = 4097 * 8192
        let files = [
            Build.fileHeader("f0", size: UInt64(firstSize), method: 3, crc: Build.zeroCRC(firstSize), data: first, mtime: 1_000_000),
            Build.fileHeader("f1", size: 4097, method: 3, solid: true, crc: Build.zeroCRC(4097), data: Build.repeatsContinuing(1), mtime: 1_000_001),
            Build.fileHeader("d/f2", size: UInt64(large), method: 3, solid: true, crc: Build.zeroCRC(large), data: Build.repeatsContinuing(8192), mtime: 1_000_002),
            Build.fileHeader("d/e/f3", size: 1, method: 3, solid: true, crc: Build.zeroCRC(1), data: Build.oneZeroContinuing(), mtime: 1_000_003),
            CopyTests.reference("c", kind: 5, to: "f1"),
        ]
        let archive = try Self.write(files, solid: true, named: "solid.rar", in: directory)
        defer { archive.close() }
        let probe = ExtractionProbe()
        let whole = try await Self.extract(archive, nil, into: directory, name: "full", probe: probe)
        #expect(whole.failures.isEmpty)
        #expect(probe.decodedBytes >= firstSize + 4097 + large + 1)
        for (selected, decodedAtMost) in [([0], 12 << 20), ([3], Int.max), ([4], 12 << 20), ([1, 3], Int.max), ([Int](), 0)] {
            let probe = ExtractionProbe()
            let made = try await Self.extract(archive, selected, into: directory, name: "subset-\(selected)-\(smallPool)", probe: probe, smallPool: smallPool)
            #expect(made.failures.isEmpty, "\(selected): \(made.failures)")
            #expect(probe.decodedBytes <= decodedAtMost, "\(selected): \(probe.decodedBytes) bytes decoded")
            let differences = subsetDifferences(made.tree, full: whole.tree, selected: Self.paths(archive, selected))
            #expect(differences.isEmpty, "\(selected): \(differences.prefix(10).joined(separator: "\n"))")
        }
        #expect(archive.linkSources(of: [4]) == [1])
        #expect(archive.linkSources(of: [1, 4]).isEmpty)
    }

    /// Copies and hard links whose targets aren't selected: made from hidden sources (the copy with its own metadata,
    /// the link a file of one name, its source gone); with the target selected, by path as usual; without the source
    /// in the subset, the copy fails as unrar fails a reference to what it didn't extract.
    @Test func linksAndCopiesFromUnselectedSources() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarSubset")
        defer { directory.remove() }
        let files = [
            CopyTests.file("a", 0x31), CopyTests.file("d/b", 0x32), CopyTests.reference("c", kind: 5, to: "a"),
            CopyTests.reference("e/l", kind: 4, to: "d/b"), CopyTests.reference("cc", kind: 5, to: "c"),
        ]
        let archive = try Self.write(files, named: "links.rar", in: directory)
        defer { archive.close() }
        let whole = try await Self.extract(archive, nil, into: directory, name: "full")
        #expect(whole.failures.isEmpty)
        #expect(archive.linkSources(of: [2, 3]) == [0, 1])
        #expect(archive.linkSources(of: [4]) == [0])
        #expect(archive.linkSources(of: [0, 2]).isEmpty)
        for selected in [[2, 3], [3], [4], [0, 2], [2, 4], [1, 3]] {
            let made = try await Self.extract(archive, selected, into: directory, name: "subset-\(selected)")
            #expect(made.failures.isEmpty, "\(selected): \(made.failures)")
            let differences = subsetDifferences(made.tree, full: whole.tree, selected: Self.paths(archive, selected))
            #expect(differences.isEmpty, "\(selected): \(differences.prefix(10).joined(separator: "\n"))")
        }
        let missing = try await Self.extract(archive, [2], into: directory, name: "no-source", sources: [])
        #expect(missing.failures.map(\.entry.index) == [2])
        #expect(missing.tree.isEmpty)
    }

    /// An encrypted file without a password fails the full extraction, and nothing when it isn't selected: it isn't
    /// checked.
    @Test func unselectedEncryptedFileIsNotChecked() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarSubset")
        defer { directory.remove() }
        // RAR5's encryption record: version 0, no check value, 2^15 rounds, a salt and an IV.
        let encryption = Build.extraRecord(1, Build.vint(0) + Build.vint(0) + [15] + [UInt8](repeating: 0x11, count: 16) + [UInt8](repeating: 0x22, count: 16))
        let files = [
            CopyTests.file("a", 0x31),
            Build.fileHeader("secret", size: 16, extra: encryption, data: [UInt8](repeating: 0x5A, count: 16)),
            CopyTests.file("z/b", 0x32),
        ]
        let archive = try Self.write(files, named: "encrypted.rar", in: directory)
        defer { archive.close() }
        let whole = try await Self.extract(archive, nil, into: directory, name: "full")
        #expect(whole.failures.map(\.entry.index) == [1])
        let made = try await Self.extract(archive, [0, 2], into: directory, name: "subset")
        #expect(made.failures.isEmpty)
        let differences = subsetDifferences(made.tree, full: whole.tree, selected: ["a", "z/b"])
        #expect(differences.isEmpty, "\(differences)")
    }

    /// Chains of copies and hard links whose named entry isn't selected but whose file (or a link on the way) is: each
    /// selected link and copy as the full extraction made it. A hard link through unselected hard links to a selected
    /// file links it; a hard link to an unselected copy shares the copy's metadata (made hidden), not its file's; a
    /// hard link to an unselected symbolic link is a symbolic link of its target. (The review's probes.)
    @Test(arguments: ["copies", "links", "link to copy", "link to symbolic link"])
    func chainsThroughUnselectedEntries(shape: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarSubset")
        defer { directory.remove() }
        let files: [[UInt8]] = switch shape {
        case "copies": [CopyTests.file("a", 0x31), CopyTests.reference("c", kind: 5, to: "a"), CopyTests.reference("cc", kind: 5, to: "c")]
        case "links": [CopyTests.file("a", 0x31), CopyTests.reference("l1", kind: 4, to: "a"), CopyTests.reference("l2", kind: 4, to: "l1")]
        case "link to copy": [
                CopyTests.file("a", 0x31, attributes: 0o100600), CopyTests.reference("c", kind: 5, to: "a", attributes: 0o100640),
                CopyTests.reference("h", kind: 4, to: "c"),
            ]
        default: [
                CopyTests.file("a", 0x31), Build.fileHeader("s", size: 0, extra: Build.redirection(kind: 1, target: "a"), data: nil, mtime: 1_500_000),
                CopyTests.reference("h", kind: 4, to: "s"),
            ]
        }
        let archive = try Self.write(files, named: "chain.rar", in: directory)
        defer { archive.close() }
        let whole = try await Self.extract(archive, nil, into: directory, name: "full")
        #expect(whole.failures.isEmpty, "\(whole.failures)")
        for selected in [[0, 2], [2], [1, 2]] {
            let made = try await Self.extract(archive, selected, into: directory, name: "subset-\(selected)")
            #expect(made.failures.isEmpty, "\(shape) \(selected): \(made.failures)")
            let differences = subsetDifferences(made.tree, full: whole.tree, selected: Self.paths(archive, selected))
            #expect(differences.isEmpty, "\(shape) \(selected): \(differences.prefix(10).joined(separator: "\n"))")
        }
        let expected: [Int] = switch shape {
        case "copies", "links": []
        case "link to copy": [1]
        default: []
        }
        #expect(archive.linkSources(of: [0, 2]) == expected, "\(shape)")
    }

    /// Two files at one path: a link and a copy each take the entry before them there, though neither is selected.
    @Test func targetsAtARepeatedPath() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarSubset")
        defer { directory.remove() }
        let archive = try Self.write([
            CopyTests.file("a", 0x31), CopyTests.reference("l", kind: 4, to: "a"), CopyTests.file("a", 0x32),
            CopyTests.reference("cp", kind: 5, to: "a"),
        ], named: "repeated.rar", in: directory)
        defer { archive.close() }
        let whole = try await Self.extract(archive, nil, into: directory, name: "full")
        for selected in [[1], [3], [1, 3]] {
            let made = try await Self.extract(archive, selected, into: directory, name: "subset-\(selected)")
            #expect(made.failures.isEmpty, "\(selected): \(made.failures)")
            let differences = subsetDifferences(made.tree, full: whole.tree, selected: Self.paths(archive, selected))
            #expect(differences.isEmpty, "\(selected): \(differences)")
        }
    }

    /// A source that fails (a checksum mismatch when written, encryption without a password when planned) fails the
    /// selected entries that need it, with the source's error (its archived name): no unselected entry is listed, and
    /// no message shows a hidden name.
    @Test func sourceFailuresAreTheSelectedEntries() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarSubset")
        defer { directory.remove() }
        let badChecksum = try Self.write([
            Build.fileHeader("a", size: 1, crc: 0xDEAD_BEEF, data: [0x31], mtime: 1_000_000),
            CopyTests.reference("c", kind: 5, to: "a"), CopyTests.reference("h", kind: 4, to: "a"),
        ], named: "bad.rar", in: directory)
        defer { badChecksum.close() }
        let whole = try await Self.extract(badChecksum, nil, into: directory, name: "bad-full")
        let sourceError = try #require(whole.failures.first { $0.entry.index == 0 }?.error)
        for selected in [[1], [2], [1, 2]] {
            let made = try await Self.extract(badChecksum, selected, into: directory, name: "bad-\(selected)")
            #expect(made.failures.map(\.entry.index) == selected, "\(selected): \(made.failures)")
            #expect(made.failures.allSatisfy { $0.error == sourceError }, "\(selected): \(made.failures)")
            #expect(made.failures.allSatisfy { !"\($0)".contains("probe") }, "\(selected): \(made.failures)")
            #expect(made.tree.isEmpty, "\(selected): \(made.tree.keys.sorted())")
        }
        let encryption = Build.extraRecord(1, Build.vint(0) + Build.vint(0) + [15] + [UInt8](repeating: 0x11, count: 16) + [UInt8](repeating: 0x22, count: 16))
        let encrypted = try Self.write([
            Build.fileHeader("secret", size: 16, extra: encryption, data: [UInt8](repeating: 0x5A, count: 16)),
            CopyTests.reference("c", kind: 5, to: "secret"),
        ], named: "encrypted-source.rar", in: directory)
        defer { encrypted.close() }
        let wholeEncrypted = try await Self.extract(encrypted, nil, into: directory, name: "encrypted-full")
        let encryptedError = try #require(wholeEncrypted.failures.first { $0.entry.index == 0 }?.error)
        let made = try await Self.extract(encrypted, [1], into: directory, name: "encrypted-subset")
        #expect(made.failures.map(\.entry.index) == [1] && made.failures.allSatisfy { $0.error == encryptedError }, "\(made.failures)")
    }

    /// Hidden sources aren't counted in the report (only what the caller sees is), and the progress ends at its
    /// totals: a source that isn't a file or copy is neither counted nor expected.
    @Test func hiddenSourcesAreNotCounted() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarSubset")
        defer { directory.remove() }
        let files = [CopyTests.file("a", 0x31), CopyTests.file("d/b", 0x32), CopyTests.reference("c", kind: 5, to: "a"), CopyTests.reference("e/l", kind: 4, to: "d/b")]
        let archive = try Self.write(files, named: "report.rar", in: directory)
        defer { archive.close() }
        for (selected, sources, files, links) in [([2], [0], 1, 0), ([3], [1], 0, 1), ([2, 3], [0, 1], 1, 1), ([0], [3], 1, 0)] {
            var options = RarExtractionOptions()
            let progress = ExtractionProgress()
            options.disk.progress = progress
            options.subset = EntrySubset(selected: selected, sources: sources)
            let summary = try await archive.extract(to: FilePath(directory.path("report-\(selected)").path(percentEncoded: false)), options: options)
            #expect(summary.failures.isEmpty)
            #expect(summary.report.files == files && summary.report.hardLinks == links, "\(selected): \(summary.report.files) \(summary.report.hardLinks)")
            #expect(summary.report.fileBytes == (selected.contains(0) ? 1 : 0), "\(selected): \(summary.report.fileBytes)")
            #expect(progress.entries == progress.expectedEntries && progress.bytes == progress.expectedBytes, "\(selected): \(progress.entries)/\(progress.expectedEntries) \(progress.bytes)/\(progress.expectedBytes)")
        }
    }

    /// A solid stream's head of unknown size is refused as the full extraction refuses it, though a subset's cut
    /// leaves it alone in its stream.
    @Test func unknownSizeInASolidStreamIsRefusedAsInTheFullExtraction() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarSubset")
        defer { directory.remove() }
        let (first, size) = Build.zeros(repeats: 0)
        let archive = try Self.write([
            Build.fileHeader("f0", size: nil, method: 3, crc: Build.zeroCRC(size), data: first, mtime: 1_000_000),
            Build.fileHeader("f1", size: 1, method: 3, solid: true, crc: Build.zeroCRC(1), data: Build.oneZeroContinuing(), mtime: 1_000_001),
        ], solid: true, named: "unknown.rar", in: directory)
        defer { archive.close() }
        let whole = try await Self.extract(archive, nil, into: directory, name: "full")
        let refused = try #require(whole.failures.first { $0.entry.index == 0 }?.error)
        let made = try await Self.extract(archive, [0], into: directory, name: "subset")
        #expect(made.failures.map(\.entry.index) == [0] && made.failures.first?.error == refused, "\(made.failures)")
    }
}
