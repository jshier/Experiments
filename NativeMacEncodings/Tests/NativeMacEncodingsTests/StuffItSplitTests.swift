import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeMacEncodings
import Testing

/// StuffIt's split files, made here as XADMaster reads them (no sample has been found): parts found beside the opened
/// one, joined into the resource fork and the data fork.
@Suite(.diskLifetimes) struct StuffItSplitTests {
    static let resource = Array((0..<3000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
    static let data = Array((0..<10000).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 1) })

    /// The parts of a file named `name` with `resource` and `data`, cut after the given piece sizes (the last takes the
    /// rest).
    static func parts(name: String = "Report.sit", resource: [UInt8] = resource, data: [UInt8] = data, pieces: [Int]) -> [[UInt8]] {
        let payload = resource + data
        var cuts = [0]
        for piece in pieces {
            cuts.append(min(payload.count, cuts.last! + piece))
        }
        cuts.append(payload.count)
        var parts: [[UInt8]] = []
        for number in 1..<cuts.count {
            var header = [UInt8](repeating: 0, count: 100)
            header[0] = 0xB0
            header[1] = 0x56
            header[3] = UInt8(number)
            let nameBytes = Array(name.utf8)
            header[4] = UInt8(nameBytes.count)
            header.replaceSubrange(5..<(5 + nameBytes.count), with: nameBytes)
            func put(_ value: UInt32, at offset: Int) {
                for index in 0..<4 {
                    header[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * index))
                }
            }
            put(0x5349_5444, at: 68) // SITD
            put(0x5349_5421, at: 72) // SIT!
            header[76] = 0x01
            put(0xA000_0000, at: 78)
            put(0xB000_0000, at: 82)
            put(UInt32(resource.count), at: 86)
            put(UInt32(data.count), at: 90)
            parts.append(header + payload[cuts[number - 1]..<cuts[number]])
        }
        return parts
    }

    /// Writes `parts` as `stem.1`, `stem.2`, …, and returns their paths.
    static func write(_ parts: [[UInt8]], stem: String = "Report.sit", in directory: TemporaryDirectory) throws -> [FilePath] {
        try parts.enumerated().map { index, bytes in
            let url = directory.path("\(stem).\(index + 1)")
            try Data(bytes).write(to: url)
            return FilePath(url.path(percentEncoded: false))
        }
    }

    @Test func joinsItsParts() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let paths = try Self.write(Self.parts(pieces: [4000, 4000]), in: directory)
        // Another file of the same stem, not a part of this set: ignored.
        try Data(Self.parts(name: "Other.sit", pieces: [])[0]).write(to: directory.path("Report.sit.other"))
        // Any part opens the whole set.
        for path in [paths[0], paths[2]] {
            let file = try MacEncodedFile(path: path)
            defer { file.close() }
            #expect(file.format == .stuffItSplit)
            #expect(file.files.map(\.name) == ["Report.sit"])
            #expect(file.files.first?.dataForkSize == Self.data.count && file.files.first?.resourceForkSize == Self.resource.count)
            #expect(file.files.first?.finderInfo?.type.rawValue == 0x5349_5444)
            let out = "out-\(path.lastComponent!.string)"
            let extracted = try await extract(file, in: directory, out: out)
            let item = try #require(extracted.items["Report.sit"])
            #expect(item.contents == Self.data)
            #expect(item.attributes?["com.apple.ResourceFork"] == TestDisk.current.kept(Self.resource, .extendedAttributes))
        }
    }

    @Test func oneFork() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let paths = try Self.write(Self.parts(resource: [], pieces: [5000]), in: directory)
        let file = try MacEncodedFile(path: paths[0])
        defer { file.close() }
        let extracted = try await extract(file, in: directory)
        #expect(extracted.items["Report.sit"]?.contents == Self.data)
        #expect(extracted.items["Report.sit"]?.attributes?["com.apple.ResourceFork"] == nil)
    }

    /// A missing part: the forks end early. A gap before the opened part: it isn't in the set. Parts holding more than
    /// the forks: invalid.
    @Test func damage() throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let paths = try Self.write(Self.parts(pieces: [4000, 4000]), in: directory)
        try FileManager.default.removeItem(atPath: paths[1].string)
        let missing = #expect(throws: MacEncodingError.self) { _ = try MacEncodedFile(path: paths[0]) }
        #expect(missing.map { if case .truncated = $0 { true } else { false } } == true, "\(String(describing: missing))")
        let gap = #expect(throws: MacEncodingError.self) { _ = try MacEncodedFile(path: paths[2]) }
        #expect(gap.map { if case .truncated = $0 { true } else { false } } == true, "\(String(describing: gap))")

        let longer = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { longer.remove() }
        var parts = Self.parts(pieces: [4000])
        parts[1] += [1, 2, 3]
        let extra = try Self.write(parts, in: longer)
        let invalid = #expect(throws: MacEncodingError.self) { _ = try MacEncodedFile(path: extra[0]) }
        #expect(invalid.map { if case .invalid = $0 { true } else { false } } == true, "\(String(describing: invalid))")
    }

    /// XADMaster's recognition: the signature, a part number, a name of 1–63 bytes with no zero byte.
    @Test func recognition() {
        let part = Self.parts(pieces: [])[0]
        let head = Array(part.prefix(100))
        #expect(MacEncodingFormat(detecting: head.span.bytes, fileSize: part.count, pathExtension: "1") == .stuffItSplit)
        for (offset, value) in [(0, 0xB1), (2, 1), (3, 0), (4, 0), (4, 64), (5, 0)] as [(Int, UInt8)] {
            var changed = head
            changed[offset] = value
            #expect(MacEncodingFormat(detecting: changed.span.bytes, fileSize: part.count, pathExtension: "1") != .stuffItSplit, "\(offset)")
        }
        #expect(MacEncodingFormat(detecting: Array(head.prefix(99)).span.bytes, fileSize: 99, pathExtension: "1") != .stuffItSplit)
    }
}
