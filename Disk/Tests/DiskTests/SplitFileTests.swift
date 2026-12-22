import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// Split files: `MappedParts`, `InputFile(parts:)`, and the names of numbered parts.
@Suite(.diskLifetimes) struct SplitFileTests {
    /// `bytes` cut into files of `sizes` (the last takes the rest), named `whole.001`, ….
    static func write(_ bytes: [UInt8], sizes: [Int], as whole: String, in directory: TemporaryDirectory) throws -> [FilePath] {
        var paths: [FilePath] = [], start = 0
        for (index, size) in (sizes + [Int.max]).enumerated() {
            let end = size == .max ? bytes.count : min(bytes.count, start + size)
            let digits = String(index + 1)
            let name = "\(whole).\(String(repeating: "0", count: max(0, 3 - digits.count)))\(digits)"
            try Data(bytes[start..<end]).write(to: directory.path(name))
            paths.append(directory.filePath(name))
            start = end
        }
        return paths
    }

    /// A mapping's bytes, or those in `range`, copied (outside `#expect`, whose expansion crashed the compiler on spans).
    static func bytes(_ file: MappedFile, _ range: Range<Int>? = nil) -> [UInt8] {
        [UInt8](copying: file.bytes.extracting(range ?? 0..<file.count))
    }

    /// Every way to read a range agrees with the whole, for parts of every kind of size: a byte, none, around a page,
    /// and mixed.
    @Test(arguments: [
        [1, 1, 1], [0, 5, 0, 0, 7], [15, 16, 17], [16_383, 16_384], [16_385, 1, 16_384], [4_095, 4_097], [40_000],
    ])
    func rangesMatchTheWhole(sizes: [Int]) throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(50_003, seed: 7, compressible: false)
        let paths = try Self.write(bytes, sizes: sizes, as: "f", in: directory)
        let parts = try MappedParts(paths: paths)
        #expect(parts.count == bytes.count && parts.partCount == sizes.count + 1 && parts.single == nil)

        let file = try InputFile(parts: SplitParts(paths: paths, sizes: sizes + [bytes.count - sizes.reduce(0, +)], wholePath: directory.filePath("f")))
        defer { file.close() }
        #expect(file.count == bytes.count && file.isSplit && file.mappingCanFault)
        #expect(throws: DiskError.system("mmap", path: paths[0].string, .notSupported)) { _ = try file.map() }

