import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import Testing

// Full and read-only volumes through the archive layer, every format (Writeups/Leftovers-Plan-2026-11-27.md, Tests: "A
// full volume, bulk", "Read-only, bulk"; what the reference tools do: `~/Scratch/step7-measure.noindex/REPORT.md`,
// questions 2 and 3).

/// Archives of one tree in every format a test can make here: a folder `Fill` of files (the archives) or one file
/// `fill.bin` (the single compressed file, the Mac encoding), each file a repeating 4 KiB pattern, so the compressed
/// archives fit on a volume their expansion fills.
enum VolumeFixtures {
    enum Format: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case zip, aar, aea, tar, tarGz = "tar.gz", cpio, sevenZip = "7z", gz, uu

        var testDescription: String { rawValue }

        /// The formats this machine can write: those whose ``writer`` it has (7z only with `7zz`, `.aar` and `.aea`
        /// only with Apple's `aa`). (No `.xip`: its writer is NativeAEA's test target's `makeXIP`, which another
        /// package's tests can't use.)
        static var available: [Format] { allCases.filter { $0.writer != nil } }

        /// The tool that writes the format: the system's own (`/usr/bin`), 7-Zip's `7zz` wherever it's installed;
        /// `nil` where there's none. The tar formats take bsdtar's options (macOS's `tar` is a link to `bsdtar`;
        /// GNU tar's are different).
        var writer: String? {
            switch self {
            case .zip: ExternalTool.systemTool("zip")
            case .aar: ExternalTool.systemTool("aa")
            case .aea: ExternalTool.systemTool("aa") == nil ? nil : ExternalTool.systemTool("aea")
            case .tar, .tarGz, .cpio: ExternalTool.systemTool("bsdtar")
            case .sevenZip: CollisionFormat.sevenZipTool
            case .gz: ExternalTool.systemTool("gzip")
            case .uu: ExternalTool.systemTool("uuencode")
            }
        }

        /// One file rather than a folder.
        var isSingleFile: Bool { self == .gz || self == .uu }

        var fileName: String {
            switch self {
            case .gz: "fill.bin.gz"
            case .uu: "fill.uu"
            default: "fill.\(rawValue)"
            }
        }

