import Bytes
import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeLha
import Testing

/// What's written: trees, Mac files' forks, failures, subsets, cancellation.
@Suite(.diskLifetimes) struct ExtractionTests {
    /// Extracts `bytes` into a directory of its own, for `body` (the tree, and the summary).
    static func extract(
        _ bytes: [UInt8], options: LhaExtractionOptions = .init(), including parts: TreeParts = [.contents, .modification, .attributes],
        _ body: ([String: TreeItem], LhaSummary) throws -> Void
    ) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.url.appending(path: "out")
        try await withArchive(bytes) { (archive: LhaArchive) async throws in
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
            try body(readTree(out, including: parts), summary)
        }
    }

    static var recording: LhaExtractionOptions {
        var options = LhaExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        return options
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func tree() async throws {
        let large = SampleBytes.mixed(5 << 20, seed: 11)
        var dated = TestEntry("a/dated", [1, 2, 3])
        dated.time = 1_000_000_001
        dated.extended = [(0x50, TestEntry.le(0o100750, 2))]
        let entries = [
            TestEntry.folder("a", mode: 0o555), dated, .compressed("a/b/large", large), TestEntry("empty"), .link("link", to: "a/dated"),
            .compressed("small", Array("small".utf8), level: 1), TestEntry("stored", large, level: 3),
        ]
        try await Self.extract(archiveBytes(entries)) { tree, summary in
            #expect(summary.failures.isEmpty)
            #expect(Set(tree.keys) == ["a", "a/dated", "a/b", "a/b/large", "empty", "link", "small", "stored"])
            #expect(tree["a"]?.mode == 0o555 && tree["a/dated"]?.mode == 0o750)
            #expect(tree["a/dated"]?.modification == TreeItem.Time(seconds: 1_000_000_001))
            #expect(tree["a/b/large"]?.contents == large && tree["stored"]?.contents == large)
            #expect(tree["empty"]?.contents == [] && tree["small"]?.contents == Array("small".utf8))
            #expect(tree["link"]?.linkTarget == "a/dated")
        }
    }

    // MARK: Mac files

    /// A MacBinary I header, then the forks: each padded to 128 bytes, or (as lhasa expects them) one after the other.
    static func macFile(name: String, data: [UInt8], resource: [UInt8], separate: Bool, modified: UInt32) -> [UInt8] {
        func be(_ value: Int) -> [UInt8] { TestEntry.le(UInt64(value), 4).reversed() }
        func pad(_ bytes: [UInt8]) -> [UInt8] { bytes + [UInt8](repeating: 0, count: (128 - bytes.count % 128) % 128) }
        var header = [0, UInt8(name.utf8.count)] + Array(name.utf8) + [UInt8](repeating: 0, count: 63 - name.utf8.count)
        header += Array("TEXTttxt".utf8) + [0x04, 0] + [0, 0, 0, 0, 0, 0] + [0, 0] + be(data.count) + be(resource.count)
        header += be(Int(modified)) + be(Int(modified)) + [UInt8](repeating: 0, count: 29)
        precondition(header.count == 128)
        return separate ? header + pad(data) + pad(resource) : pad(header + data + resource)
    }

    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [(11, 20), (128, 300), (0, 77), (500, 0), (0, 0), (3 << 20, 2 << 20)], [true, false])
    func macForks(_ sizes: (data: Int, resource: Int), separate: Bool) async throws {
        let data = SampleBytes.mixed(sizes.data, seed: 5), resource = SampleBytes.mixed(sizes.resource, seed: 6)
        let contents = Self.macFile(name: "Read Me", data: data, resource: resource, separate: separate, modified: 3_400_000_000)
        var marked = TestEntry("Read Me", contents)
        marked.system = UInt8(ascii: "m")
        marked.time = 3_400_000_000 - 2_082_844_800 + 5 * 3600 // In UTC, five hours from the Mac's own time.
        marked.extended = [(2, [0x64, 0xFF])]
        // One entry packed, one stored.
        var packed = marked
        packed.extended = [(2, [0x65, 0xFF])]
        packed.method = "-lh5-"
        packed.packed = TestEntry.compressed("", contents).packed
        try await withArchive(archiveBytes([marked, packed])) { (archive: LhaArchive) async throws in
            for entry in archive.entries {
                #expect(entry.size == sizes.data && entry.resourceForkSize == sizes.resource)
                #expect(try archive.contents(of: entry) == data && archive.contents(of: entry, fork: .resource) == resource)
                // The Mac's creation date, moved to UTC by as much as its modification date was.
                #expect(entry.creationTime == entry.modificationTime && entry.modificationTime?.seconds == Int64(marked.time))
            }
            #expect(try await archive.verify().isEmpty)
        }
        try await Self.extract(archiveBytes([marked, packed])) { tree, summary in
            #expect(summary.failures.isEmpty)
            for path in ["d/Read Me", "e/Read Me"] {
                #expect(tree[path]?.contents == data)
                guard TestDisk.current.has(.extendedAttributes) else { continue }
                #expect(tree[path]?.attributes?["com.apple.ResourceFork"] == (resource.isEmpty ? nil : resource))
                #expect(tree[path]?.attributes?["com.apple.FinderInfo"].map { Array($0.prefix(9)) } == Array("TEXTttxt".utf8) + [0x04])
            }
        }
    }

    /// Files that only look like Mac files are written as they are: another name, another day, a size that doesn't add up,
    /// and a resource fork that could be in two places.
    @Test func notMacFiles() async throws {
        let good = Self.macFile(name: "f", data: [1, 2, 3], resource: [4, 5], separate: true, modified: 3_400_000_000)
        func size(_ contents: [UInt8], name: String = "f", time: UInt32 = 1_317_155_200, system: Character = "m") async throws -> Int? {
            var entry = TestEntry(name, contents)
            entry.system = system.asciiValue!
            entry.time = time
            return try await withArchive(archiveBytes([entry])) { (archive: LhaArchive) async throws in archive.entries.first?.size }
        }
        #expect(try await size(good) == 3)
        #expect(try await size(good, name: "g") == good.count)
        #expect(try await size(good, time: 1_317_155_200 - 20 * 3600) == good.count)
        #expect(try await size(good, time: 0) == good.count)
        #expect(try await size(good + [UInt8](repeating: 0, count: 128)) == good.count + 128)
        #expect(try await size(good, system: "U") == good.count)
        // 100 and 100 bytes: 384 whether the data is padded or not.
        let either = Self.macFile(name: "f", data: [UInt8](repeating: 1, count: 100), resource: [UInt8](repeating: 2, count: 100), separate: true, modified: 3_400_000_000)
        #expect(either.count == 384)
        #expect(try await size(either) == 384)
    }

    // MARK: Failures

    @Test(.ownThreads(timeLimit: .minutes(1))) func failures() async throws {
        var crc = TestEntry("crc", [1, 2, 3])
        crc.crc = 0x1234
        var method = TestEntry("method", [1])
        method.method = "-lh9-"
        var size = TestEntry("size", [1, 2, 3])
        size.size = 4
        var damaged = TestEntry.compressed("damaged", SampleBytes.mixed(3000, seed: 1))
        damaged.packed!.replaceSubrange(100..<200, with: [UInt8](repeating: 0xFF, count: 100))
        let bytes = archiveBytes([crc, TestEntry("fine", [9]), method, size, damaged, TestEntry("../up", [1])])
        try await Self.extract(bytes + [], options: Self.recording) { tree, summary in
            #expect(Set(tree.keys) == ["fine"])
            #expect(summary.failures.compactMap(\.entry?.index) == [0, 2, 3, 4, 5])
            let errors = summary.failures.map(\.error)
            #expect(errors[0] == .crcMismatch("crc", expected: 0x1234, actual: CRC16ARC.checksum([1, 2, 3].span)))
            #expect(errors[1] == .unsupportedMethod(LhaMethodNames.lh9, "method"))
            #expect(errors[2] == .sizeMismatch("size", expected: 4, actual: 3))
            #expect("\(errors[3])".contains("'damaged'"))
        }
        // By default the first failure stops it, and names its file.
        await #expect(throws: LhaError.self) { try await Self.extract(bytes) { _, _ in } }
        await #expect(throws: LhaError.unsupportedMethod(LhaMethodNames.lh9, "method")) { try await Self.extract(archiveBytes([method])) { _, _ in } }
        let cut = Array(TestEntry("cut", [1, 2, 3, 4]).bytes.dropLast(2))
        await #expect(throws: LhaError.truncated("the data of 'cut'")) { try await Self.extract(cut) { _, _ in } }
    }

    /// The archive's own damage comes last, after what's before it is written.
    @Test func damage() async throws {
        var bad = TestEntry("bad", [1], level: 0)
        bad.breaksSum = true
        let bytes = archiveBytes([TestEntry("good", [1]), bad])
        let damage = LhaError.invalidHeader("header 2 at byte \(TestEntry("good", [1]).bytes.count)")
        try await Self.extract(bytes, options: Self.recording) { tree, summary in
            #expect(Set(tree.keys) == ["good"])
            #expect(summary.failures.map(\.error) == [damage] && summary.failures[0].entry == nil)
        }
        await #expect(throws: damage) { try await Self.extract(bytes) { _, _ in } }
        // A selection too: what's past the damage may be in it.
        var selected = Self.recording
        selected.subset = EntrySubset(selected: [0])
        try await Self.extract(bytes, options: selected) { tree, summary in
            #expect(Set(tree.keys) == ["good"] && summary.failures.map(\.error) == [damage])
        }
        // Cut in the last file's data.
        let cut = TestEntry("good", [1]).bytes + TestEntry("cut", [1, 2, 3, 4]).bytes.dropLast(2)
        try await Self.extract(cut, options: Self.recording) { tree, summary in
            #expect(Set(tree.keys) == ["good"] && summary.failures.map(\.error) == [.truncated("the data of 'cut'")])
        }
    }

    /// Updating an archive appends: the last entry of a path is the file.
    @Test func laterEntriesReplace() async throws {
        try await Self.extract(archiveBytes([TestEntry("x", [1]), TestEntry("y", [2]), TestEntry("x", [3, 4])])) { tree, summary in
            #expect(summary.failures.isEmpty && tree["x"]?.contents == [3, 4] && tree["y"]?.contents == [2])
        }
    }

    @Test func subset() async throws {
        let entries = (0..<20).map { TestEntry("d\($0 % 3)/f\($0)", [UInt8($0)]) }
        var options = LhaExtractionOptions()
        options.subset = EntrySubset(selected: [3, 7, 19])
        try await Self.extract(archiveBytes(entries), options: options) { tree, summary in
            #expect(summary.failures.isEmpty)
            #expect(Set(tree.keys) == ["d0", "d0/f3", "d1", "d1/f7", "d1/f19"])
        }
    }

    /// A file of a few bytes that decodes to gigabytes is stopped by cancelling: between chunks, in extraction and
    /// verification.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [true, false]) func cancellation(verifies: Bool) async throws {
        // Blocks of 65,536 matches of 256 bytes, no bits each: 16 MiB from 7 bytes.
        var bomb = TestEntry("bomb")
        bomb.method = "-lh5-"
        bomb.packed = Self.repeatedBlocks(200)
        bomb.size = 200 << 24
        let bytes = archiveBytes([bomb])
        let progress = ExtractionProgress()
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try await withArchive(bytes) { (archive: LhaArchive) async throws in
            #expect(archive.entries[0].size == 200 << 24)
            let task = Task(executorPreference: OwnThreads.executor) { () async throws in
                withUnsafeCurrentTask { $0?.cancel() }
                if verifies { _ = try await archive.verify(workers: 1) } else {
                    var options = LhaExtractionOptions()
                    options.disk.progress = progress
                    _ = try await archive.extract(to: FilePath(directory.url.appending(path: "out").path(percentEncoded: false)), options: options)
                }
            }
            await #expect(throws: LhaError.cancelled) { try await task.value }
        }
    }

    /// `count` blocks of 52 bits: a count of 0, for 65,536, and codes of one symbol each, level, main (509: 256 bytes), and
    /// offset (0: the byte before).
    static func repeatedBlocks(_ count: Int) -> [UInt8] {
        // 16 + (5 + 5) + (9 + 9) + (4 + 4).
        let bits = [UInt8](repeating: 0, count: 26 + 9) + [1, 1, 1, 1, 1, 1, 1, 0, 1] + [UInt8](repeating: 0, count: 8)
        var bytes: [UInt8] = []
        var pending: UInt8 = 0, held = 0
        for _ in 0..<count {
            for bit in bits {
                pending = pending << 1 | bit
                held += 1
                if held == 8 {
                    bytes.append(pending)
                    held = 0
                }
            }
        }
        return bytes + [0]
    }

    /// Two of those blocks do decode: 32 MiB of spaces.
    @Test func smallInputLargeOutput() async throws {
        var bomb = TestEntry("bomb")
        bomb.method = "-lh5-"
        bomb.packed = Self.repeatedBlocks(2)
        bomb.size = 2 << 24
        let spaces = [UInt8](repeating: 0x20, count: 1 << 20)
        bomb.crc = (0..<32).reduce(0) { crc, _ in CRC16ARC.checksum(spaces.span, continuing: crc) }
        try await withArchive(archiveBytes([bomb])) { (archive: LhaArchive) async throws in
            #expect(try await archive.verify().isEmpty)
        }
    }
}

