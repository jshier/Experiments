import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeMacEncodings
import NativeMacEncodingsTestSupport
import Testing

/// What an extraction does besides decoding: the destination's quarantine, progress, cancellation, and volumes that keep
/// extended attributes in AppleDouble files.
@Suite(.diskLifetimes) struct ExtractionTests {
    static let quarantine = Quarantine(value: Array("0081;5f000000;Safari;".utf8))

    @Test(arguments: [RoundTrip.Format.binHex, .macBinary3, .uuencode])
    func quarantineAndProgress(format: RoundTrip.Format) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var file = MacFile()
        file.data = RoundTrip.contents((2 << 20) + 3, kind: 2, seed: 8)
        let opened = try open(RoundTrip.encode(file, as: format, lineEnding: [0x0A]), named: "in", in: directory)
        defer { opened.close() }
        var destinationOptions = DestinationOptions()
        destinationOptions.quarantine = Self.quarantine
        let url = directory.path("out")
        let destination = try Destination(FilePath(url.path(percentEncoded: false)), options: destinationOptions)
        defer { destination.close() }
        let progress = ExtractionProgress()
        var options = MacEncodingOptions()
        options.disk.progress = progress
        let summary = try await opened.extract(into: destination, options: options)
        #expect(summary.dataForkBytes == file.data.count)
        #expect(summary.report.files == 1)
        #expect(progress.entries == 1 && progress.bytes == file.data.count, "\(progress.entries) entries, \(progress.bytes) bytes")
        #expect(progress.expectedEntries == 1 && progress.expectedBytes == file.data.count)
        let items = try readTree(url, including: [.attributes])
        #expect(items["Sample"]?.attributes?["com.apple.quarantine"] == TestDisk.current.kept(Self.quarantine.value, .extendedAttributes))
    }

    /// Disk's duplicates policy reaches the planner through `options.disk`: a uuencoded file whose two sections name one
    /// item on this volume (`a.txt`, then `A.txt`) keeps the first, the last, or fails, and the report counts it.
    @Test(arguments: [DuplicatePolicy.keepFirst, .keepLast, .fail])
    func sectionsNamingOneItemFollowThePolicy(_ policy: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var first = MacFile(), second = MacFile()
        first.name = Array("a.txt".utf8)
        first.data = Array("first section\n".utf8)
        let later = TestDisk.current.spelling("A.txt", of: "a.txt")
        second.name = Array(later.utf8)
        second.data = Array("second section, longer\n".utf8)
        let opened = try open(first.uuencoded() + second.uuencoded(), named: "two.uu", in: directory)
        defer { opened.close() }
        var options = MacEncodingOptions()
        options.disk.duplicates = policy
        let progress = ExtractionProgress()
        options.disk.progress = progress
        let url = directory.path("out")
        let destination = try Destination(FilePath(url.path(percentEncoded: false)))
        defer { destination.close() }
        if policy == .fail {
            await #expect(throws: MacEncodingError.self) { _ = try await opened.extract(into: destination, options: options) }
        } else {
            let summary = try await opened.extract(into: destination, options: options)
            #expect(summary.report.duplicatesDropped == 1 && summary.report.failures.isEmpty)
            #expect(summary.report.topLevelNames.first == first.name && summary.report.topLevelNames.isSingle == (later == "a.txt"))
            #expect(progress.entries == 2 && progress.expectedEntries == 2 && progress.bytes == progress.expectedBytes, "\(progress.read())")
        }
        let names = try treePaths(under: url)
        let items = try readTree(url)
        #expect(items.count == 1, "\(items)")
        if policy == .keepLast {
            #expect(names == [later] && items[later]?.contents == second.data, "\(items)")
        } else {
            #expect(names == ["a.txt"] && items["a.txt"]?.contents == first.data, "\(items)")
        }
    }

    /// A second extraction into the same destination meets the first's file: `existingItems` decides (fail, replace,
    /// or skip), as before, whatever the duplicates policy says (it's about one extraction's own entries).
    @Test(arguments: [ExistingItemPolicy.fail, .replace, .skip], [DuplicatePolicy.keepFirst, .keepLast, .fail])
    func aSecondExtractionHonoursExistingItems(_ existing: ExistingItemPolicy, _ duplicates: DuplicatePolicy) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var earlier = MacFile(), later = MacFile()
        earlier.data = Array("earlier\n".utf8)
        later.data = Array("later, longer\n".utf8)
        let first = try open(earlier.macBinary(), named: "earlier.bin", in: directory)
        defer { first.close() }
        let second = try open(later.macBinary(), named: "later.bin", in: directory)
        defer { second.close() }
        let url = directory.path("out")
        let destination = try Destination(FilePath(url.path(percentEncoded: false)))
        defer { destination.close() }
        var options = MacEncodingOptions()
        options.disk.duplicates = duplicates
        _ = try await first.extract(into: destination, options: options)
        options.existingItems = existing
        switch existing {
        case .fail:
            await #expect(throws: MacEncodingError.self) { _ = try await second.extract(into: destination, options: options) }
            #expect(try readTree(url)["Sample"]?.contents == earlier.data)
        case .replace:
            let summary = try await second.extract(into: destination, options: options)
            #expect(summary.report.files == 1 && summary.report.duplicatesDropped == 0)
            #expect(try readTree(url)["Sample"]?.contents == later.data)
        case .skip:
            let summary = try await second.extract(into: destination, options: options)
            #expect(summary.report.skipped == 1 && summary.report.duplicatesDropped == 0)
            #expect(try readTree(url)["Sample"]?.contents == earlier.data)
        }
        #expect(try readTree(url).count == 1)
    }

    /// A cancelled extraction stops with ``MacEncodingError/cancelled`` and leaves no partial file.
    @Test(arguments: [RoundTrip.Format.binHex, .uuencode, .base64])
    func cancellation(format: RoundTrip.Format) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var file = MacFile()
        file.data = RoundTrip.contents(4 << 20, kind: 0, seed: 2)
        let opened = try open(RoundTrip.encode(file, as: format, lineEnding: [0x0A]), named: "in", in: directory)
        defer { opened.close() }
        let url = directory.path("out")
        let destination = try Destination(FilePath(url.path(percentEncoded: false)))
        defer { destination.close() }
        // Cancelled before it starts: the first check stops it (four pieces, each checked).
        let task = Task { try await opened.extract(into: destination) }
        task.cancel()
        let result = await task.result
        guard case let .failure(error) = result else {
            Issue.record("\(format): finished despite the cancel")
            return
        }
        #expect((error as? MacEncodingError)?.isCancellation == true, "\(error)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false)).isEmpty)
    }
}