        /// What the expansion publishes beside the archive: the folder, or the file named as Archive Utility names it
        /// (a compressed file less its extension; uuencode the input's name less its extension).
        var published: String {
            switch self {
            case .gz: "fill.bin"
            case .uu: "fill"
            default: "Fill"
            }
        }
    }

    /// The `.aea`'s symmetric key (profile 1), in hex.
    static let key = String(repeating: "5a", count: 32)

    /// What the archives hold: `Fill/fN` for the folder, `fill.bin` (everything, concatenated) for one file.
    struct Contents {
        var files: [String: [UInt8]]
        var single: [UInt8]

        init(files count: Int, size: Int) {
            var files: [String: [UInt8]] = [:]
            var single: [UInt8] = []
            for index in 0..<count {
                let bytes = SampleBytes.periodic(size, period: 4_096, seed: UInt64(index + 1))
                files["Fill/f\(index)"] = bytes
                single += bytes
            }
            self.files = files
            self.single = single
        }

        var byteCount: Int { single.count }
    }

    /// Writes `contents` to `source` (made: `tree/Fill/…` and `fill.bin`), then the archive of `format` into
    /// `directory`.
    static func make(_ format: Format, _ contents: Contents, source: URL, in directory: URL) throws -> FilePath {
        let tree = source.appending(path: "tree")
        if !FileManager.default.fileExists(atPath: source.appending(path: "fill.bin").path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: tree.appending(path: "Fill"), withIntermediateDirectories: true)
            for (path, bytes) in contents.files {
                try Data(bytes).write(to: tree.appending(path: path))
            }
            try Data(contents.single).write(to: source.appending(path: "fill.bin"))
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let archive = directory.appending(path: format.fileName).path(percentEncoded: false)
        let writer = try #require(format.writer, "no writer of \(format.rawValue) here")
        switch format {
        case .zip:
            try ExternalTool.run(writer, ["-q", "-r", "-X", archive, "Fill"], in: tree)
        case .aar:
            try ExternalTool.run(writer, ["archive", "-d", tree.path(percentEncoded: false), "-o", archive, "-exclude-field", "xat"])
        case .aea:
            let plain = archive + ".aar"
            try ExternalTool.run(#require(ExternalTool.systemTool("aa")), [
                "archive", "-d", tree.path(percentEncoded: false), "-o", plain, "-exclude-field", "xat",
            ])
            try ExternalTool.run(writer, ["encrypt", "-profile", "1", "-key-value", "hex:\(key)", "-i", plain, "-o", archive])
            try FileManager.default.removeItem(atPath: plain)
        case .tar, .tarGz, .cpio:
            var arguments = ["-c", "--no-mac-metadata", "-f", archive]
            arguments += format == .cpio ? ["--format", "odc"] : ["--format", "ustar"]
            if format == .tarGz { arguments.append("-z") }
            try ExternalTool.run(writer, arguments + ["Fill"], in: tree)
        case .sevenZip:
            try ExternalTool.run(writer, ["a", "-bd", archive, "Fill"], in: tree)
        case .gz:
            try Data(ExternalTool.output(writer, ["-c", "-n", "fill.bin"], in: source)).write(to: URL(filePath: archive))
        case .uu:
            try ExternalTool.run(writer, ["-o", archive, "fill.bin", "fill.bin"], in: source)
        }
        return FilePath(archive)
    }

    static func credentials(_ format: Format) -> ArchiveCredentials {
        format == .aea ? ArchiveCredentials(values: [.key: key]) : ArchiveCredentials()
    }

    /// Paths of this process's open descriptors under any of `prefixes` (`/dev/fd`, DiskTestSupport's
    /// `path(ofDescriptor:)`): other tests' files don't count, so tests running alongside don't change it.
    static func openDescriptors(under prefixes: [String]) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd") else { return [] }
        var paths: [String] = []
        for name in names {
            guard let descriptor = Int32(name), let path = path(ofDescriptor: descriptor) else { continue }
            if prefixes.contains(where: { path.hasPrefix($0) }) { paths.append(path) }
        }
        return paths
    }

    /// Writes a file of `count` bytes at `path`: a ballast taking a volume's room. If the volume fills first (its own
    /// overhead makes the free count an estimate), the file is cut to leave `leaving` bytes free.
    static func fill(_ path: FilePath, upTo count: Int, leaving: Int) throws {
        let descriptor = try FileDescriptor.open(path, .writeOnly, options: [.create, .exclusiveCreate], permissions: .ownerReadWrite)
        defer { try? descriptor.close() }
        let chunk = [UInt8](repeating: 0xA5, count: 65_536)
        var written = 0
        while written < count {
            do {
                written += try chunk.prefix(count - written).withUnsafeBytes { try descriptor.write($0) }
            } catch Errno.noSpace, Errno.invalidArgument {
                // Full (exFAT says `EINVAL`).
                try descriptor.resize(to: Int64(max(0, written - leaving)))
                return
            }
        }
    }

    /// The volume's free bytes, as `statfs` counts them.
    static func freeBytes(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: url.path(percentEncoded: false))
        return (attributes[.systemFreeSize] as? NSNumber)?.intValue ?? 0
    }

    /// The names in `folder`, hidden ones (a staging directory) included; `._` files left out (exFAT's).
    static func names(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).filter { !$0.hasPrefix("._") }.sorted()
    }

    /// Every file under `root` (`._` files left out), by relative path, with its bytes.
    static func files(under root: URL) throws -> [String: [UInt8]] {
        var result: [String: [UInt8]] = [:]
        for relative in try treePaths(under: root) where !relative.split(separator: "/").contains(where: { $0.hasPrefix("._") }) {
            let item = try readItem(at: root.appending(path: relative))
            if item.kind == .file { result[relative] = item.contents }
        }
        return result
    }
}