enum LhaMethodNames {
    /// `-lh9-`, which nothing here reads.
    static var lh9: LhaMethod { LhaMethod("l", "h", "9") }
}

/// `readContents`: selections, ranges, stops, and what's said of each check.
@Suite(.diskLifetimes) struct ContentsTests {
    @Test func rangesAndFlow() async throws {
        let contents = SampleBytes.mixed(3 << 20, seed: 21)
        var noCRC = TestEntry("bad", [1, 2, 3])
        noCRC.crc = 7
        let entries = [TestEntry("stored", contents), .compressed("packed", contents), .folder("folder"), noCRC]
        try await withArchive(archiveBytes(entries)) { (archive: LhaArchive) async throws in
            func read(_ selection: [Int], range: Range<Int>? = nil, verifies: Bool = true, begin: ContentFlow = .continue, piece flow: ContentFlow = .continue) throws
                -> (bytes: [Int: [UInt8]], checks: [Int: String], stopped: Bool) {
                var bytes: [Int: [UInt8]] = [:], checks: [Int: String] = [:], current = -1
                let stopped = try archive.readContents(of: selection.map { ($0, .data) }, range: range, verifies: verifies, begin: { entry, _ in
                    current = entry
                    bytes[entry] = []
                    return begin
                }, piece: { piece in
                    piece.withUnsafeBytes { bytes[current]!.append(contentsOf: $0) }
                    return flow
                }, end: { entry, _, check in
                    checks[entry] = "\(check)"
                    return .continue
                })
                return (bytes, checks, stopped)
            }
            let all = try read([1, 0, 1, 2])
            #expect(all.bytes == [0: contents, 1: contents, 2: []] && all.checks == [0: "checked", 1: "checked", 2: "noContents"] && !all.stopped)
            let part = try read([0, 1], range: 1_500_000..<1_500_100)
            #expect(part.bytes[0] == Array(contents[1_500_000..<1_500_100]) && part.bytes[1] == part.bytes[0])
            #expect(part.checks == [0: "partialRange", 1: "partialRange"])
            // A range to the end reads all of it, and still gives only part.
            #expect(try read([1], range: 3_000_000..<Int.max).bytes[1] == Array(contents[3_000_000...]))
            #expect(try read([0], verifies: false).checks[0] == "disabled")
            #expect(try read([0, 1], begin: .skipEntry).checks == [0: "skipped", 1: "skipped"])
            #expect(try read([0, 1], piece: .stop).stopped)
            #expect(try read([0, 1], piece: .skipEntry).checks == [0: "skipped", 1: "skipped"])
            #expect(try read([3]).checks[3]?.contains("CRC mismatch") == true)
            #expect(throws: LhaError.self) { try archive.contents(of: archive.entries[3]) }
        }
    }
}
