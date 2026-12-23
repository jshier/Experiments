import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import Testing

/// ``ArchiveOptions/existingItems`` means the same whatever the format: `.skip` keeps every file and link that's there, and
/// extracts the rest.
@Suite(.diskLifetimes) struct ExistingItemTests {
    /// Each archive's tool and arguments, run in the folder holding `small`, `large`, `link`, and `new`.
    static let archives: [(name: String, tool: String, arguments: [String])] = [
        ("a.tar", "tar", ["-cf"]), ("a.tar.gz", "tar", ["-czf"]), ("a.cpio", "bsdtar", ["--format", "newc", "-cf"]), ("a.xar", "bsdtar", ["--format", "xar", "-cf"]),
        ("a.zip", "zip", ["-q", "-y"]), ("a.aar", "aa", []),
    ]

    @Test(arguments: archives.map(\.name)) func skipKeepsWhatIsThere(_ name: String) async throws {
        let (_, toolName, arguments) = try #require(Self.archives.first { $0.name == name })
        let tool = ExternalTool.systemTool(toolName)
        try #require(tool != nil || !TestDisk.current.has(.fileFlags), "\(toolName) isn't there")
        // (Linux has neither `aa` nor, sometimes, `zip`.)
        guard let tool else { return }
        let directory = try TemporaryDirectory(prefix: "ExistingItems", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let source = directory.path("source"), out = directory.path("out")
        for folder in [source, out] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        // Small, and larger than any block it's read in.
        let contents = ["small": SampleBytes.text(2_000, seed: 1), "large": SampleBytes.text(3_000_000, seed: 2), "new": SampleBytes.text(100, seed: 3)]
        for (file, bytes) in contents { try Data(bytes).write(to: source.appending(path: file)) }
        try FileManager.default.createSymbolicLink(atPath: source.appending(path: "link").path, withDestinationPath: "small")
        let path = directory.path(name)
        let command = toolName == "aa" ? ["archive", "-d", ".", "-o", path.path] : arguments + [path.path, "small", "large", "link", "new"]
        try ExternalTool.run(tool, command, in: source)

        for kept in ["small", "large", "link"] { try Data("mine".utf8).write(to: out.appending(path: kept)) }
        let archive = try Archive.open(FilePath(path.path(percentEncoded: false)))
        defer { archive.close() }
        var options = ArchiveOptions()
        options.existingItems = .skip
        let progress = ExtractionProgress()
        options.disk.progress = progress
        var destinationOptions = DestinationOptions()
        destinationOptions.existingItems = .skip
        let destination = try Destination(FilePath(out.path(percentEncoded: false)), options: destinationOptions)
        defer { destination.close() }
        let summary = try await archive.extract(into: destination, options: options)
        #expect(summary.failures.isEmpty, "\(name): \(summary.failures)")
        #expect(progress.fractionCompleted == 1, "\(name)")
        for kept in ["small", "large", "link"] {
            #expect(try readItem(at: out.appending(path: kept)).contents == Array("mine".utf8), "\(name): \(kept)")
        }
        #expect(try readItem(at: out.appending(path: "new")).contents == contents["new"], "\(name)")

        // As it is by default, it's a failure.
        options.existingItems = .fail
        await #expect(throws: ArchiveError.self, "\(name)") { try await archive.extract(into: destination, options: options) }
    }

    /// One compressed file, in one block and in many.
    @Test(.systemTools("gzip"), arguments: [500, 5_000_000]) func skipKeepsADecompressedFile(_ size: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "ExistingItems", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        try Data(SampleBytes.text(size, seed: 1)).write(to: directory.path("notes.txt"))
        try ExternalTool.run(#require(ExternalTool.systemTool("gzip")), ["notes.txt"], in: directory.url)
        let out = directory.path("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: out.appending(path: "notes.txt"))
        let archive = try Archive.open(FilePath(directory.path("notes.txt.gz").path(percentEncoded: false)))
        defer { archive.close() }
        var options = ArchiveOptions()
        options.existingItems = .skip
        let progress = ExtractionProgress()
        options.disk.progress = progress
        let destination = try Destination(FilePath(out.path(percentEncoded: false)))
        defer { destination.close() }
        let summary = try await archive.extract(into: destination, options: options)
        #expect(summary.failures.isEmpty && progress.fractionCompleted == 1)
        #expect(try readItem(at: out.appending(path: "notes.txt")).contents == Array("mine".utf8))
    }
}
