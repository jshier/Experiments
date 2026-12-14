import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeZip
import Testing

/// Extraction onto exFAT (an `hdiutil` image, about 2 s), the volume a USB drive most likely has.
@Suite(.diskLifetimes) struct VolumeTests {
    /// A zip with a file, a directory, and a symbolic link, extracted into a quarantined staging directory on exFAT
    /// and published as Archive Utility publishes (one top-level item, unwrapped past its AppleDouble `._` file):
    /// everything made, quarantined (in AppleDouble files), nothing counted short.
    @Test(.timeLimit(.minutes(1)), .needs(.diskImages), .systemTools("zip")) func extractsOntoExFAT() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = directory.path("source")
        try FileManager.default.createDirectory(at: source.appending(path: "data/inner"), withIntermediateDirectories: true)
        let bytes = Array((0..<50_000).map { UInt8(truncatingIfNeeded: $0 * 7) })
        try Data(bytes).write(to: source.appending(path: "data/file"))
        try Data("inner".utf8).write(to: source.appending(path: "data/inner/text"))
        try FileManager.default.createSymbolicLink(atPath: source.appending(path: "data/sym").path, withDestinationPath: "file")
        let archive = directory.path("tree.zip")
        try ExternalTool.run(ExternalTool.systemTool("zip")!, ["-qry", archive.path, "data"], in: source)

        let volume = try TestVolume(.exFAT, in: directory.url)
        defer { volume.remove() }
        let quarantine = Array("0083;673e3000;Safari;".utf8)
        var options = DestinationOptions()
        options.quarantine = Quarantine(value: quarantine)
        let final = FilePath(volume.path("tree").path)
        let staging = try Destination.staging(for: final, options: options)
        let failures: [ZipExtractionFailure], published: FilePath
        do {
            failures = try await ZipExtractor.extract(into: staging) { extractor async throws(ZipError) in
                try await extractor.add(ZipArchive(url: archive))
            }.failures
            published = try staging.publishUnwrapped(as: final)
        } catch {
            staging.discard()
            throw error
        }
        #expect(failures.isEmpty, "\(failures)")
        #expect(staging.shortfalls.isEmpty, "\(staging.shortfalls)")
        #expect(published == FilePath(volume.path("data").path))
        let out = volume.path("data")
        #expect(try readItem(at: out.appending(path: "file")).contents == bytes)
        #expect(try readItem(at: out.appending(path: "inner/text")).contents == Array("inner".utf8))
        #expect(try readItem(at: out.appending(path: "sym")).linkTarget == "file")
        for name in ["file", "inner", "inner/text", "sym"] {
            #expect(extendedAttribute("com.apple.quarantine", of: out.appending(path: name)) == quarantine, "\(name)")
        }
    }
}
