import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// The tree the shortfall tests extract, under `data/`: what a volume without hard links, FIFOs, compression, or most
/// flags (exFAT, FAT) can't hold as it is.
///
/// - `plain`, with `UF_NODUMP` (refused on exFAT and FAT);
/// - `linked`, mode 0640, a time, and an extended attribute (finished in the deferred pass), with two more names,
///   `second` and `sub/third`;
/// - `locked`, `UF_IMMUTABLE` (a locking flag: finished in the deferred pass), with another name, `locked-link`;
/// - `compressed`, stored APFS-compressed where the volume can;
/// - `sym`, a symbolic link to `plain`; `fifo`, a FIFO.
enum ShortfallTree {
    static let files: [[UInt8]] = [
        testBytes(3_000, seed: 31, compressible: false), testBytes(5_000, seed: 32, compressible: false),
        testBytes(100, seed: 33, compressible: false), testBytes(100_000, seed: 34, compressible: true),
    ]
    static let quarantine = Array("0083;673e3000;Safari;".utf8)
    static let time = Timestamp(seconds: 1_500_000_000)
    static let attribute: [UInt8] = [1, 2, 3]
    /// The names of `linked`'s file and `locked`'s.
    static let linkedNames = ["data/linked", "data/second", "data/sub/third"]
    static let lockedNames = ["data/locked", "data/locked-link"]

    static func plan(_ planner: inout Planner<ArraySource>) async throws(DiskError) {
        _ = try await planFile(&planner, "data/plain", index: 0, size: files[0].count, metadata: EntryMetadata(flags: FileFlags.noDump.rawValue))
        let linked = try await planFile(
            &planner, "data/linked", index: 1, size: files[1].count, metadata: EntryMetadata(mode: 0o640, times: EntryTimes(modification: time)),
            attachments: true, hardLinked: true
        )
        var blob = ExtendedAttributeBlob()
        blob.append(name: "com.example.shortfall", value: attribute.span.bytes)
        try planner.addExtendedAttributes(blob.bytes.span.bytes, to: linked)
        let locked = try await planFile(
            &planner, "data/locked", index: 2, size: files[2].count, metadata: EntryMetadata(flags: FileFlags.immutable.rawValue), hardLinked: true
        )
        _ = try await planFile(&planner, "data/compressed", index: 3, size: files[3].count, storage: .compressed(.appleArchive))
        try withPath("data/second") { path throws(DiskError) in try planner.hardLink(path, to: linked) }
        try withPath("data/sub/third") { path throws(DiskError) in try planner.hardLink(path, to: linked) }
        try withPath("data/locked-link") { path throws(DiskError) in try planner.hardLink(path, to: locked) }
        try withPath("data/sym") { path throws(DiskError) in try planner.symbolicLink(path, target: Array("plain".utf8).span.bytes) }
        try withPath("data/fifo") { path throws(DiskError) in try planner.specialFile(path, .fifo) }
    }

    /// Extracts the tree into `destination`, quarantined, every failure collected.
    static func extract(into destination: Destination) async throws -> ExtractionReport<DecodingFailure> {
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        return try await Extraction.run(into: destination, source: ArraySource(files), settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            try await plan(&planner)
        }
    }

    static var options: DestinationOptions {
        var options = DestinationOptions()
        options.quarantine = Quarantine(value: quarantine)
        return options
    }

    /// The tree under `root`, without AppleDouble `._` files.
    static func read(_ root: URL) throws -> [String: TreeItem] {
        try readTree(root, including: [.contents, .flags, .attributes, .hardLinks]).filter { !($0.key.split(separator: "/").last ?? "").hasPrefix("._") }
    }

    /// Checks every name's contents, the copies' metadata (each name of a copied file has its data, attribute,
    /// quarantine, and locking flag), and which names share a file.
    static func checkNames(_ tree: [String: TreeItem], copied: Bool) {
        for name in linkedNames {
            #expect(tree[name]?.contents == files[1], "\(name)")
            #expect(tree[name]?.attributes?["com.example.shortfall"] == attribute, "\(name)")
            #expect(tree[name]?.attributes?["com.apple.quarantine"] == quarantine, "\(name)")
            #expect(tree[name]?.hardLinks == (copied ? [name] : linkedNames.sorted()), "\(name)")
        }
        for name in lockedNames {
            #expect(tree[name]?.contents == files[2], "\(name)")
            #expect((tree[name]?.flags ?? 0) & FileFlags.immutable.rawValue != 0, "\(name)")
            #expect(tree[name]?.hardLinks == (copied ? [name] : lockedNames.sorted()), "\(name)")
        }
        #expect(tree["data/plain"]?.contents == files[0])
        #expect(tree["data/compressed"]?.contents == files[3])
    }