/// Filling a volume mid-expansion, beside the archive and with `-d`: the failure says the volume is full, nothing is
/// left beside the archive (the staging directory is removed), `-d` leaves only whole files (the reference tools leave
/// what they wrote, partial files included: the measurement's question 2), no descriptor stays open, and once room is
/// made the same expansion succeeds.
enum FullVolume {
    enum Mode: String, CaseIterable, Sendable {
        case beside
        case directory = "-d"
    }

    /// Every format and mode on the volume at `volume`, one after another (each needs the whole volume): the archives'
    /// contents a quarter of the free space, a ballast file leaving half of that free.
    static func run(on volume: URL, named name: String, formats: [VolumeFixtures.Format], scratch: URL) async throws {
        let free = try VolumeFixtures.freeBytes(volume)
        let files = 4
        let size = max(4_096, free / 4 / files / 4_096 * 4_096)
        let contents = VolumeFixtures.Contents(files: files, size: size)
        for format in formats {
            let archive = try VolumeFixtures.make(format, contents, source: scratch.appending(path: "source"), in: scratch.appending(path: "archives"))
            for mode in Mode.allCases {
                let row = "\(format.rawValue) \(mode.rawValue) on \(name)"
                do {
                    try await check(row, format, mode, archive: archive, contents: contents, volume: volume)
                } catch {
                    Issue.record("\(row): \(error)")
                }
            }
        }
    }

    static func check(
        _ row: String, _ format: VolumeFixtures.Format, _ mode: Mode, archive source: FilePath, contents: VolumeFixtures.Contents, volume: URL
    ) async throws {
        let folder = volume.appending(path: "\(format.rawValue)-\(mode == .beside ? "beside" : "d")")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Beside: the archive on the volume. `-d`: where it was made (another volume), extracted into `out`.
        let archive: FilePath
        if mode == .beside {
            archive = FilePath(folder.path(percentEncoded: false)).appending(source.lastComponent!)
            try FileManager.default.copyItem(atPath: source.string, toPath: archive.string)
        } else {
            archive = source
        }
        let out = folder.appending(path: "out")
        // The ballast: what's free less half the contents.
        let ballast = folder.appending(path: "ballast")
        let room = try VolumeFixtures.freeBytes(volume) - contents.byteCount / 2
        try VolumeFixtures.fill(FilePath(ballast.path(percentEncoded: false)), upTo: room, leaving: contents.byteCount / 2)
        let before = try VolumeFixtures.names(in: folder)
        let watched = [volume.path(percentEncoded: false), archive.string]
        #expect(VolumeFixtures.openDescriptors(under: watched).isEmpty, "\(row): open before")

        let start = ContinuousClock.now
        let failure: ArchiveError?
        do {
            try await expand(format, mode, archive: archive, out: out)
            failure = nil
        } catch {
            failure = error
        }
        await ArchiveExpansion.waitForRemovals()
        let seconds = (ContinuousClock.now - start) / .seconds(1)
        #expect(seconds < 30, "\(row): \(seconds) s to fail")
        let free = try VolumeFixtures.freeBytes(volume)
        guard let failure else {
            Issue.record("\(row): expanded with \(contents.byteCount) bytes and \(room) of ballast (\(free) free after)")
            return
        }
        #expect(failure.isVolumeFull, "\(row): \(failure)")
        #expect(failure.message == "The volume is full.", "\(row)")
        #expect(VolumeFixtures.openDescriptors(under: watched).isEmpty, "\(row): open after")
        switch mode {
        case .beside:
            // Nothing beside the archive: no staging directory, nothing published.
            #expect(try VolumeFixtures.names(in: folder) == before, "\(row): left beside the archive")
        case .directory:
            // Only whole files: each one the archive's (a file decoded whole, or not at all).
            if FileManager.default.fileExists(atPath: out.path(percentEncoded: false)) {
                for (path, bytes) in try VolumeFixtures.files(under: out) {
                    let whole = contents.files[path] ?? contents.single
                    #expect(bytes == whole, "\(row): \(path) is partial: \(bytes.count) of \(whole.count) bytes")
                }
            }
        }

        // Room made (the ballast, and what `-d` left, as a user would remove it): the same expansion succeeds.
        try FileManager.default.removeItem(at: ballast)
        if mode == .directory, FileManager.default.fileExists(atPath: out.path(percentEncoded: false)) { try FileManager.default.removeItem(at: out) }
        let freed = try VolumeFixtures.freeBytes(volume)
        do throws(ArchiveError) {
            try await expand(format, mode, archive: archive, out: out)
        } catch {
            let left = try VolumeFixtures.freeBytes(volume)
            Issue.record("\(row): after room was made (\(freed) bytes free for \(contents.byteCount), \(left) after): \(error)")
            return
        }
        let made = mode == .beside ? folder.appending(path: format.published) : out
        let extracted = try VolumeFixtures.files(under: format.isSingleFile && mode == .beside ? folder : made)
        if format.isSingleFile {
            let file = extracted.filter { $0.key != archive.lastComponent!.string }
            #expect(file.count == 1 && file.first?.value == contents.single, "\(row): after room was made, \(file.keys.sorted())")
        } else {
            let relative = mode == .beside ? Dictionary(uniqueKeysWithValues: extracted.map { ("Fill/" + $0.key, $0.value) }) : extracted
            #expect(relative == contents.files, "\(row): after room was made, \(relative.keys.sorted())")
        }
        #expect(VolumeFixtures.openDescriptors(under: watched).isEmpty, "\(row): open after the second expansion")
    }