        // Every range among the offsets around the cuts, and the ends.
        var offsets: Set<Int> = [0, bytes.count]
        var cut = 0
        for size in sizes {
            cut += size
            for offset in [cut - 17, cut - 1, cut, cut + 1, cut + 9] where offset >= 0 && offset <= bytes.count {
                offsets.insert(offset)
            }
        }
        var scratch: RawStorage?
        for start in offsets.sorted() {
            for end in offsets.sorted() where end >= start {
                let expected = Array(bytes[start..<end])
                let joined = parts.withBytes(start..<end, scratch: &scratch) { [UInt8](copying: $0) }
                #expect(joined == expected, "\(sizes) \(start)..<\(end)")
                let (mapping, offset) = try parts.mapped(start..<end)
                #expect(Self.bytes(mapping, offset..<(offset + end - start)) == expected)
                var gathered: [UInt8] = [], position = start
                while position < end {
                    let run = parts.run(at: position..<end)
                    try #require(!run.range.isEmpty)
                    gathered.append(copying: run.bytes)
                    position += run.range.count
                }
                #expect(gathered == expected)
                #expect(try file.read(at: start, count: end - start) == expected)
            }
        }
        #expect(try Self.bytes(parts.joined()) == bytes)
    }

    /// The part holding an offset is never an empty one, and starts add up.
    @Test func partIndexes() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(20, seed: 1, compressible: false)
        let parts = try MappedParts(paths: Self.write(bytes, sizes: [0, 5, 0, 0, 7], as: "f", in: directory))
        #expect((0..<20).map { parts.partIndex(containing: $0) } == [Int](repeating: 1, count: 5) + [Int](repeating: 4, count: 7) + [Int](repeating: 5, count: 8))
        #expect((0..<parts.partCount).map { parts.start(ofPart: $0) } == [0, 0, 5, 5, 5, 12])
        #expect(parts.part(4).range == 0..<7)
    }

    /// One file is handed back as it is; ranges of files (after their own headers) are read as one.
    @Test func singleAndRanges() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(1_000, seed: 3, compressible: false)
        try Data(bytes).write(to: directory.path("a"))
        let file = try MappedFile(path: directory.filePath("a"))
        #expect(MappedParts(file).single === file)
        #expect(try MappedParts(paths: [directory.filePath("a")]).partCount == 1)
        #expect(MappedParts([.init(file: file, range: 0..<1_000)]).single === file)
        let inner = MappedParts([.init(file: file, range: 100..<300), .init(file: file, range: 500..<501)])
        #expect(inner.count == 201 && inner.single == nil)
        #expect(try Self.bytes(inner.joined()) == Array(bytes[100..<300]) + [bytes[500]])
        #expect(MappedParts([.init(file: file, range: 100..<300)]).single == nil)
    }

    /// A set with more parts than a process may open is read whole, a few descriptors open at once.
    @Test func manyParts() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(1_201 * 10, seed: 5, compressible: false)
        _ = try Self.write(bytes, sizes: [Int](repeating: 10, count: 1_200), as: "f", in: directory)
        let last = directory.filePath("f.1201")
        let parts = try #require(NumberedParts(fileName: "f.1201")).parts(beside: last)
        #expect(parts.paths.count == 1_201 && parts.paths.last == last && parts.count == bytes.count)
        let file = try InputFile(parts: parts)
        defer { file.close() }
        #expect(try file.read(at: 0, count: bytes.count) == bytes)
        #expect(OpenFiles.paths(under: directory.url).count <= 16)
        #expect(try Self.bytes(MappedParts(paths: parts.paths).joined()) == bytes)
    }

    /// Tasks reading blocks of every part at once, more parts than stay open.
    @Test(.ownThreads(timeLimit: .minutes(2))) func concurrentReads() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(64 * 1_000, seed: 9, compressible: false)
        let sizes = [Int](repeating: 1_000, count: 63)
        let paths = try Self.write(bytes, sizes: sizes, as: "f", in: directory)
        let file = try InputFile(parts: SplitParts(paths: paths, sizes: sizes + [1_000], wholePath: directory.filePath("f")))
        defer { file.close() }
        let equal = try await withThrowingTaskGroup(of: Bool.self) { group in
            for task in 0..<32 {
                group.addTask {
                    try (0..<64).allSatisfy { index in
                        let start = ((index * 7 + task * 5) % 63) * 1_000 + 500
                        return try file.read(at: start, count: 1_000) == Array(bytes[start..<(start + 1_000)])
                    }
                }
            }
            return try await group.allSatisfy(\.self)
        }
        #expect(equal)
    }

    /// A part that shrinks after it was found ends its reads with its own name; a closed file refuses reads.
    @Test func shrunkenAndClosed() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(300, seed: 2, compressible: false)
        let paths = try Self.write(bytes, sizes: [100, 100], as: "f", in: directory)
        let file = try InputFile(parts: SplitParts(paths: paths, sizes: [100, 100, 100], wholePath: directory.filePath("f")))
        try Data(bytes[100..<150]).write(to: directory.path("f.002"))
        #expect(throws: DiskError.endOfFile(paths[1].string)) { _ = try file.read(at: 90, count: 120) }
        #expect(throws: DiskError.endOfFile(paths[0].string)) { _ = try file.read(at: 290, count: 20) }
        file.close()
        #expect(throws: DiskError.system("read", path: paths[0].string, .badFileDescriptor)) { _ = try file.read(at: 0, count: 1) }
    }

    // MARK: Names

    @Test(arguments: [("a.7z.001", "a.7z", 1), ("a.b.1000", "a.b", 1_000), ("x.000", "x", 0), ("a.0010", "a", 10)])
    func numbered(name: String, whole: String, number: Int) throws {
        let part = try #require(NumberedParts(fileName: name))
        #expect(part.wholeName == whole && part.number == number)
    }

    @Test(arguments: ["a.7z", "a.01", ".001", "a.001x", "a001", "a.", "", "a.1234567890"])
    func notNumbered(name: String) {
        #expect(NumberedParts(fileName: name) == nil)
    }

    /// Any part finds the set, whatever its number's width; the search ends at the first number not there, and a later one
    /// is known to be missing something.
    @Test func finding() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        func make(_ names: [String]) throws { for name in names { try Data([1, 2]).write(to: directory.path(name)) } }
        func find(_ name: String) throws -> [String] {
            try #require(NumberedParts(fileName: name)).parts(beside: directory.filePath(name)).paths.map { $0.lastComponent!.string }
        }
        try make(["a.z.001", "a.z.002", "a.z.004", "wide.0001", "wide.0002", "b.002"])
        for name in ["a.z.001", "a.z.002"] { #expect(try find(name) == ["a.z.001", "a.z.002"]) }
        #expect(try find("wide.0002") == ["wide.0001", "wide.0002"])
        let set = try #require(NumberedParts(fileName: "a.z.001"))
        #expect(try set.missingPart(after: set.parts(beside: directory.filePath("a.z.001"))) == directory.filePath("a.z.003"))
        let wide = try #require(NumberedParts(fileName: "wide.0001"))
        #expect(try wide.missingPart(after: wide.parts(beside: directory.filePath("wide.0001"))) == nil)
        #expect(throws: DiskError.system("open", path: directory.filePath("b.001").string, .noSuchFileOrDirectory)) { try find("b.002") }
        // Numbered from 0, or a name that can't be asked about: an error naming it, never a shorter set.
        try make(["a.z.000"])
        #expect(throws: DiskError.refused("a set of parts numbered from 0: \(directory.filePath("a.z.000").string)")) { try find("a.z.001") }
        try FileManager.default.createSymbolicLink(at: directory.path("wide.0003"), withDestinationURL: directory.path("wide.0003"))
        #expect(throws: DiskError.self) { try find("wide.0001") }
    }

    /// The strictest of a set's quarantines: none only when no part has one, and one not approved before one that is.
    @Test(.enabled(if: ExtendedAttributes.isSupported, "no extended attributes here")) func strictestQuarantine() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let paths = try Self.write([1, 2, 3], sizes: [1, 1], as: "f", in: directory)
        #expect(Quarantine(strictestOf: paths) == nil)
        func quarantine(_ index: Int, _ value: String) throws {
            try ExtendedAttributes.set("com.apple.quarantine", to: Array(value.utf8), onItemAt: paths[index].string)
        }
        try quarantine(1, "01c3;66000000;Safari;")
        let approved = try #require(Quarantine(copyingFrom: paths[1]))
        #expect(Quarantine(strictestOf: paths) == approved)
        try quarantine(2, "0083;66000001;Mail;")
        #expect(Quarantine(strictestOf: paths) == Quarantine(copyingFrom: paths[2]) && Quarantine(strictestOf: paths) != approved)
        #expect(Quarantine(strictestOf: Array(paths[..<2])) == approved)
    }
}