    /// Unlocks the locked names, so the directory can be removed.
    static func unlock(_ root: URL) {
        for name in lockedNames {
            try? FileFlags.set([], onItemAt: root.appending(path: name).path(percentEncoded: false))
        }
    }
}

#if DEBUG
/// What a volume refuses, injected (`SyscallFaults`) on the test's own volume: the paths exFAT and FAT take, in the
/// fast set.
@Suite(.diskLifetimes, .needs(.extendedAttributes, .fileFlags)) struct VolumeShortfallTests {
    /// A hard link the volume refuses (`ENOTSUP`, `EOPNOTSUPP`: exFAT, FAT; `EMLINK`: the file's last name) becomes a
    /// copy, made after the deferred pass: with the file's data, extended attribute, quarantine, mode, time, and
    /// locking flag, each copy counted.
    @Test(arguments: [ENOTSUP, EOPNOTSUPP, EMLINK])
    func refusedHardLinksBecomeCopies(_ code: Int32) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.path("out")
        let faults = SyscallFaults(failing: [.linkat: code])
        let (report, shortfalls) = try await faults.run { () async throws -> (ExtractionReport<DecodingFailure>, VolumeShortfalls) in
            let destination = try Destination(FilePath(out.path(percentEncoded: false)), options: ShortfallTree.options)
            defer { destination.close() }
            return try await (ShortfallTree.extract(into: destination), destination.shortfalls)
        }
        defer { ShortfallTree.unlock(out) }
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(report.hardLinks == 3)
        #expect(report.shortfalls == VolumeShortfalls(copiedHardLinks: 3) && shortfalls == report.shortfalls, "\(report.shortfalls)")
        let tree = try ShortfallTree.read(out)
        ShortfallTree.checkNames(tree, copied: true)
        for name in ShortfallTree.linkedNames {
            let info = try #require(stat(out.appending(path: name)))
            #expect(info.st_mode & 0o7777 == 0o640 && info.modificationTimespec.tv_sec == 1_500_000_000, "\(name)")
        }
        #expect(faults.doubleCloses.isEmpty && faults.leftOpen.isEmpty)
    }

    /// Other `link` failures aren't the volume's limits: a locked file (`EPERM`, on every volume) or another volume
    /// (`EXDEV`) fails the link, as before; nothing is copied.
    @Test(arguments: [EPERM, EXDEV, EIO])
    func otherLinkFailuresStillFail(_ code: Int32) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.path("out")
        let faults = SyscallFaults(failing: [.linkat: code])
        let report = try await faults.run { () async throws -> ExtractionReport<DecodingFailure> in
            let destination = try Destination(FilePath(out.path(percentEncoded: false)), options: ShortfallTree.options)
            defer { destination.close() }
            return try await ShortfallTree.extract(into: destination)
        }
        defer { ShortfallTree.unlock(out) }
        #expect(report.failures.count == 3 && report.hardLinks == 0 && report.shortfalls.isEmpty, "\(report.failures)")
        #expect(report.failures.allSatisfy { $0.error == .disk(.system("link", path: $0.path, Errno(rawValue: code))) }, "\(report.failures)")
        #expect(!FileManager.default.fileExists(atPath: out.appending(path: "data/second").path(percentEncoded: false)))
    }

    /// A copy that fails (a full volume) is removed, and the link fails: no partial file under the link's name.
    @Test func aFailedCopyLeavesNothing() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.path("out")
        let faults = SyscallFaults(failing: [.linkat: ENOTSUP, .fcopyfile: ENOSPC])
        let report = try await faults.run { () async throws -> ExtractionReport<DecodingFailure> in
            let destination = try Destination(FilePath(out.path(percentEncoded: false)), options: ShortfallTree.options)
            defer { destination.close() }
            return try await ShortfallTree.extract(into: destination)
        }
        defer { ShortfallTree.unlock(out) }
        #expect(report.failures.count == 3 && report.hardLinks == 0 && report.shortfalls.isEmpty, "\(report.failures)")
        #expect(report.failures.allSatisfy { $0.error == .disk(.system("copyfile", path: $0.path, Errno(rawValue: ENOSPC))) }, "\(report.failures)")
        for name in ["data/second", "data/sub/third", "data/locked-link"] {
            #expect(!FileManager.default.fileExists(atPath: out.appending(path: name).path(percentEncoded: false)), "\(name)")
        }
        #expect(try readItem(at: out.appending(path: "data/linked")).contents == ShortfallTree.files[1])
        #expect(faults.doubleCloses.isEmpty && faults.leftOpen.isEmpty)
    }

    /// A symbolic link or FIFO the volume can't hold (`ENOTSUP`, `EOPNOTSUPP`: FAT's FIFOs) is counted and skipped; the
    /// rest is extracted. Any other error fails the item.
    @Test(arguments: [ENOTSUP, EOPNOTSUPP, EIO])
    func linksAndFIFOsTheVolumeRefusesAreCounted(_ code: Int32) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.path("out")
        let faults = SyscallFaults(failing: [.symlinkat: code, .mkfifoat: code])
        let report = try await faults.run { () async throws -> ExtractionReport<DecodingFailure> in
            let destination = try Destination(FilePath(out.path(percentEncoded: false)), options: ShortfallTree.options)
            defer { destination.close() }
            return try await ShortfallTree.extract(into: destination)
        }
        defer { ShortfallTree.unlock(out) }
        #expect(report.symbolicLinks == 0 && report.specialFiles == 0 && report.hardLinks == 3)
        if code == EIO {
            #expect(report.failures.count == 2 && report.shortfalls.isEmpty, "\(report.failures)")
        } else {
            #expect(report.failures.isEmpty, "\(report.failures)")
            #expect(report.shortfalls == VolumeShortfalls(unsupportedItems: 2), "\(report.shortfalls)")
        }
        let tree = try ShortfallTree.read(out)
        #expect(tree["data/sym"] == nil && tree["data/fifo"] == nil)
        ShortfallTree.checkNames(tree, copied: false)
    }
}
#endif