/// The benchmarks' inputs from macOS's own encoders (`NATIVEMACENCODINGS_INPUTS`, a directory holding `plain/NAME` and
/// NAME encoded by uuencode, `uuencode -m`, binhex, macbinary, applesingle): each decodes to its original.
@Suite(
    .diskLifetimes,
    .enabled(if: ProcessInfo.processInfo.environment["NATIVEMACENCODINGS_INPUTS"] != nil, "set NATIVEMACENCODINGS_INPUTS to run")
)
struct SystemEncodedTests {
    @Test(.systemTools("cmp")) func decodeToTheirOriginals() async throws {
        let inputs = try URL(filePath: #require(ProcessInfo.processInfo.environment["NATIVEMACENCODINGS_INPUTS"]), directoryHint: .isDirectory)
        let names = try FileManager.default.contentsOfDirectory(atPath: inputs.path(percentEncoded: false)).filter { !$0.hasPrefix(".") && $0 != "plain" }
        for name in names.sorted() where name.hasSuffix(".uu") || name.hasSuffix(".hqx") || name.hasSuffix(".bin") || name.hasSuffix(".as") {
            let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
            defer { directory.remove() }
            let file = try MacEncodedFile(path: FilePath(inputs.appending(path: name).path(percentEncoded: false)))
            defer { file.close() }
            let out = directory.path("out")
            let destination = try Destination(FilePath(out.path(percentEncoded: false)))
            defer { destination.close() }
            let summary = try await file.extract(into: destination)
            let original = inputs.appending(path: "plain/\(summary.names[0])")
            try ExternalTool.run(#require(ExternalTool.systemTool("cmp")), [original.path(percentEncoded: false), out.appending(path: summary.names[0]).path(percentEncoded: false)])
        }
    }
}

/// exFAT and FAT keep extended attributes in `._NAME` files, which the kernel makes: the resource fork and Finder info
/// read back as on APFS.
@Suite(.bulk, .diskLifetimes) struct VolumeBulkTests {
    @Test(.needs(.diskImages), arguments: [TestVolume.FileSystem.exFAT, .fat32, .hfsPlus])
    func forksOnOtherVolumes(fileSystem: TestVolume.FileSystem) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let volume = try TestVolume(fileSystem, in: directory.url)
        defer { volume.remove() }
        var file = MacFile()
        file.data = Array("data".utf8)
        file.resource = Array(repeating: 3, count: 5000)
        file.flags = 0x0400
        let input = directory.path("in.bin")
        try Data(file.macBinary()).write(to: input)
        let opened = try MacEncodedFile(path: FilePath(input.path(percentEncoded: false)))
        defer { opened.close() }
        let out = volume.path("out")
        let destination = try Destination(FilePath(out.path(percentEncoded: false)))
        defer { destination.close() }
        _ = try await opened.extract(into: destination)
        let items = try readTree(out, including: [.contents, .attributes])
        #expect(items["Sample"]?.contents == file.data)
        #expect(items["Sample"]?.attributes?["com.apple.ResourceFork"] == file.resource)
        #expect(items["Sample"]?.attributes?["com.apple.FinderInfo"].map { Array($0.prefix(10)) } == Array("TEXTttxt".utf8) + [0x04, 0x00])
    }
}