    static func expand(_ format: VolumeFixtures.Format, _ mode: Mode, archive: FilePath, out: URL) async throws(ArchiveError) {
        let credentials = VolumeFixtures.credentials(format)
        switch mode {
        case .beside:
            _ = try await ArchiveExpansion.expand(archive, credentials: credentials)
        case .directory:
            let opened = try Archive.open(archive, credentials: credentials)
            defer { opened.close() }
            _ = try await opened.extract(to: FilePath(out.path(percentEncoded: false)))
        }
    }
}

/// One format on a 16 MB APFS image (about 2 s to make): the full-volume path in the fast set.
@Suite(.diskLifetimes, .timeLimit(.minutes(2))) struct FullVolumeTests {
    @Test(.needs(.diskImages)) func aFullVolumeSaysSoAndLeavesNothing() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let volume = try TestVolume(.apfs, in: directory.url, size: "16m")
        defer { volume.remove() }
        try await FullVolume.run(on: volume.url, named: "APFS 16 MB", formats: [.zip], scratch: directory.url)
    }
}

/// Every format on a 16 MB APFS image and 8 MB and 256 KB exFAT ones (exFAT answers `EINVAL` when full as often as
/// `ENOSPC`).
@Suite(.bulk, .diskLifetimes, .timeLimit(.minutes(10))) struct FullVolumeBulkTests {
    @Test(.needs(.diskImages), arguments: [(TestVolume.FileSystem.apfs, "16m"), (.exFAT, "8m"), (.exFAT, "256k")])
    func everyFormatOnAFullVolume(_ fileSystem: TestVolume.FileSystem, _ size: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let volume = try TestVolume(fileSystem, in: directory.url, size: size)
        defer { volume.remove() }
        try await FullVolume.run(on: volume.url, named: "\(fileSystem) \(size)", formats: VolumeFixtures.Format.available, scratch: directory.url)
    }
}