/// The tree extracted onto real volumes (`hdiutil` images): exFAT and FAT32 (no hard links, FIFOs, compression, or most
/// flags), HFS+, and case-sensitive APFS (all of it). Into a staging directory, published as Archive Utility publishes
/// (one top-level item unwrapped, which on exFAT and FAT means seeing past its AppleDouble `._` file).
enum VolumeMatrix {
    static func extract(onto fileSystem: TestVolume.FileSystem) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let volume = try TestVolume(fileSystem, in: directory.url)
        defer { volume.remove() }
        let staging = try Destination.staging(for: FilePath(volume.path("Archive").path(percentEncoded: false)), options: ShortfallTree.options)
        let report: ExtractionReport<DecodingFailure>, published: FilePath
        do {
            report = try await ShortfallTree.extract(into: staging)
            published = try staging.publishUnwrapped(as: FilePath(volume.path("Archive").path(percentEncoded: false)))
        } catch {
            staging.discard()
            throw error
        }
        #expect(published == FilePath(volume.path("data").path(percentEncoded: false)), "\(fileSystem): \(published)")
        #expect(report.failures.isEmpty, "\(fileSystem): \(report.failures)")
        let tree = try ShortfallTree.read(volume.url)
        ShortfallTree.checkNames(tree, copied: !fileSystem.hasHardLinks)
        #expect(tree["data/sym"]?.linkTarget == "plain", "\(fileSystem)")
        let plainFlags = tree["data/plain"]?.flags ?? 0
        let compressedType = decmpfsType(volume.path("data/compressed"))
        if fileSystem.hasHardLinks {
            #expect(report.shortfalls.isEmpty, "\(fileSystem): \(report.shortfalls)")
            #expect(plainFlags & FileFlags.noDump.rawValue != 0 && compressedType == 14, "\(fileSystem)")
            #expect(tree["data/fifo"]?.kind == .fifo, "\(fileSystem)")
        } else {
            // Three copies, the FIFO not made, `plain` without `UF_NODUMP`, `compressed` written plain.
            #expect(report.shortfalls == VolumeShortfalls(copiedHardLinks: 3, unsupportedItems: 1, itemsWithoutFlags: 1), "\(fileSystem): \(report.shortfalls)")
            #expect(plainFlags & FileFlags.noDump.rawValue == 0 && compressedType == nil, "\(fileSystem)")
            #expect(tree["data/fifo"] == nil, "\(fileSystem)")
        }
    }
}

@Suite(.diskLifetimes, .needs(.diskImages)) struct VolumeMatrixTests {
    /// exFAT, the volume a USB drive most likely has (about 2 s for the image).
    @Test(.timeLimit(.minutes(1))) func extractsOntoExFAT() async throws {
        try await VolumeMatrix.extract(onto: .exFAT)
    }
}

@Suite(.bulk, .diskLifetimes, .needs(.diskImages)) struct VolumeMatrixBulkTests {
    @Test(.timeLimit(.minutes(1)), arguments: TestVolume.FileSystem.allCases)
    func extractsOnto(_ fileSystem: TestVolume.FileSystem) async throws {
        try await VolumeMatrix.extract(onto: fileSystem)
    }
}
