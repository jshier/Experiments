import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// Extraction onto exFAT (an `hdiutil` image, about 2 s): a USB drive's volume, without hard links or APFS
/// compression.
@Suite(.diskLifetimes) struct VolumeTests {
    /// The tree without AppleDouble `._` files.
    private static func read(_ root: URL) throws -> [String: TreeItem] {
        try readTree(root, including: [.contents, .attributes]).filter { !($0.key.split(separator: "/").last ?? "").hasPrefix("._") }
    }

    /// An `aa archive` of a tree with a hard link, an extended attribute, and a symbolic link, onto exFAT: everything
    /// `aa extract` makes on the same volume is made the same (names, contents, attributes), and the hard link `aa`
    /// fails to make (it carries on and exits 1) is a copy, counted.
    @Test(.timeLimit(.minutes(1)), .needs(.diskImages, .extendedAttributes), .systemTools("aa"))
    func extractsAnAaArchiveOntoExFAT() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = directory.path("source")
        try FileManager.default.createDirectory(at: source.appending(path: "data"), withIntermediateDirectories: true)
        try Data(testBytes(100_000, seed: 41, compressible: true)).write(to: source.appending(path: "data/file"))
        let linked = testBytes(5_000, seed: 42, compressible: false)
        try Data(linked).write(to: source.appending(path: "data/linked"))
        #expect(link(source.appending(path: "data/linked").path, source.appending(path: "data/second").path) == 0)
        try Data([1, 2, 3]).write(to: source.appending(path: "data/attributed"))
        #expect(throws: Never.self) {
            try ExtendedAttributes.set("com.example.volume", to: [7, 8], onItemAt: source.appending(path: "data/attributed").path)
        }
        try FileManager.default.createSymbolicLink(atPath: source.appending(path: "data/sym").path, withDestinationPath: "file")
        let stream = directory.path("tree.aar")
        try ExternalTool.run("/usr/bin/aa", ["archive", "-d", source.path, "-o", stream.path])

        let volume = try TestVolume(.exFAT, in: directory.url)
        defer { volume.remove() }
        let file = try AppleArchiveFile(path: FilePath(stream.path))
        let statistics: AEAStatistics
        do {
            statistics = try await file.extract(to: FilePath(volume.path("native").path), options: AEAExtractionOptions())
            file.close()
        } catch {
            file.close()
            throw error
        }
        // `aa` fails the link and goes on (exit 1, "Operation not supported").
        _ = try? ExternalTool.run("/usr/bin/aa", ["extract", "-i", stream.path, "-d", volume.path("apple").path])

        #expect(statistics.shortfalls == VolumeShortfalls(copiedHardLinks: 1), "\(statistics.shortfalls)")
        let native = try Self.read(volume.path("native")), apple = try Self.read(volume.path("apple"))
        #expect(!apple.isEmpty)
        for (path, item) in apple {
            #expect(native[path] == item, "\(path)")
        }
        // Both names of the linked file, whichever `aa` made.
        #expect(native["data/linked"]?.contents == linked && native["data/second"]?.contents == linked)
        #expect(native["data/attributed"]?.attributes?["com.example.volume"] == [7, 8])
        #expect(native["data/sym"]?.linkTarget == "file")
    }

    /// Xcode's layout (every file `AFT` 14, `FLG` 0x20) onto exFAT, which can't hold APFS compression: every file
    /// written plain, with its contents, and nothing counted (`UF_COMPRESSED` isn't an archived flag Disk restores).
    @Test(.systemTools("aea"), .ownThreads(timeLimit: .minutes(5))) func extractsCompressedFilesPlainOntoExFAT() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let (url, keys, files) = try ExtractionTests.xcodeStyleArchive()
        let volume = try TestVolume(.exFAT, in: directory.url)
        defer { volume.remove() }
        let destination = volume.path("out")
        let opened = try AEAArchive(url: url, signingKey: keys.signingKey)
        defer { opened.close() }
        let statistics = try await opened.extract(to: FilePath(destination.path), options: AEAExtractionOptions())
        #expect(statistics.shortfalls.isEmpty, "\(statistics.shortfalls)")
        let tree = try Self.read(destination)
        for (path, bytes) in files {
            #expect(tree[path]?.contents == bytes, "\(path)")
            #expect(decmpfsType(destination.appending(path: path)) == nil, "\(path)")
        }
    }
}