/// A read-only volume (the archives on an image attached `-readonly`) and a 0555 folder, beside and `-d`: the
/// messages name what can't be written, in the user's terms, and nothing is made.
@Suite(.bulk, .diskLifetimes, .timeLimit(.minutes(5))) struct ReadOnlyBulkTests {
    private static let contents = VolumeFixtures.Contents(files: 2, size: 4_096)

    @Test(.needs(.diskImages), .systemTools("hdiutil")) func aReadOnlyVolume() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let volume = try TestVolume(.apfs, in: directory.url, size: "32m")
        defer { volume.remove() }
        let box = volume.path("Box")
        for format in VolumeFixtures.Format.available {
            _ = try VolumeFixtures.make(format, Self.contents, source: directory.url.appending(path: "source"), in: box)
        }
        // Attached again, read-only (TestVolume's image: `NAME.dmg` beside its mount point).
        volume.remove()
        let image = directory.url.appending(path: "APFS.dmg").path(percentEncoded: false)
        try ExternalTool.run(#require(ExternalTool.systemTool("hdiutil")), ["attach", "-quiet", "-readonly", "-nobrowse", "-mountpoint", volume.url.path(percentEncoded: false), image])
        let rootBefore = try VolumeFixtures.names(in: volume.url)
        let boxBefore = try VolumeFixtures.names(in: box)
        for format in VolumeFixtures.Format.available {
            let archive = FilePath(box.path(percentEncoded: false)).appending(format.fileName)
            let beside = await #expect(throws: ArchiveError.self) {
                _ = try await ArchiveExpansion.expand(archive, credentials: VolumeFixtures.credentials(format))
            }
            if case let .notWritable(folder, readOnlyVolume)? = beside {
                #expect(folder.lastComponent?.string == "Box" && readOnlyVolume, "\(format): \(folder)")
            } else {
                Issue.record("\(format) beside: expected notWritable, got \(String(describing: beside))")
            }
            #expect(beside?.message == "“Box” is on a read-only volume, so the archive can’t be expanded beside itself.", "\(format)")
            // `-d` into the read-only volume: its folder, and a new one on it.
            for destination in [box, volume.path("out")] {
                let opened = try Archive.open(archive, credentials: VolumeFixtures.credentials(format))
                defer { opened.close() }
                let failure = await #expect(throws: ArchiveError.self) { _ = try await opened.extract(to: FilePath(destination.path(percentEncoded: false))) }
                let message = failure?.message ?? ""
                #expect(message.hasPrefix("The destination is on a read-only volume (making “"), "\(format) -d \(destination.lastPathComponent): \(message)")
            }
            await ArchiveExpansion.waitForRemovals()
            #expect(try VolumeFixtures.names(in: volume.url) == rootBefore, "\(format): something was made")
            #expect(try VolumeFixtures.names(in: box) == boxBefore, "\(format): something was made beside the archives")
        }
    }

    @Test func aFolderThatCantBeWritten() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let box = directory.url.appending(path: "Shared")
        let destination = directory.url.appending(path: "Locked")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        for format in VolumeFixtures.Format.available {
            _ = try VolumeFixtures.make(format, Self.contents, source: directory.url.appending(path: "source"), in: box)
        }
        for folder in [box, destination] {
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path(percentEncoded: false))
        }
        defer {
            for folder in [box, destination] {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path(percentEncoded: false))
            }
        }
        let boxBefore = try VolumeFixtures.names(in: box)
        for format in VolumeFixtures.Format.available {
            let archive = FilePath(box.path(percentEncoded: false)).appending(format.fileName)
            let beside = await #expect(throws: ArchiveError.self) {
                _ = try await ArchiveExpansion.expand(archive, credentials: VolumeFixtures.credentials(format))
            }
            if case let .notWritable(folder, readOnlyVolume)? = beside {
                #expect(folder.lastComponent?.string == "Shared" && !readOnlyVolume, "\(format): \(folder)")
            } else {
                Issue.record("\(format) beside: expected notWritable, got \(String(describing: beside))")
            }
            #expect(beside?.message == "You don’t have permission to save in “Shared”, so the archive can’t be expanded beside itself.", "\(format)")
            let opened = try Archive.open(archive, credentials: VolumeFixtures.credentials(format))
            defer { opened.close() }
            let failure = await #expect(throws: ArchiveError.self) { _ = try await opened.extract(to: FilePath(destination.path(percentEncoded: false))) }
            let message = failure?.message ?? ""
            #expect(message.hasPrefix("You don’t have permission to write “"), "\(format) -d: \(message)")
            await ArchiveExpansion.waitForRemovals()
            #expect(try VolumeFixtures.names(in: destination).isEmpty, "\(format): something was made in the locked folder")
            #expect(try VolumeFixtures.names(in: box) == boxBefore, "\(format): something was made beside the archive")
        }
    }
}
